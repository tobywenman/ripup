//! Closes connections that a finished run left open: by making room for them, and by small
//! moves of parts. A try counts only if fewer connections are missing after it.
const std = @import("std");
const Board = @import("Board.zig");
const Config = @import("Config.zig");
const Mover = @import("Mover.zig");
const Resume = @import("Resume.zig");
const Router = @import("Router.zig");
const Rules = @import("Rules.zig");
const Space = @import("Space.zig");
const Explain = @import("Explain.zig");
const Untangle = @import("Untangle.zig");
const output = @import("output.zig");
const geom = @import("geom.zig");
const Point = geom.Point;
const Placer = @This();

/// A board without its new tracks, and the same with them.
pub const State = struct {
    source: []const u8,
    routed: []const u8,
    missing: usize,
    gaps: []const Gap,
    /// Per net: the other one of its pair, or 0.
    mates: []const u16,
};
/// A place that a net still has to be joined to.
pub const Gap = struct { net: u16, at: Point };
/// The rotation and the side never change.
pub const Moved = struct { ref: []const u8, from: Point, to: Point, angle: f64 };
pub const Outcome = struct {
    state: State,
    /// Per part that moved: how far in all.
    moves: []const Moved,
    tries: usize,
    /// Nets that had made a long detour.
    shortened: usize,
};

gpa: std.mem.Allocator,
/// Holds the results.
arena: std.mem.Allocator,
rules: Rules,
config: Config,
stop: ?Router.Stop,
shift: Point,
threads: usize,
state: State,
/// Per footprint of the board.
total: []Point,
tries: usize = 0,
show_progress: bool,
seed: u64 = 1,
/// Nets that room was made for, but another one came first.
again: std.ArrayList(Again) = .empty,
/// Rounds of routing groups again without success.
idle: u32 = 0,
/// How often a net has taken another's place since the last real gain.
swaps: u32 = 0,
/// Per net: keeps its place until `swaps_done` reaches this.
safe_until: []u32,
swaps_done: u32 = 0,
shortened: usize = 0,
/// The groups of nets to match. `config` has none, as the last step does that.
match: []const Config.Match = &.{},
passes: u32,
/// What was tried in a window before.
tried: std.AutoHashMapUnmanaged(Key, void) = .empty,

/// Places are in hundredths of a mm from where the part was at first.
const Key = struct { net: u16, footprint: u32, x: i32, y: i32 };

pub fn gapsOf(arena: std.mem.Allocator, s: *const Space, result: Router.Result) ![]const Gap {
    var out: std.ArrayList(Gap) = .empty;
    for (result.gaps, 0..) |nodes, net| for (nodes) |node| try out.append(arena, .{ .net = @intCast(net), .at = s.point(node) });
    return out.items;
}

/// Moves parts for as long as that helps. `shift` is that of the grid that `start` was made on.
pub fn run(gpa: std.mem.Allocator, arena: std.mem.Allocator, rules: Rules, config: *const Config, shift: Point, start: State, threads: usize, stop: ?Router.Stop, last_stop: ?Router.Stop) !Outcome {
    var c = config.*;
    // The final run after the moves does the rest.
    c.pair_skew_mm = 0;
    c.pair_skew_ps = null;
    c.match = &.{};
    c.repair_passes = 1;
    c.progress = false;
    const first = try Board.load(arena, start.source, rules);
    var p: Placer = .{
        .gpa = gpa,
        .arena = arena,
        .rules = rules,
        .config = c,
        .stop = stop,
        .shift = shift,
        .threads = threads,
        .state = start,
        .show_progress = config.progress,
        .passes = config.repair_passes,
        .match = config.match,
        .total = try arena.alloc(Point, first.footprints.len),
        .safe_until = try arena.alloc(u32, first.nets.len),
    };
    @memset(p.safe_until, 0);
    @memset(p.total, .{ .x = 0, .y = 0 });
    defer p.tried.deinit(gpa);
    defer p.again.deinit(gpa);
    // Making room first, then moves in windows, as that is far quicker.
    while (p.state.missing > 0) {
        const missing = p.state.missing;
        const began = if (p.stop) |s| std.Io.Clock.awake.now(s.io) else null;
        defer if (p.show_progress) if (began) |t| std.debug.print("  that took {d:.0} s\n", .{@as(f64, @floatFromInt(t.untilNow(p.stop.?.io, .awake).toMilliseconds())) / 1000});
        if (!try p.stepWindow() and (p.swaps > 0 or !try p.step()) and !try p.stepSwap()) break;
        // The slow searches need not start over.
        if (p.state.missing < missing) p.swaps = @min(p.swaps, 1);
    }
    // Room for a connection is sometimes found a long way round.
    p.stop = last_stop;
    var idle: u32 = 0;
    while (idle < p.passes and p.config.detour_mm > 0 and !p.stopped()) idle = if (try p.stepShorten()) |gain| (if (gain) 0 else idle + 1) else break;
    var moves: std.ArrayList(Moved) = .empty;
    for (p.total, first.footprints) |by, f| if (by.len() > 1e-6) try moves.append(arena, .{ .ref = f.ref, .from = f.pos, .to = f.pos.add(by), .angle = f.angle });
    return .{ .state = p.state, .moves = moves.items, .tries = p.tries, .shortened = p.shortened };
}
fn stopped(p: *Placer) bool {
    return if (p.stop) |s| s.cleanup() else false;
}

const Trial = struct {
    move: Mover.Move,
    net: u16,
    arena: std.heap.ArenaAllocator,
    state: ?State = null,
    failed: ?anyerror = null,

    fn work(t: *Trial, p: *Placer, m: *const Mover, before: *const Board) void {
        t.state = p.attempt(t, m, before) catch |e| blk: {
            t.failed = e;
            break :blk null;
        };
    }
};

/// Finds the way a net would take if the parts that may move weren't there.
const Ways = struct {
    board: Board,
    space: Space,
    router: *Router,

    fn init(p: *Placer, a: std.mem.Allocator, board: *const Board, m: *const Mover) !*Ways {
        const w = try a.create(Ways);
        const open = try a.alloc(bool, board.nets.len);
        @memset(open, false);
        for (p.state.gaps) |g| open[g.net] = true;
        const gone = try a.alloc(bool, board.items.len);
        @memset(gone, false);
        // The nets still need their own pads.
        m.without(open, gone);
        var items: std.ArrayList(Board.Item) = .empty;
        for (board.items, gone) |x, g| if (!g) try items.append(a, x);
        w.board = board.*;
        w.board.items = items.items;
        w.space = try .initShifted(a, &w.board, &p.config, p.shift);
        errdefer w.space.deinit();
        w.router = try .init(p.gpa, a, &w.space, 0, 1);
        return w;
    }
    fn deinit(w: *Ways) void {
        w.router.deinit();
        w.space.deinit();
    }
    fn of(w: *Ways, a: std.mem.Allocator, net: u16) ![]const Router.Stroke {
        for (w.space.pours) |x| if (x.net == net) return &.{};
        return w.router.wayOf(a, net);
    }
};

/// Makes one move that helps. Returns false if there is none, or no time left.
fn step(p: *Placer) !bool {
    var temp: std.heap.ArenaAllocator = .init(p.gpa);
    defer temp.deinit();
    const a = temp.allocator();
    const board = try Board.load(a, p.state.source, p.rules);
    const m: Mover = try .init(a, &board, &p.config);
    if (m.parts.len == 0) return false;
    // The new tracks are at the end of the file. The others are part of the board, and some
    // of them may move.
    var before = try Board.load(a, p.state.routed, p.rules);
    before.items = before.items[board.items.len..];

    const local: Local = try .init(a, p, &board, &before, &m);
    // Most boards have nothing to do here, and a grid for all of the board takes a while.
    for (p.state.gaps) |gap| {
        if (local.anyWhole(gap.net)) break;
    } else return false;
    var trials: std.ArrayList(Trial) = .empty;
    const ways: *Ways = try .init(p, a, &board, &m);
    defer ways.deinit();
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    for (p.state.gaps) |gap| {
        // A net with several gaps is only one case.
        if ((try seen.getOrPut(a, gap.net)).found_existing) continue;
        var at: std.ArrayList(Point) = .empty;
        for (p.state.gaps) |g| if (g.net == gap.net) try at.append(a, g.at);
        const parts = try m.candidates(gap.net, at.items, try ways.of(a, gap.net));
        const places = try a.alloc([]const Point, parts.len);
        var most: usize = 0;
        for (parts, places) |part, *x| {
            x.* = &.{};
            if (!local.anyPour() and local.windowFor(gap.net, part) != null) continue;
            x.* = try m.placesFor(part, p.total[m.parts[part].footprint]);
            most = @max(most, x.len);
        }
        // Short moves of all parts first.
        for (0..most) |i| for (parts, places) |part, x| if (i < x.len)
            try trials.append(a, .{ .move = .{ .part = part, .by = x[i] }, .net = gap.net, .arena = .init(p.gpa) });
    }
    // Each try needs a grid of its own, so do several at once only on small boards.
    var box: geom.Box = .{};
    for (board.edges) |e| for (e.pts) |q| box.include(q, 0);
    const nodes = (box.x1 - box.x0) * (box.y1 - box.y0) / (p.config.grid_mm * p.config.grid_mm) * @as(f64, @floatFromInt(board.layers.len));
    const at_once = @max(1, @min(p.threads, 8, @as(usize, @intFromFloat(8e6 / @max(nodes, 1)))));
    var next: usize = 0;
    while (next < trials.items.len) {
        if (p.stopped()) return false;
        const batch = trials.items[next..@min(next + at_once, trials.items.len)];
        next += batch.len;
        p.tries += batch.len;
        defer for (batch) |*t| t.arena.deinit();
        var threads: [8]?std.Thread = @splat(null);
        for (batch[1..], threads[1..batch.len]) |*t, *thread| thread.* = std.Thread.spawn(.{}, Trial.work, .{ t, p, &m, &before }) catch null;
        batch[0].work(p, &m, &before);
        for (batch[1..], threads[1..batch.len]) |*t, thread| if (thread) |x| x.join() else t.work(p, &m, &before);
        var best: ?*Trial = null;
        for (batch) |*t| {
            if (t.failed) |e| return e;
            if (t.state) |s| if (s.missing < p.state.missing and (best == null or s.missing < best.?.state.?.missing) and !try p.splitsPair(t.arena.allocator(), s)) {
                best = t;
            };
        }
        const t = best orelse continue;
        const s = t.state.?;
        p.state = .{ .source = try p.arena.dupe(u8, s.source), .routed = try p.arena.dupe(u8, s.routed), .missing = s.missing, .gaps = try p.arena.dupe(Gap, s.gaps), .mates = p.state.mates };
        const total = &p.total[m.parts[t.move.part].footprint];
        total.* = total.add(t.move.by);
        return true;
    }
    return false;
}

/// Routes the board with one part moved. The result lives in the trial's arena.
fn attempt(p: *Placer, t: *Trial, m: *const Mover, before: *const Board) !State {
    const a = t.arena.allocator();
    // Numbers of nets stay the same, as only coordinates change in the file.
    var given_up: std.ArrayList(u16) = .empty;
    for (p.state.gaps) |g| if (g.net != t.net and g.net != p.state.mates[t.net]) try given_up.append(a, g.net);
    return p.wholeFrom(a, try m.apply(a, t.move), before, given_up.items);
}
fn whole(p: *Placer, a: std.mem.Allocator, source: []const u8, routed: []const u8, given_up: []const u16) !State {
    const before = try Board.load(a, routed, p.rules);
    return p.wholeFrom(a, source, &before, given_up);
}
/// Routes the whole board, starting with the tracks in `before`.
fn wholeFrom(p: *Placer, a: std.mem.Allocator, source: []const u8, before: *const Board, given_up: []const u16) !State {
    const board = try Board.load(a, source, p.rules);
    var s = try Space.initShifted(a, &board, &p.config, p.shift);
    defer s.deinit();
    const from: Resume = try .find(a, &s, before);
    const r: *Router = try .init(p.gpa, a, &s, 0, 1);
    defer r.deinit();
    r.resumed = &from;
    r.stop = p.stop;
    r.given_up = given_up;
    const result = try r.run();
    var out: std.Io.Writer.Allocating = .init(a);
    if (result.missing <= p.state.missing) try output.write(&out.writer, &s, result.links, result.wires, result.tuned);
    return .{ .source = source, .routed = out.written(), .missing = result.missing, .gaps = try gapsOf(a, &s, result), .mates = p.state.mates };
}

/// Room round the nets in a window for ways around.
const margin_mm = 5;

/// What a window of the board needs to know. Only nets that lie within the window can change
/// there. All other copper stays.
const Local = struct {
    p: *const Placer,
    board: *const Board,
    before: *const Board,
    m: *const Mover,
    /// Per net: all its copper, and that of the other half of its pair.
    boxes: []geom.Box,
    /// Nets that can't change in a window, as they are left alone or have a pour.
    fixed: []const bool,
    pour: []const bool,

    fn init(a: std.mem.Allocator, p: *const Placer, board: *const Board, before: *const Board, m: *const Mover) !Local {
        const boxes = try a.alloc(geom.Box, board.nets.len);
        const fixed = try a.alloc(bool, board.nets.len);
        const pour = try a.alloc(bool, board.nets.len);
        @memset(boxes, .{});
        for (board.items) |x| boxes[x.net] = boxes[x.net].with(x.box());
        for (before.items) |x| boxes[x.net] = boxes[x.net].with(x.box());
        for (p.state.mates, 0..) |mate, i| if (mate > i) {
            boxes[i] = boxes[i].with(boxes[mate]);
            boxes[mate] = boxes[i];
        };
        for (board.nets, fixed, pour, 0..) |net, *f, *z, i| {
            const skip = i == Board.no_net or for (p.config.skip_nets) |name| {
                if (std.mem.eql(u8, name, net.name)) break true;
            } else for (p.config.order) |o| {
                // The boxes don't know which way round a net goes.
                if (for (o.nets) |glob| {
                    if (Rules.globMatch(glob, net.name)) break true;
                } else false) break true;
            } else false;
            z.* = !skip and for (board.zones) |zone| {
                if (zone.net == i) break true;
            } else false;
            f.* = skip or z.*;
        }
        return .{ .p = p, .board = board, .before = before, .m = m, .boxes = boxes, .fixed = fixed, .pour = pour };
    }

    /// The part of the board to look at when a part moves for a net. Returns null if only the
    /// whole board will do.
    fn windowFor(l: Local, net: u16, part: ?usize) ?geom.Box {
        if (l.pour[net]) return null;
        var box = l.boxes[net];
        if (part) |k| {
            const x = l.m.parts[k];
            box = box.with(l.m.boxOf(k).grown(x.within));
            for (x.items) |i| {
                const n = l.board.items[i].net;
                // The way to its copper area may have to be made anew.
                if (l.pour[n]) return null;
                if (!l.fixed[n]) box = box.with(l.boxes[n]);
            }
        }
        return box.grown(margin_mm);
    }
    /// Tracks in a window may cut up a pour, which only shows on the whole board.
    fn anyPour(l: Local) bool {
        return std.mem.indexOfScalar(bool, l.pour, true) != null;
    }
    fn anyWhole(l: Local, net: u16) bool {
        if (l.anyPour()) return true;
        for (0..l.m.parts.len) |k| if (l.windowFor(net, k) == null) return true;
        return false;
    }
    fn netsIn(l: Local, a: std.mem.Allocator, window: geom.Box) ![]const u16 {
        var out: std.ArrayList(u16) = .empty;
        // The edge of the grid is blocked.
        const box = window.grown(-0.5);
        for (l.boxes, l.fixed, 0..) |b, f, i| if (!f and b.x0 <= b.x1 and box.holds(b)) try out.append(a, @intCast(i));
        return out.items;
    }
    fn nodesIn(l: Local, box: geom.Box) f64 {
        const g = l.p.config.grid_mm;
        return (box.x1 - box.x0) * (box.y1 - box.y0) / (g * g) * @as(f64, @floatFromInt(l.board.layers.len));
    }

    fn costOf(l: Local, x: Look) Cost {
        return if (x.again != null) .again else if (x.part == null) .no_move else if (l.nodesIn(x.window) > small_window) .big else .small;
    }

    /// The net, those that close it in, and then those with tracks nearest to that end.
    fn group(l: Local, a: std.mem.Allocator, net: u16, open: Explain.Open, most: usize) ![]const u16 {
        var out: std.ArrayList(u16) = .empty;
        var window = l.boxes[net];
        const Near = struct { net: u16, d: f64 };
        const near = try a.alloc(Near, l.board.nets.len);
        for (near, 0..) |*x, i| x.* = .{ .net = @intCast(i), .d = std.math.inf(f64) };
        for (l.before.items) |x| for (x.shapes) |shape| {
            near[x.net].d = @min(near[x.net].d, shape.distance(open.end_at).d);
        };
        for (open.nets, 0..) |n, i| near[n].d = -1 / @as(f64, @floatFromInt(i + 1));
        near[net].d = -2;
        std.mem.sort(Near, near, {}, struct {
            fn f(_: void, x: Near, y: Near) bool {
                return x.d < y.d;
            }
        }.f);
        for (near) |x| {
            if (out.items.len >= most or x.d > 5) break;
            if (l.fixed[x.net] or std.mem.indexOfScalar(u16, out.items, x.net) != null) continue;
            const larger = window.with(l.boxes[x.net]);
            // Leave out nets that go a long way.
            if (x.net != net and l.nodesIn(larger.grown(margin_mm)) > @max(3e6, 1.2 * l.nodesIn(l.boxes[net].grown(margin_mm)))) continue;
            window = larger;
            try out.append(a, x.net);
            const mate = l.p.state.mates[x.net];
            if (mate != 0) try out.append(a, mate);
        }
        return out.items;
    }

    /// The way the net would take past everything but the parts that may move.
    fn way(l: Local, a: std.mem.Allocator, net: u16) ![]const Router.Stroke {
        const window = l.windowFor(net, null).?;
        const open = try a.alloc(bool, l.board.nets.len);
        @memset(open, false);
        open[net] = true;
        const gone = try a.alloc(bool, l.board.items.len);
        @memset(gone, false);
        l.m.without(open, gone);
        var items: std.ArrayList(Board.Item) = .empty;
        for (l.board.items, gone) |x, g| if (!g and window.grown(1).meets(x.box())) try items.append(a, x);
        var board = l.board.*;
        board.items = items.items;
        var s: Space = try .initWindow(a, &board, &l.p.config, &.{net}, window, l.p.shift);
        defer s.deinit();
        const r: *Router = try .init(l.p.gpa, a, &s, 0, 1);
        defer r.deinit();
        return r.wayOf(a, net);
    }
};

/// A try in a window. A `part` of null means that nothing moves.
const Look = struct {
    const Outcome = enum { waiting, hits_track, still_open, cuts_pour, better };
    net: u16,
    part: ?usize,
    by: Point = .{ .x = 0, .y = 0 },
    window: geom.Box,
    /// Take these nets out and route them together from scratch.
    again: ?[]const u16 = null,
    seed: u64 = 0,
    arena: std.heap.ArenaAllocator,
    outcome: @This().Outcome = .waiting,
    state: ?State = null,
};
/// The tries for one net.
const Case = struct {
    gap: Gap,
    looks: []Look = &.{},
    next: usize = 0,
};

/// Several threads take the tries of a net in order.
const Crew = struct {
    p: *Placer,
    l: *const Local,
    looks: []const *Look,
    next: std.atomic.Value(usize) = .init(0),
    found: std.atomic.Value(bool) = .init(false),
    /// The number of an error, or 0.
    failed: std.atomic.Value(u16) = .init(0),

    fn work(c: *Crew) void {
        while (!c.found.load(.monotonic) and !c.p.stopped()) {
            const i = c.next.fetchAdd(1, .monotonic);
            if (i >= c.looks.len) return;
            const x = c.looks[i];
            if (x.outcome != .waiting) continue;
            c.p.look(c.l, x) catch |e| {
                c.failed.store(@intFromError(e), .monotonic);
                return;
            };
            if (x.outcome == .better) c.found.store(true, .monotonic);
        }
    }
};

/// Like `step`, but each try only looks at a window of the board.
fn stepWindow(p: *Placer) !bool {
    var temp: std.heap.ArenaAllocator = .init(p.gpa);
    defer temp.deinit();
    const a = temp.allocator();
    const board = try Board.load(a, p.state.source, p.rules);
    const m: Mover = try .init(a, &board, &p.config);
    var before = try Board.load(a, p.state.routed, p.rules);
    const all = before.items;
    before.items = before.items[board.items.len..];
    const l: Local = try .init(a, p, &board, &before, &m);
    var cases: std.ArrayList(Case) = .empty;
    for (p.state.gaps) |gap| {
        for (cases.items) |c| {
            if (c.gap.net == gap.net or c.gap.net == p.state.mates[gap.net]) break;
        } else if (!l.pour[gap.net]) try cases.append(a, .{ .gap = gap });
    }
    if (try p.stepUntangle(a, &l, cases.items)) return true;
    if (p.show_progress) std.debug.print("  small boxes: no gain\n", .{});
    // Then what a window finds has to be checked on the whole board, which on a small one
    // takes as long as a try there.
    var box: geom.Box = .{};
    for (board.edges) |e| box = box.with(e.box());
    if (l.anyPour() and l.nodesIn(box) < big_board) return false;
    if (try p.stepAgain(a, &l, all, cases.items)) return true;
    if (m.parts.len == 0) return false;
    for (cases.items) |*c| c.looks = try p.looksFor(a, &l, c.gap.net);
    // Quick ones first: moves with a small window, then the others, then rerouting without a move.
    // Each net gets some tries in turn, so that a hopeless one doesn't use up the time.
    for (std.enums.values(Cost)) |cost| {
        for (cases.items) |*c| c.next = 0;
        while (!p.stopped()) {
            var some: std.ArrayList(*Look) = .empty;
            for (cases.items) |*c| {
                var n: usize = 0;
                while (c.next < c.looks.len and n < 8) : (c.next += 1) if (l.costOf(c.looks[c.next]) == cost) {
                    try some.append(a, &c.looks[c.next]);
                    n += 1;
                };
            }
            if (some.items.len == 0) break;
            if (try p.lookAt(&l, some.items)) return true;
        }
        if (p.show_progress) for (cases.items) |c| report(&l, c, cost);
    }
    return false;
}
const Cost = enum { again, small, big, no_move };
const Again = struct { net: u16, seed: u64 };
/// Makes room for one net at a time, in small boxes. Several nets are tried side by side.
const Knot = struct {
    net: u16,
    seed: u64,
    arena: std.heap.ArenaAllocator,
    /// Route it anew, and shorter than this.
    below: ?f64 = null,
    done: bool = false,
    tracks: ?[]const Board.Item = null,
    opened: []const Untangle.Opened = &.{},
};
const Knots = struct {
    p: *Placer,
    l: *const Local,
    fixed: []const bool,
    yields: ?[]const bool = null,
    all: []Knot,
    count: std.atomic.Value(usize) = .init(0),
    next: std.atomic.Value(usize) = .init(0),
    found: std.atomic.Value(bool) = .init(false),
    /// The number of an error, or 0.
    failed: std.atomic.Value(u16) = .init(0),

    fn run(k: *Knots) !void {
        var threads: [16]?std.Thread = @splat(null);
        for (threads[1..@max(1, @min(k.p.threads, threads.len))]) |*t| t.* = std.Thread.spawn(.{}, Knots.work, .{k}) catch null;
        k.work();
        for (threads) |t| if (t) |x| x.join();
        k.p.tries += k.count.load(.monotonic);
        if (k.failed.load(.monotonic) != 0) return @errorFromInt(k.failed.load(.monotonic));
    }
    fn work(k: *Knots) void {
        while (!k.found.load(.monotonic) and !k.p.stopped()) {
            const i = k.next.fetchAdd(1, .monotonic);
            if (i >= k.all.len) return;
            k.one(&k.all[i]) catch |e| {
                k.failed.store(@intFromError(e), .monotonic);
                return;
            };
            _ = k.count.fetchAdd(1, .monotonic);
            if (k.all[i].tracks != null) k.found.store(true, .monotonic);
        }
    }
    fn one(k: *Knots, x: *Knot) !void {
        var u: Untangle = .{ .gpa = k.p.gpa, .a = x.arena.allocator(), .board = k.l.board, .config = k.p.config, .shift = k.p.shift, .fixed = k.fixed, .stop = k.p.stop, .seed = x.seed, .yields = k.yields };
        defer x.done = true;
        if (x.below) |most| {
            var others: std.ArrayList(Board.Item) = .empty;
            for (k.l.before.items) |i| if (i.net != x.net) try others.append(x.arena.allocator(), i);
            const found = try u.solve(x.net, others.items, 2) orelse return;
            // Neither may the others make up for it.
            const all = trackLength(k.l.before.items, null) - trackLength(found, null);
            if (trackLength(found, x.net) > most or all < min_gain_mm or try Untangle.openEnds(k.p.gpa, k.l.board, x.net, found) > 0) return;
            x.tracks = found;
            return;
        }
        x.tracks = try u.solve(x.net, k.l.before.items, 2);
        x.opened = u.opened.items;
        x.done = true;
    }
};
fn stepUntangle(p: *Placer, a: std.mem.Allocator, l: *const Local, cases: []const Case) !bool {
    const fixed = try a.dupe(bool, l.fixed);
    for (fixed, p.state.mates) |*f, mate| f.* = f.* or mate != 0;
    // Leave time for moving parts, if any may. After a swap little has changed.
    const rounds = if (p.swaps > 0) 1 else if (l.m.parts.len > 0) @min(2, p.passes) else p.passes;
    var idle: u32 = 0;
    while (idle < rounds and !p.stopped()) : (idle += 1) {
        var all: std.ArrayList(Knot) = .empty;
        for (cases) |c| if (!fixed[c.gap.net]) {
            try all.append(a, .{ .net = c.gap.net, .seed = p.seed, .arena = .init(p.gpa) });
            p.seed += 1;
        };
        if (all.items.len == 0) return false;
        // Not always the same ones first.
        std.mem.rotate(Knot, all.items, p.seed % all.items.len);
        for (p.again.items) |old| if (try Untangle.openEnds(p.gpa, l.board, old.net, l.before.items) > 0)
            try all.insert(a, 0, .{ .net = old.net, .seed = old.seed, .arena = .init(p.gpa) });
        p.again.clearRetainingCapacity();
        defer for (all.items) |*x| x.arena.deinit();
        var k: Knots = .{ .p = p, .l = l, .fixed = fixed, .all = all.items };
        try k.run();
        var taken = false;
        for (all.items) |x| if (x.tracks) |tracks| {
            if (taken) try p.again.append(p.gpa, .{ .net = x.net, .seed = x.seed }) else taken = try p.take(a, l, tracks, .room);
        };
        if (taken) return true;
    }
    return false;
}
/// Less isn't worth the change.
const min_gain_mm = 5;
fn trackLength(tracks: []const Board.Item, net: ?u16) f64 {
    var sum: f64 = 0;
    for (tracks) |x| if (x.kind == .track and (net == null or x.net == net.?)) for (x.shapes) |s| {
        for (s.pts[0 .. s.pts.len - 1], s.pts[1..]) |a, b| sum += a.sub(b).len();
    };
    return sum;
}
/// The straight lines that join a net's pads, with the least length in all.
fn directLength(a: std.mem.Allocator, board: *const Board, net: u16) !f64 {
    var at: std.ArrayList(Point) = .empty;
    for (board.items) |x| if (x.net == net and x.kind == .pad and x.shapes.len > 0) {
        const b = x.box();
        try at.append(a, .{ .x = (b.x0 + b.x1) / 2, .y = (b.y0 + b.y1) / 2 });
    };
    var sum: f64 = 0;
    var joined: usize = 1;
    while (joined < at.items.len) : (joined += 1) {
        var least = std.math.inf(f64);
        var best = joined;
        for (at.items[0..joined]) |p| for (at.items[joined..], joined..) |q, j| {
            const d = p.sub(q).len();
            if (d < least) {
                least = d;
                best = j;
            }
        };
        sum += least;
        std.mem.swap(Point, &at.items[joined], &at.items[best]);
    }
    return sum;
}
/// Was a net made this long on purpose, to match others?
fn isMeant(p: *const Placer, board: *const Board, tracks: []const Board.Item, net: u16, length: f64) bool {
    for (p.match) |m| {
        if (!inGroup(m, board.nets[net].name)) continue;
        const by_time = if (m.target_ps) |ps| at_most: {
            var fastest = std.math.inf(f64);
            for (p.config.layers) |l| fastest = @min(fastest, l.ps_per_mm orelse fastest);
            break :at_most ps / fastest;
        } else null;
        if (m.length_mm orelse by_time) |target| {
            if (length <= target + p.config.detour_mm) return true;
            continue;
        }
        // One that is a lot longer than all others really is on a detour.
        for (board.nets, 0..) |other, i| {
            if (i != net and i != p.state.mates[net] and inGroup(m, other.name) and trackLength(tracks, @intCast(i)) > 0.8 * length) return true;
        }
    }
    return false;
}
fn inGroup(m: Config.Match, name: []const u8) bool {
    return for (m.nets) |glob| {
        if (Rules.globMatch(glob, name)) break true;
    } else false;
}
/// Routes nets anew that go a long way round. Returns null if there are none.
fn stepShorten(p: *Placer) !?bool {
    var temp: std.heap.ArenaAllocator = .init(p.gpa);
    defer temp.deinit();
    const a = temp.allocator();
    const board = try Board.load(a, p.state.source, p.rules);
    const m: Mover = try .init(a, &board, &p.config);
    var before = try Board.load(a, p.state.routed, p.rules);
    before.items = before.items[board.items.len..];
    const l: Local = try .init(a, p, &board, &before, &m);
    const fixed = try a.dupe(bool, l.fixed);
    for (fixed, p.state.mates) |*f, mate| f.* = f.* or mate != 0;
    var all: std.ArrayList(Knot) = .empty;
    defer for (all.items) |*x| x.arena.deinit();
    const Sum = struct { net: u16, length: f64 };
    var sums: std.ArrayList(Sum) = .empty;
    const has = try a.alloc(bool, board.nets.len);
    @memset(has, false);
    for (before.items) |x| has[x.net] = true;
    for (p.state.gaps) |g| has[g.net] = false;
    for (has, fixed, 0..) |yes, f, i| if (yes and !f) {
        const length = trackLength(before.items, @intCast(i));
        const direct = try directLength(a, &board, @intCast(i));
        if (length > direct + p.config.detour_mm and length > 1.5 * direct and !p.isMeant(&board, before.items, @intCast(i), length)) try sums.append(a, .{ .net = @intCast(i), .length = length });
    };
    if (sums.items.len == 0) return null;
    // The longest first.
    std.mem.sort(Sum, sums.items, {}, struct {
        fn f(_: void, x: Sum, y: Sum) bool {
            return x.length > y.length;
        }
    }.f);
    for (sums.items) |x| {
        try all.append(a, .{ .net = x.net, .seed = p.seed, .below = x.length - min_gain_mm, .arena = .init(p.gpa) });
        p.seed += 1;
    }
    var k: Knots = .{ .p = p, .l = &l, .fixed = fixed, .all = all.items };
    try k.run();
    for (all.items, sums.items) |x, old| if (x.tracks) |tracks| if (try p.take(a, &l, tracks, .{ .shorter = .{ .net = x.net, .from = old.length, .to = trackLength(tracks, x.net) } })) {
        p.shortened += 1;
        return true;
    };
    return false;
}
/// Lets an open net have the place of another one, which is open then instead. That gains
/// nothing by itself, but the other may find a way elsewhere.
fn stepSwap(p: *Placer) !bool {
    if (p.swaps >= 10 * p.passes or p.stopped()) return false;
    var temp: std.heap.ArenaAllocator = .init(p.gpa);
    defer temp.deinit();
    const a = temp.allocator();
    const board = try Board.load(a, p.state.source, p.rules);
    const m: Mover = try .init(a, &board, &p.config);
    var before = try Board.load(a, p.state.routed, p.rules);
    before.items = before.items[board.items.len..];
    const l: Local = try .init(a, p, &board, &before, &m);
    const fixed = try a.dupe(bool, l.fixed);
    for (fixed, p.state.mates) |*f, mate| f.* = f.* or mate != 0;
    const yields = try a.alloc(bool, board.nets.len);
    for (yields, p.safe_until) |*y, until| y.* = until <= p.swaps_done;
    // Each time with other ways through.
    for (0..2 * p.passes) |_| {
        var all: std.ArrayList(Knot) = .empty;
        defer for (all.items) |*x| x.arena.deinit();
        for (p.state.gaps, 0..) |g, i| {
            for (p.state.gaps[0..i]) |o| {
                if (o.net == g.net) break;
            } else if (!fixed[g.net]) {
                try all.append(a, .{ .net = g.net, .seed = p.seed, .arena = .init(p.gpa) });
                p.seed += 1;
            }
        }
        if (all.items.len == 0) return false;
        std.mem.rotate(Knot, all.items, p.seed % all.items.len);
        var k: Knots = .{ .p = p, .l = &l, .fixed = fixed, .yields = yields, .all = all.items };
        try k.run();
        for (all.items) |x| if (x.tracks) |tracks| if (try p.take(a, &l, tracks, if (x.opened.len > 0) .{ .place = x.opened } else .room)) {
            p.swaps += 1;
            p.swaps_done += 1;
            p.safe_until[x.net] = p.swaps_done + 8;
            return true;
        };
        if (p.stopped()) return false;
    }
    return false;
}
const Why = union(enum) {
    room,
    /// These are open instead.
    place: []const Untangle.Opened,
    shorter: struct { net: u16, from: f64, to: f64 },
};
/// Makes these tracks the new state.
fn take(p: *Placer, a: std.mem.Allocator, l: *const Local, tracks: []const Board.Item, why: Why) !bool {
    const source = p.state.source;
    const end = std.mem.lastIndexOfScalar(u8, source, ')').?;
    var out: std.Io.Writer.Allocating = .init(a);
    var ids: std.Random.DefaultPrng = .init(p.seed);
    try out.writer.writeAll(std.mem.trimEnd(u8, source[0..end], " \t\r\n"));
    try out.writer.writeByte('\n');
    for (tracks) |x| {
        if (x.node) |n| try out.writer.print("\t{s}\n", .{l.before.source[n.start..n.end]}) else try output.item(&out.writer, l.board, x, ids.random());
    }
    try out.writer.writeAll(source[end..]);
    var gaps: std.ArrayList(Gap) = .empty;
    for (p.state.gaps, 0..) |g, i| {
        var before: usize = 0;
        for (p.state.gaps[0..i]) |o| before += @intFromBool(o.net == g.net);
        if (before < try Untangle.openEnds(p.gpa, l.board, g.net, tracks)) try gaps.append(a, g);
    }
    if (why == .place) for (why.place) |x| for (0..x.more) |_| try gaps.append(a, .{ .net = x.net, .at = x.at });
    var s: State = .{ .source = source, .routed = out.written(), .missing = gaps.items.len, .gaps = gaps.items, .mates = p.state.mates };
    if (l.anyPour()) s = try p.whole(a, s.source, s.routed, &.{});
    if (s.missing > p.state.missing or (why == .room and s.missing == p.state.missing)) return false;
    if (try p.splitsPair(a, s)) return false;
    if (p.show_progress) switch (why) {
        .shorter => |x| std.debug.print("  {s} has {d:.1} mm of track instead of {d:.1}\n", .{ l.board.nets[x.net].name, x.to, x.from }),
        else => std.debug.print("  {s}: {d} connections missing\n", .{ try p.closedBy(a, l.board, s.gaps, if (why == .place) "taking a place" else "making room"), s.missing }),
    };
    p.state = .{ .source = p.state.source, .routed = try p.arena.dupe(u8, s.routed), .missing = s.missing, .gaps = try p.arena.dupe(Gap, s.gaps), .mates = p.state.mates };
    return true;
}
/// Works out for one net what to route again.
const Study = struct {
    arena: std.heap.ArenaAllocator,
    opens: []const Explain.Open = &.{},

    fn work(all: []Study, next: *std.atomic.Value(usize), p: *Placer, l: *const Local, items: []const Board.Item, cases: []const Case) void {
        while (true) {
            const i = next.fetchAdd(1, .monotonic);
            if (i >= all.len) return;
            all[i].find(p, l, items, cases[i].gap.net) catch {};
        }
    }
    fn find(x: *Study, p: *Placer, l: *const Local, items: []const Board.Item, net: u16) !void {
        const a = x.arena.allocator();
        var mine: std.ArrayList(usize) = .empty;
        for (items, 0..) |y, i| if (y.net == net) try mine.append(a, i);
        var out: std.ArrayList(Explain.Open) = .empty;
        try Explain.findNet(a, a, l.board, items, &p.config, p.shift, net, mine.items, &out);
        x.opens = out.items;
    }
};
/// Takes out the nets that close in an open connection, and routes them all together.
fn stepAgain(p: *Placer, a: std.mem.Allocator, l: *const Local, items: []const Board.Item, cases: []const Case) !bool {
    const studies = try a.alloc(Study, cases.len);
    for (studies) |*x| x.* = .{ .arena = .init(p.gpa) };
    defer for (studies) |x| x.arena.deinit();
    var next: std.atomic.Value(usize) = .init(0);
    var threads: [4]?std.Thread = @splat(null);
    for (&threads) |*t| t.* = std.Thread.spawn(.{}, Study.work, .{ studies, &next, p, l, items, cases }) catch null;
    Study.work(studies, &next, p, l, items, cases);
    for (threads) |t| if (t) |x| x.join();

    // Once each time, with swaps in between.
    if (p.idle < p.passes) {
        for ([_]usize{ 6, 12, 24 }) |size| {
            var looks: std.ArrayList(*Look) = .empty;
            for (studies, cases) |x, c| for (x.opens) |o| {
                const nets = try l.group(a, c.gap.net, o, size);
                var window: geom.Box = .{};
                for (nets) |n| window = window.with(l.boxes[n]);
                const look_one = try a.create(Look);
                look_one.* = .{ .net = c.gap.net, .part = null, .window = window.grown(margin_mm), .again = nets, .seed = p.seed, .arena = .init(p.gpa) };
                p.seed += 1;
                try looks.append(a, look_one);
            };
            std.mem.sort(*Look, looks.items, l.*, struct {
                fn f(k: Local, x: *Look, y: *Look) bool {
                    return k.nodesIn(x.window) < k.nodesIn(y.window);
                }
            }.f);
            var from: usize = 0;
            while (from < looks.items.len) {
                if (p.stopped()) return false;
                // Those of about the same size together.
                var to = from + 1;
                while (to < looks.items.len and l.nodesIn(looks.items[to].window) < @max(1e6, 2 * l.nodesIn(looks.items[from].window))) to += 1;
                if (try p.lookAt(l, looks.items[from..to])) {
                    p.idle = 0;
                    return true;
                }
                from = to;
            }
            if (looks.items.len == 0) return false;
            if (p.show_progress) std.debug.print("  routed {d} groups of up to {d} nets again: no gain\n", .{ looks.items.len, size });
        }
        p.idle += 1;
    }
    return false;
}
/// In grid points.
const small_window = 1e6;
const big_board = 8e6;

fn looksFor(p: *Placer, a: std.mem.Allocator, l: *const Local, net: u16) ![]Look {
    var out: std.ArrayList(Look) = .empty;
    if (!p.tried.contains(.{ .net = net, .footprint = std.math.maxInt(u32), .x = 0, .y = 0 }))
        try out.append(a, .{ .net = net, .part = null, .window = l.windowFor(net, null).?, .arena = .init(p.gpa) });
    var at: std.ArrayList(Point) = .empty;
    for (p.state.gaps) |g| if (g.net == net) try at.append(a, g.at);
    const parts = try l.m.candidates(net, at.items, try l.way(a, net));
    const places = try a.alloc([]const Point, parts.len);
    var most: usize = 0;
    for (parts, places) |part, *x| {
        x.* = &.{};
        if (l.windowFor(net, part) == null) continue;
        x.* = try l.m.placesFor(part, p.total[l.m.parts[part].footprint]);
        most = @max(most, x.len);
    }
    // Short moves of all parts first.
    for (0..most) |i| for (parts, places) |part, x| if (i < x.len and !p.tried.contains(p.keyOf(l, net, part, x[i])))
        try out.append(a, .{ .net = net, .part = part, .by = x[i], .window = l.windowFor(net, part).?, .arena = .init(p.gpa) });
    return out.items;
}
fn keyOf(p: *const Placer, l: *const Local, net: u16, part: ?usize, by: Point) Key {
    const f = if (part) |k| l.m.parts[k].footprint else return .{ .net = net, .footprint = std.math.maxInt(u32), .x = 0, .y = 0 };
    const to = p.total[f].add(by);
    return .{ .net = net, .footprint = f, .x = @intFromFloat(@round(to.x * 100)), .y = @intFromFloat(@round(to.y * 100)) };
}

/// Returns true if one of the tries helped.
fn lookAt(p: *Placer, l: *const Local, looks: []const *Look) !bool {
    var nodes: f64 = 1;
    for (looks) |x| nodes = @max(nodes, l.nodesIn(x.window));
    // Not too much memory at once.
    const at_once = @max(1, @min(p.threads, 16, @as(usize, @intFromFloat(12e6 / nodes))));
    defer for (looks) |x| {
        _ = x.arena.reset(.free_all);
    };
    while (!p.stopped()) {
        var crew: Crew = .{ .p = p, .l = l, .looks = looks };
        var threads: [16]?std.Thread = @splat(null);
        for (threads[1..at_once]) |*t| t.* = std.Thread.spawn(.{}, Crew.work, .{&crew}) catch null;
        crew.work();
        for (threads) |t| if (t) |x| x.join();
        if (crew.failed.load(.monotonic) != 0) return @errorFromInt(crew.failed.load(.monotonic));
        var left = false;
        // The first counts, so that the outcome doesn't depend on thread timing.
        for (looks) |x| {
            if (x.outcome == .waiting) left = true;
            if (x.outcome != .better) continue;
            if (try p.accept(l, x)) return true;
            x.outcome = .cuts_pour;
        }
        if (!left) break;
    }
    for (looks) |x| if (x.outcome != .waiting) {
        p.tries += 1;
        if (x.again == null) try p.tried.put(p.gpa, p.keyOf(l, x.net, x.part, x.by), {});
    };
    return false;
}
/// Makes the outcome of a try the new state, unless it does harm elsewhere.
/// Whether a result leaves the two tracks of a finished pair too far apart in length, if it
/// wasn't as bad before.
fn splitsPair(p: *Placer, a: std.mem.Allocator, s: State) !bool {
    const limit = p.config.pair_apart_mm;
    if (limit == 0) return false;
    const now = try p.lengths(a, s);
    const before = try p.lengths(a, p.state);
    for (s.mates, 0..) |mate, i| if (mate > i) {
        const apart = @abs(now[i] - now[mate]);
        // Not a number if one of the two is still open.
        if (!(apart > limit)) continue;
        if (!(apart <= @abs(before[i] - before[mate]) + 0.1)) return true;
    };
    return false;
}
/// Per net: the length of its tracks, or not a number if it is still open.
fn lengths(p: *Placer, a: std.mem.Allocator, s: State) ![]const f64 {
    const board = try Board.load(a, s.routed, p.rules);
    const out = try a.alloc(f64, board.nets.len);
    @memset(out, 0);
    for (board.items) |x| if (x.kind == .track) for (x.shapes) |shape| for (shape.pts[0 .. shape.pts.len - 1], shape.pts[1..]) |q, w| {
        out[x.net] += q.sub(w).len();
    };
    for (s.gaps) |g| out[g.net] = std.math.nan(f64);
    return out;
}
/// Says which nets have fewer open connections than before, and which have more. The first need
/// not be the net that a try was made for.
fn closedBy(p: *Placer, a: std.mem.Allocator, board: *const Board, gaps: []const Gap, how: []const u8) ![]const u8 {
    const change = try a.alloc(i32, board.nets.len);
    @memset(change, 0);
    for (p.state.gaps) |g| change[g.net] -= 1;
    for (gaps) |g| change[g.net] += 1;
    var out: std.Io.Writer.Allocating = .init(a);
    for ([_]i32{ -1, 1 }, [_][]const u8{ "", ", which opened " }) |sign, before| {
        var first = true;
        for (change, board.nets) |n, net| if (n * sign > 0) {
            try out.writer.writeAll(if (first) before else ", ");
            try out.writer.writeAll(net.name);
            if (@abs(n) > 1) try out.writer.print(" ({d})", .{@abs(n)});
            first = false;
        };
        if (sign < 0) try out.writer.print(" closed by {s}", .{how});
    }
    return out.written();
}
fn accept(p: *Placer, l: *const Local, x: *Look) !bool {
    var s = x.state.?;
    if (l.anyPour()) {
        s = try p.whole(x.arena.allocator(), s.source, s.routed, &.{});
        if (s.missing >= p.state.missing) return false;
    }
    if (try p.splitsPair(x.arena.allocator(), s)) return false;
    if (p.show_progress) {
        const how = if (x.part) |k|
            try std.fmt.allocPrint(x.arena.allocator(), "moving {s} by {d:.2}, {d:.2}", .{ l.board.footprints[l.m.parts[k].footprint].ref, x.by.x + 0.0, x.by.y + 0.0 })
        else
            try std.fmt.allocPrint(x.arena.allocator(), "routing {d} nets again", .{if (x.again) |n| n.len else 0});
        std.debug.print("  {s}: {d} connections missing\n", .{ try p.closedBy(x.arena.allocator(), l.board, s.gaps, how), s.missing });
    }
    p.state = .{ .source = try p.arena.dupe(u8, s.source), .routed = try p.arena.dupe(u8, s.routed), .missing = s.missing, .gaps = try p.arena.dupe(Gap, s.gaps), .mates = p.state.mates };
    if (x.part) |k| {
        const total = &p.total[l.m.parts[k].footprint];
        total.* = total.add(x.by);
    }
    p.tries += 1;
    return true;
}

/// Says what came of the tries for a net that didn't help.
fn report(l: *const Local, c: Case, cost: Cost) void {
    var count: usize = 0;
    var hit: usize = 0;
    var cut: usize = 0;
    for (c.looks) |x| if (l.costOf(x) == cost and x.outcome != .waiting) {
        count += 1;
        hit += @intFromBool(x.outcome == .hits_track);
        cut += @intFromBool(x.outcome == .cuts_pour);
    };
    if (count > 0) std.debug.print("  {s} at {d:.2}, {d:.2}: no use in {d} tries {s}, {d} of them with the part on a track that stays, {d} cut up a copper area\n", .{ l.board.nets[c.gap.net].name, c.gap.at.x, c.gap.at.y, count, if (cost == .no_move) "without a move" else "to move a part", hit, cut });
}

fn look(p: *Placer, l: *const Local, x: *Look) !void {
    const net = x.net;
    const a = x.arena.allocator();
    const nets = x.again orelse try l.netsIn(a, x.window);
    const inside = try a.alloc(bool, l.board.nets.len);
    @memset(inside, false);
    for (nets) |n| inside[n] = true;

    // Tracks of other nets are part of the board here.
    var stay: std.ArrayList(Board.Item) = .empty;
    var change: std.ArrayList(Board.Item) = .empty;
    for (l.before.items) |i| {
        if (inside[i.net]) try change.append(a, i) else if (x.window.grown(1).meets(i.box())) try stay.append(a, i);
    }
    const move: ?Mover.Move = if (x.part) |k| .{ .part = k, .by = x.by } else null;
    if (move) |v| if (!l.m.clearOf(v, stay.items)) {
        x.outcome = .hits_track;
        return;
    };
    var items: std.ArrayList(Board.Item) = .empty;
    for (if (move) |v| try l.m.itemsAfter(a, v) else l.board.items) |i| if (x.window.grown(1).meets(i.box())) try items.append(a, i);
    try items.appendSlice(a, stay.items);
    var board = l.board.*;
    board.items = items.items;
    var before = l.before.*;
    before.items = change.items;

    var config = p.config;
    // Without a move there is just one try, so take more time.
    if (x.part == null) config.repair_passes = 3;
    if (x.again != null) {
        config.max_rounds = 25;
        config.cleanup_passes = 1;
        config.batch = 1;
        config.repair_passes = 1;
    }
    var s: Space = try .initWindow(a, &board, &config, nets, x.window, p.shift);
    defer s.deinit();
    const from: Resume = try .find(a, &s, &before);
    const r: *Router = try .init(p.gpa, a, &s, x.seed, 1);
    defer r.deinit();
    if (x.again == null) r.resumed = &from else {
        r.quick = true;
        r.repair_after = true;
    }
    r.stop = p.stop;
    var others: std.ArrayList(u16) = .empty;
    var missing: usize = 0;
    for (p.state.gaps) |g| if (inside[g.net]) {
        missing += 1;
        if (g.net != net and g.net != p.state.mates[net]) try others.append(a, g.net);
    };
    r.given_up = others.items;
    const result = try r.run();
    x.outcome = .still_open;
    if (result.missing >= missing) return;

    // The file with all tracks that stay, and then the new ones.
    const source = if (move) |v| try l.m.apply(a, v) else p.state.source;
    const end = std.mem.lastIndexOfScalar(u8, source, ')').?;
    var all: std.Io.Writer.Allocating = .init(a);
    try all.writer.writeAll(std.mem.trimEnd(u8, source[0..end], " \t\r\n"));
    for (l.before.items) |i| if (!inside[i.net]) if (i.node) |n| try all.writer.print("\n\t{s}", .{l.before.source[n.start..n.end]});
    try all.writer.writeByte('\n');
    board.root.end = all.written().len + 1;
    try all.writer.writeAll(source[end..]);
    board.source = all.written();
    var out: std.Io.Writer.Allocating = .init(a);
    try output.write(&out.writer, &s, result.links, result.wires, result.tuned);
    var gaps: std.ArrayList(Gap) = .empty;
    for (p.state.gaps) |g| if (!inside[g.net]) try gaps.append(a, g);
    try gaps.appendSlice(a, try gapsOf(a, &s, result));
    x.state = .{ .source = source, .routed = out.written(), .missing = p.state.missing - missing + result.missing, .gaps = gaps.items, .mates = p.state.mates };
    x.outcome = .better;
}
