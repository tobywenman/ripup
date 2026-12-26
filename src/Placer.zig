//! Tries small moves of parts to close the connections that a finished run left open. Each
//! try keeps all tracks that still fit, and counts only if fewer connections are missing.
const std = @import("std");
const Board = @import("Board.zig");
const Config = @import("Config.zig");
const Mover = @import("Mover.zig");
const Resume = @import("Resume.zig");
const Router = @import("Router.zig");
const Rules = @import("Rules.zig");
const Space = @import("Space.zig");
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
pub fn run(gpa: std.mem.Allocator, arena: std.mem.Allocator, rules: Rules, config: *const Config, shift: Point, start: State, threads: usize, stop: ?Router.Stop) !Outcome {
    var c = config.*;
    // The final run after the moves does the rest.
    c.pair_skew_mm = 0;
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
        .total = try arena.alloc(Point, first.footprints.len),
    };
    @memset(p.total, .{ .x = 0, .y = 0 });
    defer p.tried.deinit(gpa);
    // In windows first, as that is far quicker.
    while (p.state.missing > 0) if (!try p.stepWindow() and !try p.step()) break;
    var moves: std.ArrayList(Moved) = .empty;
    for (p.total, first.footprints) |by, f| if (by.len() > 1e-6) try moves.append(arena, .{ .ref = f.ref, .from = f.pos, .to = f.pos.add(by), .angle = f.angle });
    return .{ .state = p.state, .moves = moves.items, .tries = p.tries };
}
fn stopped(p: *Placer) bool {
    return if (p.stop) |s| s.cleanup() else false;
}

const Trial = struct {
    move: Mover.Move,
    net: u16,
    arena: std.heap.ArenaAllocator,
    state: ?State = null,
    failed: bool = false,

    fn work(t: *Trial, p: *Placer, m: *const Mover, before: *const Board) void {
        t.state = p.attempt(t, m, before) catch blk: {
            t.failed = true;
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
            if (t.failed) return error.OutOfMemory;
            if (t.state) |s| if (s.missing < p.state.missing and (best == null or s.missing < best.?.state.?.missing)) {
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
    if (result.missing < p.state.missing) try output.write(&out.writer, &s, result.links, result.wires, result.tuned);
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
        return if (x.part == null) .no_move else if (l.nodesIn(x.window) > small_window) .big else .small;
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
        for (l.board.items, gone) |x, g| if (!g and window.meets(x.box())) try items.append(a, x);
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
    failed: std.atomic.Value(bool) = .init(false),

    fn work(c: *Crew) void {
        while (!c.found.load(.monotonic) and !c.p.stopped()) {
            const i = c.next.fetchAdd(1, .monotonic);
            if (i >= c.looks.len) return;
            const x = c.looks[i];
            if (x.outcome != .waiting) continue;
            c.p.look(c.l, x) catch {
                c.failed.store(true, .monotonic);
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
    if (m.parts.len == 0) return false;
    var before = try Board.load(a, p.state.routed, p.rules);
    before.items = before.items[board.items.len..];
    const l: Local = try .init(a, p, &board, &before, &m);
    // Then what a window finds has to be checked on the whole board, which on a small one
    // takes as long as a try there.
    var box: geom.Box = .{};
    for (board.edges) |e| box = box.with(e.box());
    if (l.anyPour() and l.nodesIn(box) < big_board) return false;

    var cases: std.ArrayList(Case) = .empty;
    for (p.state.gaps) |gap| {
        for (cases.items) |c| {
            if (c.gap.net == gap.net or c.gap.net == p.state.mates[gap.net]) break;
        } else if (!l.pour[gap.net]) try cases.append(a, .{ .gap = gap });
    }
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
const Cost = enum { small, big, no_move };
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
        if (crew.failed.load(.monotonic)) return error.OutOfMemory;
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
        try p.tried.put(p.gpa, p.keyOf(l, x.net, x.part, x.by), {});
    };
    return false;
}
/// Makes the outcome of a try the new state, unless it does harm elsewhere.
fn accept(p: *Placer, l: *const Local, x: *Look) !bool {
    var s = x.state.?;
    if (l.anyPour()) {
        s = try p.whole(x.arena.allocator(), s.source, s.routed, &.{});
        if (s.missing >= p.state.missing) return false;
    }
    if (p.show_progress) {
        const name = l.board.nets[x.net].name;
        if (x.part) |k| {
            std.debug.print("  moving {s} by {d:.2}, {d:.2} closes {s}: {d} connections missing\n", .{ l.board.footprints[l.m.parts[k].footprint].ref, x.by.x + 0.0, x.by.y + 0.0, name, s.missing });
        } else std.debug.print("  {s} closed without a move: {d} connections missing\n", .{ name, s.missing });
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
    const nets = try l.netsIn(a, x.window);
    const inside = try a.alloc(bool, l.board.nets.len);
    @memset(inside, false);
    for (nets) |n| inside[n] = true;

    // Tracks of other nets are part of the board here.
    var stay: std.ArrayList(Board.Item) = .empty;
    var change: std.ArrayList(Board.Item) = .empty;
    for (l.before.items) |i| {
        if (inside[i.net]) try change.append(a, i) else if (x.window.meets(i.box())) try stay.append(a, i);
    }
    const move: ?Mover.Move = if (x.part) |k| .{ .part = k, .by = x.by } else null;
    if (move) |v| if (!l.m.clearOf(v, stay.items)) {
        x.outcome = .hits_track;
        return;
    };
    var items: std.ArrayList(Board.Item) = .empty;
    for (if (move) |v| try l.m.itemsAfter(a, v) else l.board.items) |i| if (x.window.meets(i.box())) try items.append(a, i);
    try items.appendSlice(a, stay.items);
    var board = l.board.*;
    board.items = items.items;
    var before = l.before.*;
    before.items = change.items;

    var config = p.config;
    // Without a move there is just one try, so take more time.
    if (x.part == null) config.repair_passes = 3;
    var s: Space = try .initWindow(a, &board, &config, nets, x.window, p.shift);
    defer s.deinit();
    const from: Resume = try .find(a, &s, &before);
    const r: *Router = try .init(p.gpa, a, &s, 0, 1);
    defer r.deinit();
    r.resumed = &from;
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
