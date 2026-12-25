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

    if (config.fine_pass) if (try fineRoutes(arena, &space)) |text| {
        // The fine routes are now part of the board, as if they had always been there.
        board = try ar.Board.load(arena, text, rules);
        space = try ar.Space.init(arena, &board, &config, null);
    };

    var team: Team = .{ .space = &space, .io = io };
    const cpus = std.Thread.getCpuCount() catch 1;
    const count = @min(config.attempts, if (config.threads == 0) cpus else config.threads);
    const threads = try arena.alloc(std.Thread, count);
    for (threads) |*t| t.* = try std.Thread.spawn(.{}, Team.work, .{&team});
    for (threads) |t| t.join();
    const best = team.best orelse return fail("routing failed: {t}\n", .{team.err orelse error.Unknown});

    var out: Io.Writer.Allocating = .init(arena);
    try ar.output.write(&out.writer, &space, best.links);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[3], .data = out.written() });
    std.debug.print("{d} connections missing, {d} vias, {d:.1} mm of track, {d} rounds, {d} ms\n", .{
        best.missing, best.vias, best.length_mm, best.rounds, began.untilNow(io, .awake).toMilliseconds(),
    });
    for (best.gaps, board.nets) |gaps, net| for (gaps) |node| {
        const p = space.point(node);
        std.debug.print("  not connected: {s} at {d:.2}, {d:.2} on {s}\n", .{ net.name, p.x, p.y, board.layers[node / space.area].name });
    };
    return if (best.missing == 0) 0 else 2;
}

/// Routes the nets that need a finer grid. Returns the board with them added, or null if
/// there are none.
fn fineRoutes(arena: std.mem.Allocator, space: *const ar.Space) !?[]const u8 {
    const gpa = std.heap.smp_allocator;
    var temp: std.heap.ArenaAllocator = .init(gpa);
    defer temp.deinit();
    const nets = nets: {
        var probe: ar.Router = try .init(gpa, temp.allocator(), space, 0);
        defer probe.deinit();
        break :nets try arena.dupe(u16, try probe.unroutable());
    };
    if (nets.len == 0) return null;
    _ = temp.reset(.free_all);

    var config = space.config.*;
    config.grid_mm /= 2;
    const fine = try ar.Space.init(temp.allocator(), space.board, &config, nets);
    var router: ar.Router = try .init(gpa, temp.allocator(), &fine, 0);
    defer router.deinit();
    const result = try router.run();
    std.debug.print("{d} nets needed a {d} mm grid, {d} connections still missing\n", .{ nets.len, config.grid_mm, result.missing });
    var out: Io.Writer.Allocating = .init(arena);
    try ar.output.write(&out.writer, &fine, result.links);
    return out.written();
}

/// Threads that share out the attempts and keep the best result.
const Team = struct {
    space: *const ar.Space,
    io: Io,
    next: std.atomic.Value(u32) = .init(0),
    mutex: Io.Mutex = .init,
    best: ?ar.Router.Result = null,
    best_seed: u32 = 0,
    err: ?anyerror = null,

    fn work(t: *Team) void {
        while (true) {
            const seed = t.next.fetchAdd(1, .monotonic);
            if (seed >= t.space.config.attempts) return;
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
        var router: ar.Router = try .init(gpa, arena.allocator(), t.space, seed);
        defer router.deinit();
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
