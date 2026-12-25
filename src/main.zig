const std = @import("std");
const ar = @import("ripup");
const Io = std.Io;

const usage =
    \\usage:
    \\  ripup info  <board.kicad_pcb>
    \\  ripup strip <board.kicad_pcb> <out.kicad_pcb>
    \\  ripup route <board.kicad_pcb> <out.kicad_pcb> [settings.zon]
    \\
    \\strip removes tracks and vias, except locked ones.
    \\route keeps the tracks that are already there and adds the missing ones.
    \\The net classes are read from the .kicad_pro file next to the board.
    \\Refill the zones afterwards: kicad-cli pcb drc --refill-zones --save-board <out>
    \\
;

/// Set by Ctrl-C or a request to end the program. A second one ends it at once.
var asked: std.atomic.Value(bool) = .init(false);
fn onSignal(_: std.posix.SIG) callconv(.c) void {
    asked.store(true, .monotonic);
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return fail(usage, .{});
    const command = std.meta.stringToEnum(enum { info, strip, route }, args[1]) orelse return fail(usage, .{});
    if (command != .info and args.len < 4) return fail(usage, .{});
    const path = args[2];
    const source = readFile(io, arena, path) catch |e| return fail("cannot read {s}: {t}\n", .{ path, e });

    if (command == .strip) {
        const root = ar.sexpr.parse(arena, source) catch |e| return fail("cannot parse {s}: {t}\n", .{ path, e });
        var out: Io.Writer.Allocating = .init(arena);
        const removed = try ar.output.strip(&out.writer, source, root);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[3], .data = out.written() });
        std.debug.print("removed {d} tracks and vias\n", .{removed});
        return 0;
    }

    if (!std.mem.endsWith(u8, path, ".kicad_pcb")) return fail("not a .kicad_pcb file: {s}\n", .{path});
    const pro = try std.mem.concat(arena, u8, &.{ path[0 .. path.len - "pcb".len], "pro" });
    const pro_text = readFile(io, arena, pro) catch |e| return fail("cannot read {s}: {t}\n", .{ pro, e });
    const rules = ar.Rules.parse(arena, pro_text) catch |e| return fail("cannot use {s}: {t}\n", .{ pro, e });
    var board = ar.Board.load(arena, source, rules) catch |e| return fail("cannot use {s}: {t}\n", .{ path, e });

    var config: ar.Config = .{};
    if (args.len > 4) {
        const text = readFile(io, arena, args[4]) catch |e| return fail("cannot read {s}: {t}\n", .{ args[4], e });
        var diag: std.zon.parse.Diagnostics = undefined;
        config = ar.Config.parse(arena, try arena.dupeSentinel(u8, text, 0), &diag) catch {
            diag.log(args[4]);
            return 1;
        };
    }
    config.check() catch return fail("a setting is out of range\n", .{});

    const began = Io.Clock.awake.now(io);
    var space = ar.Space.init(arena, &board, &config, null) catch |e| return fail("cannot set up the grid: {t}\n", .{e});
    var connections: usize = 0;
    for (space.terminals, space.skip) |t, skip| if (!skip) {
        connections += t.len -| 1;
    };
    std.debug.print("{d} nets, {d} pads and tracks, {d} connections to make, {d} x {d} grid on {d} layers\n", .{
        board.nets.len - 1, board.items.len, connections, space.w, space.h, board.layers.len,
    });
    if (command == .info) {
        for (rules.classes) |c| std.debug.print("  class {s}: track {d}, clearance {d}, via {d}/{d}\n", .{ c.name, c.track, c.clearance, c.via, c.drill });
        for (space.terminals, 0..) |terms, net| if (terms.len > 1 and !space.skip[net]) for (terms) |t| if (!space.reachable(@intCast(net), t)) {
            const p = space.point(t.nodes[0]);
            std.debug.print("  no room for a {d} mm track at {d:.2}, {d:.2}: {s}\n", .{ board.classOf(@intCast(net)).track, p.x, p.y, board.nets[net].name });
        };
        return 0;
    }

    if (@import("builtin").os.tag != .windows) for ([_]std.posix.SIG{ .INT, .TERM }) |sig|
        std.posix.sigaction(sig, &.{ .handler = .{ .handler = onSignal }, .mask = std.posix.sigemptyset(), .flags = std.posix.SA.RESETHAND }, null);
    const cpus = std.Thread.getCpuCount() catch 1;
    const all_threads = if (config.threads == 0) cpus else config.threads;

    if (config.fine_pass) if (try fineRoutes(arena, &space, all_threads, stopAt(io, began, config.time_limit_s / 4))) |text| {
        // The fine routes are now part of the board, as if they had always been there.
        space.deinit();
        board = try ar.Board.load(arena, text, rules);
        space = try ar.Space.init(arena, &board, &config, null);
    };

    const count = @min(config.attempts, all_threads);
    var team: Team = .{ .space = &space, .io = io, .threads = all_threads / count, .stop = stopAt(io, began, config.time_limit_s) };
    const threads = try arena.alloc(std.Thread, count);
    for (threads) |*t| t.* = try std.Thread.spawn(.{}, Team.work, .{&team});
    for (threads) |t| t.join();
    const best = team.best orelse return fail("routing failed: {t}\n", .{team.err orelse error.Unknown});

    var out: Io.Writer.Allocating = .init(arena);
    try ar.output.write(&out.writer, &space, best.links, best.wires, best.tuned);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[3], .data = out.written() });
    std.debug.print("{d} connections missing, {d} vias, {d:.1} mm of track, {d} rounds, {d} ms\n", .{
        best.missing, best.vias, best.length_mm, best.rounds, began.untilNow(io, .awake).toMilliseconds(),
    });
    if (best.pairs > 0) std.debug.print("{d} of {d} differential pairs run side by side, for {d:.0}% of the length of all pairs\n", .{ best.coupled, best.pairs, best.coupled_share * 100 });
    if (best.lengths.compared > 0) std.debug.print("{d} of {d} nets and pairs to match have the right length\n", .{ best.lengths.matched, best.lengths.compared });
    for (best.lengths.unmeasured) |net| std.debug.print("  length not compared: {s}\n", .{board.nets[net].name});
    for (best.lengths.misses) |m| std.debug.print("  no room to lengthen: {s} is {d:.2} mm short\n", .{ board.nets[m.net].name, m.short_by });
    for (best.gaps, board.nets) |gaps, net| for (gaps) |node| {
        const p = space.point(node);
        std.debug.print("  not connected: {s} at {d:.2}, {d:.2} on {s}\n", .{ net.name, p.x, p.y, board.layers[node / space.area].name });
    };
    return if (best.missing == 0) 0 else 2;
}

/// Leaves the last fifth of the time for untangling what still clashes.
fn stopAt(io: Io, began: Io.Timestamp, seconds: f64) ar.Router.Stop {
    if (seconds == 0) return .{ .io = io, .asked = &asked };
    return .{
        .io = io,
        .asked = &asked,
        .negotiate_until = began.addDuration(.{ .nanoseconds = @intFromFloat(seconds * 0.8 * std.time.ns_per_s) }),
        .until = began.addDuration(.{ .nanoseconds = @intFromFloat(seconds * std.time.ns_per_s) }),
    };
}

/// Routes the nets that need a finer grid. Returns the board with them added, or null if
/// there are none.
fn fineRoutes(arena: std.mem.Allocator, space: *const ar.Space, threads: usize, stop: ar.Router.Stop) !?[]const u8 {
    const gpa = std.heap.smp_allocator;
    var temp: std.heap.ArenaAllocator = .init(gpa);
    defer temp.deinit();
    const nets = nets: {
        const probe: *ar.Router = try .init(gpa, temp.allocator(), space, 0, threads);
        defer probe.deinit();
        var list: std.ArrayList(u16) = .empty;
        // The two nets of a pair stay together.
        for (try probe.unroutable()) |net| for ([_]u16{ net, space.mate[net] }) |n| {
            if (n != 0 and std.mem.indexOfScalar(u16, list.items, n) == null) try list.append(arena, n);
        };
        break :nets list.items;
    };
    if (nets.len == 0) return null;
    _ = temp.reset(.free_all);

    var config = space.config.*;
    config.grid_mm /= 2;
    // The other nets of the groups are not there yet.
    config.match = &.{};
    var fine = try ar.Space.init(temp.allocator(), space.board, &config, nets);
    defer fine.deinit();
    const router: *ar.Router = try .init(gpa, temp.allocator(), &fine, 0, @min(threads, config.batch));
    defer router.deinit();
    router.stop = stop;
    const result = try router.run();
    std.debug.print("{d} nets needed a {d} mm grid, {d} connections still missing\n", .{ nets.len, config.grid_mm, result.missing });
    var out: Io.Writer.Allocating = .init(arena);
    try ar.output.write(&out.writer, &fine, result.links, result.wires, result.tuned);
    return out.written();
}

/// Threads that share out the attempts and keep the best result.
const Team = struct {
    space: *const ar.Space,
    io: Io,
    /// Threads per attempt.
    threads: usize,
    stop: ar.Router.Stop,
    next: std.atomic.Value(u32) = .init(0),
    mutex: Io.Mutex = .init,
    best: ?ar.Router.Result = null,
    best_seed: u32 = 0,
    err: ?anyerror = null,

    fn work(t: *Team) void {
        while (true) {
            const seed = t.next.fetchAdd(1, .monotonic);
            if (seed >= t.space.config.attempts or (seed > 0 and t.stop.negotiation())) return;
            t.attempt(seed) catch |e| {
                t.mutex.lockUncancelable(t.io);
                defer t.mutex.unlock(t.io);
                t.err = e;
            };
        }
    }
    fn attempt(t: *Team, seed: u32) !void {
        const gpa = std.heap.smp_allocator;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        var keep = false;
        defer if (!keep) arena.deinit();
        const router: *ar.Router = try .init(gpa, arena.allocator(), t.space, seed, @min(t.threads, t.space.config.batch));
        defer router.deinit();
        router.stop = t.stop;
        router.show_progress = t.space.config.progress and seed == 0;
        const result = try router.run();
        t.mutex.lockUncancelable(t.io);
        defer t.mutex.unlock(t.io);
        // On a tie the lower seed wins, so the outcome doesn't depend on thread timing.
        if (t.best) |b| if (!result.betterThan(b) and (b.betterThan(result) or seed > t.best_seed)) return;
        keep = true;
        t.best = result;
        t.best_seed = seed;
    }
};

fn readFile(io: Io, arena: std.mem.Allocator, path: []const u8) ![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 30));
}
fn fail(comptime fmt: []const u8, args: anytype) u8 {
    std.debug.print(fmt, args);
    return 1;
}
