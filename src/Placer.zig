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
    c.repair_passes = @min(1, c.repair_passes);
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
        .total = try arena.alloc(Point, first.footprints.len),
    };
    @memset(p.total, .{ .x = 0, .y = 0 });
    while (p.state.missing > 0 and try p.step()) {}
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
        for (m.parts) |part| for (part.items) |k| {
            gone[k] = !open[board.items[k].net];
        };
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
        p.state = .{ .source = try p.arena.dupe(u8, s.source), .routed = try p.arena.dupe(u8, s.routed), .missing = s.missing, .gaps = try p.arena.dupe(Gap, s.gaps) };
        const total = &p.total[m.parts[t.move.part].footprint];
        total.* = total.add(t.move.by);
        return true;
    }
    return false;
}

/// Routes the board with one part moved. The result lives in the trial's arena.
fn attempt(p: *Placer, t: *Trial, m: *const Mover, before: *const Board) !State {
    const a = t.arena.allocator();
    const source = try m.apply(a, t.move);
    const board = try Board.load(a, source, p.rules);
    var s = try Space.initShifted(a, &board, &p.config, p.shift);
    defer s.deinit();
    const from: Resume = try .find(a, &s, before);
    const r: *Router = try .init(p.gpa, a, &s, 0, 1);
    defer r.deinit();
    r.resumed = &from;
    r.stop = p.stop;
    // Numbers of nets stay the same, as only coordinates change in the file.
    var given_up: std.ArrayList(u16) = .empty;
    for (p.state.gaps) |g| if (g.net != t.net and g.net != s.mate[t.net]) try given_up.append(a, g.net);
    r.given_up = given_up.items;
    const result = try r.run();
    var out: std.Io.Writer.Allocating = .init(a);
    if (result.missing < p.state.missing) try output.write(&out.writer, &s, result.links, result.wires, result.tuned);
    return .{ .source = source, .routed = out.written(), .missing = result.missing, .gaps = try gapsOf(a, &s, result) };
}
