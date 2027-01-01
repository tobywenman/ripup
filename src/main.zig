const std = @import("std");
const ar = @import("ripup");
const Io = std.Io;

const usage =
    \\usage:
    \\  ripup info  <board.kicad_pcb>
    \\  ripup strip <board.kicad_pcb> <out.kicad_pcb>
    \\  ripup route <board.kicad_pcb> <out.kicad_pcb> [settings.zon] [--resume <old_out.kicad_pcb>]
    \\  ripup explain <board.kicad_pcb> <out.kicad_pcb> [settings.zon]
    \\  ripup simulate <board.kicad_pcb> <signals.zon> [eyes.svg]
    \\
    \\strip removes tracks and vias, except locked ones.
    \\route keeps the tracks that are already there and adds the missing ones.
    \\--resume starts from the tracks of an earlier result. The board may have changed since.
    \\explain says what is in the way of the connections that an earlier result left open.
    \\simulate says how well signals arrive, with reflections and crosstalk, and draws the worst eyes.
    \\The net classes are read from the .kicad_pro file next to the board.
    \\Refill the zones afterwards: kicad-cli pcb drc --refill-zones --save-board <out>
    \\
;

fn simulate(io: Io, arena: std.mem.Allocator, board: *const ar.Board, path: []const u8, svg: ?[]const u8) !u8 {
    const text = readFile(io, arena, path) catch |e| return fail("cannot read {s}: {t}\n", .{ path, e });
    var diag: std.zon.parse.Diagnostics = undefined;
    const config = ar.Sim.Config.parse(arena, try arena.dupeSentinel(u8, text, 0), &diag) catch {
        diag.log(path);
        return 1;
    };
    if (!ar.Board.hasStackup(board.root)) std.debug.print("the board has no stackup, so impedances are only a guess\n", .{});
    const r = ar.Sim.run(arena, board, &config) catch |e| return fail("cannot simulate: {t}\n", .{e});
    std.debug.print("{d} pieces of track and via, {d} pairs of neighbouring pieces, tracks of {d:.0} to {d:.0} ohm\n", .{ r.lines, r.couplings / 2, r.ohm_low, r.ohm_high });
    if (r.without_plane > 0) std.debug.print("{d:.1} mm of track have no plane next to them\n", .{r.without_plane});
    for (r.missing) |n| std.debug.print("  not connected from driver to load: {s}\n", .{n});
    const order = try arena.alloc(usize, r.eyes.len);
    for (order, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order, r, struct {
        fn f(x: ar.Sim.Result, a: usize, b: usize) bool {
            return x.eyes[a].margin_v < x.eyes[b].margin_v;
        }
    }.f);
    var bad: usize = 0;
    var worst: std.ArrayList(ar.Sim.Eye) = .empty;
    for (config.groups, 0..) |g, gi| {
        std.debug.print("{s}, {d} Mb/s, needs {d:.0} mV each way over {d:.2} of a bit:\n", .{ g.name, g.mbps, 500 * g.mask_v, g.mask_ui });
        var n: usize = 0;
        for (order) |i| if (r.eyes[i].group == gi) {
            const e = r.eyes[i];
            const q = r.quiet[i];
            if (!e.ok) bad += 1;
            if (n < 6) try worst.append(arena, e);
            n += 1;
            std.debug.print("  {s} {s} at {s}: {d:.0} mV ({d:.0} without neighbours), open for {d:.2} of a bit, {d:.2} to {d:.2} V around {d:.3} V\n", .{ if (e.ok) "ok " else "BAD", board.nets[e.net].name, e.part, 1000 * e.margin_v, 1000 * q.margin_v, e.width_ui, e.low, e.high, e.vref });
        };
    }
    std.debug.print("{d} of {d} eyes are too small\n", .{ bad, r.eyes.len });
    if (svg) |p| {
        var out: Io.Writer.Allocating = .init(arena);
        try ar.Sim.draw(&out.writer, board, &config, worst.items);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = out.written() });
    }
    return if (bad == 0 and r.missing.len == 0) 0 else 2;
}

/// Set by Ctrl-C or a request to end the program. A second one ends it at once.
var asked: std.atomic.Value(bool) = .init(false);
fn onSignal(_: std.posix.SIG) callconv(.c) void {
    asked.store(true, .monotonic);
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    var list: std.ArrayList([]const u8) = .empty;
    for (try init.minimal.args.toSlice(arena)) |a| try list.append(arena, a);
    const resume_path: ?[]const u8 = for (list.items, 0..) |a, i| {
        if (!std.mem.eql(u8, a, "--resume")) continue;
        if (i + 1 == list.items.len) return fail(usage, .{});
        _ = list.orderedRemove(i);
        break list.orderedRemove(i);
    } else null;
    const args = list.items;
    if (args.len < 3) return fail(usage, .{});
    const command = std.meta.stringToEnum(enum { info, strip, route, explain, simulate }, args[1]) orelse return fail(usage, .{});
    if (args.len > 5 or (resume_path != null and command != .route)) return fail(usage, .{});
    if (command != .info and args.len < 4) return fail(usage, .{});
    const path = args[2];
    var source: []const u8 = readFile(io, arena, path) catch |e| return fail("cannot read {s}: {t}\n", .{ path, e });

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

    if (command == .simulate) return simulate(io, arena, &board, args[3], if (args.len > 4) args[4] else null);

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

    var old: ?ar.Board = null;
    if (resume_path) |p| {
        const text = readFile(io, arena, p) catch |e| return fail("cannot read {s}: {t}\n", .{ p, e });
        old = ar.Board.load(arena, text, rules) catch |e| return fail("cannot use {s}: {t}\n", .{ p, e });
    }

    if (command == .explain) {
        const text = readFile(io, arena, args[3]) catch |e| return fail("cannot read {s}: {t}\n", .{ args[3], e });
        const shift = try ar.Space.bestShift(arena, &board, &config, null);
        const opens = explain(arena, source, text, rules, &config, shift) catch |e| return if (e == error.OtherBoard) 1 else fail("cannot explain {s}: {t}\n", .{ args[3], e });
        std.debug.print("{d} connections missing\n", .{opens});
        return if (opens == 0) 0 else 2;
    }

    ar.Space.checkNames(&board, &config) catch |e| return fail("cannot use the settings: {t}\n", .{e});
    if (config.match.len > 0 and command == .route and !ar.Board.hasStackup(board.root))
        std.debug.print("the board has no stackup, so vias are measured as if all layers were evenly spaced\n", .{});
    const began = Io.Clock.awake.now(io);
    if (command == .route and config.stitch.len > 0) {
        const x = ar.Stitch.run(arena, source, rules, &config, .before) catch |e| return fail("cannot stitch: {t}\n", .{e});
        std.debug.print("{d} vias placed at pads before routing\n", .{x.at_pads});
        source = x.source;
        board = ar.Board.load(arena, source, rules) catch |e| return fail("cannot use {s}: {t}\n", .{ path, e });
    }
    var space = ar.Space.init(arena, &board, &config, null) catch |e| return fail("cannot set up the grid: {t}\n", .{e});
    var connections: usize = 0;
    for (space.terminals, space.skip) |t, skip| if (!skip) {
        connections += t.len -| 1;
    };
    std.debug.print("{d} nets, {d} pads and tracks, {d} connections to make, {d} x {d} grid on {d} layers\n", .{
        board.nets.len - 1, board.items.len, connections, space.w, space.h, board.layers.len,
    });
    const in_pads = try ar.Space.viasInPads(arena, &board, &config);
    if (in_pads.len > 0) std.debug.print("{d} vias of the board itself are in or too near surface-mount pads, and stay there\n", .{in_pads.len});
    if (command == .info) {
        for (in_pads) |v| std.debug.print("  via at {d:.2}, {d:.2}: {s}\n", .{ v.shapes[0].pts[0].x, v.shapes[0].pts[0].y, board.nets[v.net].name });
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

    const movable = config.movable.len > 0;
    // Lengths come last, as everything else has to be in place for that.
    const fit = config.match.len > 0 and config.fit_share > 0;
    var run: Run = .{ .io = io, .arena = arena, .rules = rules, .config = &config, .threads = all_threads, .began = began, .path = args[3], .total = config.time_limit_s * (1 - if (fit) config.fit_share else 0) };
    // The rest goes to making room for what is missing and to moving parts, and a twentieth to
    // routing the result.
    var best = run.route(&board, &space, if (old) |*o| o else null, run.total * @as(f64, if (!movable and config.repair_passes == 0) 1 else if (old != null) 0.2 else 0.6)) catch |e| return fail("routing failed: {t}\n", .{e});
    run.say("routing", best.missing);
    var moves: []const ar.Placer.Moved = &.{};
    var final_source: []const u8 = source;
    if ((best.missing > 0 and movable) or config.repair_passes > 0) {
        if (try run.moveParts(source, &board, &space, best)) |after| {
            best = after.best;
            moves = after.moves;
            final_source = after.source;
        }
    }
    run.say("making room", best.missing);
    if (fit and best.lengths.misses.len > 0) {
        run.total = config.time_limit_s;
        run.fit = true;
        var routed: Io.Writer.Allocating = .init(arena);
        try ar.output.write(&routed.writer, &space, best.links, best.wires, best.tuned);
        if (try run.again(final_source, routed.written(), &board, &space, best.missing)) |x| best = x;
    }

    var out: Io.Writer.Allocating = .init(arena);
    try ar.output.write(&out.writer, &space, best.links, best.wires, best.tuned);
    var written: []const u8 = out.written();
    if (config.stitch.len > 0) {
        const x = try ar.Stitch.run(arena, written, rules, &config, .after);
        written = x.source;
        std.debug.print("{d} more vias placed at pads and {d} beside other nets' vias, {d} of which still have none\n", .{ x.at_pads, x.at_vias, x.alone });
        for (x.left) |p| std.debug.print("  no room for a via: {s}.{s}\n", .{ p.part, p.pin });
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = args[3], .data = written });
    std.debug.print("{d} connections missing, {d} vias, {d:.1} mm of track, {d} rounds, {d} ms\n", .{
        best.missing, best.vias, best.length_mm, best.rounds, began.untilNow(io, .awake).toMilliseconds(),
    });
    if (old != null) std.debug.print("{d} of the kept nets had to move\n", .{best.moved});
    for (moves) |m| std.debug.print("  moved {s} from {d}, {d} to {d}, {d}, rotation still {d}\n", .{ m.ref, round(m.from.x), round(m.from.y), round(m.to.x), round(m.to.y), m.angle });
    if (best.pairs > 0) std.debug.print("{d} of {d} differential pairs run side by side, for {d:.0}% of the length of all pairs\n", .{ best.coupled, best.pairs, best.coupled_share * 100 });
    for (best.apart) |x| std.debug.print("  pair too far apart: {s} and {s} differ by {d:.1} mm of track\n", .{ board.nets[x.net].name, board.nets[x.mate].name, x.by });
    for (try ar.Router.longWays(arena, &space, best, 3)) |x|
        std.debug.print("  long way round: {s} has {d:.0} mm of track, straight lines would take {d:.0}\n", .{ board.nets[x.net].name, x.length, x.straight });
    if (best.lengths.compared > 0) std.debug.print("{d} of {d} nets and pairs to match have the right length\n", .{ best.lengths.matched, best.lengths.compared });
    for (best.lengths.unmeasured) |net| std.debug.print("  length not compared: {s}\n", .{board.nets[net].name});
    const by_time = best.lengths.ps_per_mm > 0;
    const scale = if (by_time) best.lengths.ps_per_mm else 1;
    const unit = if (by_time) "ps" else "mm";
    for (best.lengths.misses) |m| if (m.short_by > 0) std.debug.print("  no room to lengthen: {s} is {d:.2} {s} short\n", .{ board.nets[m.net].name, m.short_by * scale, unit }) else std.debug.print("  too long: {s} by {d:.2} {s}\n", .{ board.nets[m.net].name, -m.short_by * scale, unit });
    for (best.gaps, board.nets, 0..) |gaps, net, i| for (gaps) |node| {
        // The others are explained below.
        for (space.pours) |x| {
            if (x.net == i) break;
        } else continue;
        const p = space.point(node);
        std.debug.print("  not connected: {s} at {d:.2}, {d:.2} on {s}\n", .{ net.name, p.x, p.y, board.layers[node / space.area].name });
    };
    if (best.missing > 0) _ = try explain(arena, final_source, written, rules, &config, space.shift);
    return if (best.missing == 0) 0 else 2;
}

/// Prints what is in the way of each open connection, and returns how many there are.
fn explain(arena: std.mem.Allocator, source: []const u8, routed: []const u8, rules: ar.Rules, config: *const ar.Config, shift: ar.geom.Point) !usize {
    const board = try ar.Board.load(arena, source, rules);
    const after = try ar.Board.load(arena, routed, rules);
    if (after.items.len < board.items.len or after.nets.len != board.nets.len) {
        std.debug.print("the two files are not the same board\n", .{});
        return error.OtherBoard;
    }
    const opens = try ar.Explain.find(std.heap.smp_allocator, arena, &board, after.items, config, shift);
    ar.Explain.print(&board, config, opens);
    return opens.len;
}

fn round(v: f64) f64 {
    return @round(v * 1e6) / 1e6;
}

/// What stays the same from one run to the next.
const Run = struct {
    io: Io,
    arena: std.mem.Allocator,
    rules: ar.Rules,
    config: *const ar.Config,
    threads: usize,
    began: Io.Timestamp,
    /// The result goes here.
    path: []const u8,
    /// Seconds for all steps but the last, or all of them. 0 is no limit.
    total: f64,
    /// Is this the last step?
    fit: bool = false,

    fn say(r: Run, step: []const u8, missing: usize) void {
        if (r.config.progress) std.debug.print("after {s}: {d:.0} s, {d} connections missing\n", .{ step, @as(f64, @floatFromInt(r.began.untilNow(r.io, .awake).toMilliseconds())) / 1000, missing });
    }

    /// Routes a board. `board` and `space` change if some nets need a finer grid.
    fn route(r: Run, board: *ar.Board, space: *ar.Space, old: ?*const ar.Board, seconds: f64) !ar.Router.Result {
        const io = r.io;
        const arena = r.arena;
        const rules = r.rules;
        const config = r.config;
        const began = r.began;
        var resumed: ?ar.Resume = null;
        if (old) |o| {
            resumed = try .find(arena, space, o);
            const x = resumed.?;
            std.debug.print("earlier result: {d} nets kept, {d} no longer fit, {d} don't reach all their pads, {d} without tracks\n", .{ x.count(.kept), x.count(.dropped), x.count(.unfinished), x.count(.new) });
            if (config.progress) for (x.routes, board.nets) |x_net, net| switch (x_net.state) {
                .dropped => std.debug.print("  no longer fits: {s}\n", .{net.name}),
                .unfinished => std.debug.print("  doesn't reach all its pads: {s}\n", .{net.name}),
                else => {},
            };
        }
        if (config.fine_pass) if (try fineRoutes(arena, space, if (resumed) |*x| x else null, r.threads, stopAt(io, began, seconds / 4))) |text| {
            // The fine routes are now part of the board, as if they had always been there.
            space.deinit();
            board.* = try ar.Board.load(arena, text, rules);
            space.* = try ar.Space.init(arena, board, config, null);
            if (old) |o| resumed = try .find(arena, space, o);
        };

        const count = @min(config.attempts, r.threads);
        var team: Team = .{ .space = space, .resumed = if (resumed) |*x| x else null, .io = io, .threads = r.threads / count, .stop = stopAt(io, began, seconds) };
        if (r.fit) {
            team.stop.fit = true;
            team.stop.fit_until = team.stop.until;
            // What is still missing was tried before, so most of this is for the lengths.
            if (team.stop.until) |*until| until.* = Io.Clock.awake.now(io).addDuration(.{ .nanoseconds = @intFromFloat(0.1 * config.fit_share * config.time_limit_s * std.time.ns_per_s) });
        }
        const threads = try arena.alloc(std.Thread, count);
        for (threads) |*t| t.* = try std.Thread.spawn(.{}, Team.work, .{&team});
        for (threads) |t| t.join();
        return team.best orelse return team.err orelse error.Unknown;
    }

    /// Makes room and moves parts to close what is missing, and routes the result once more. Returns null,
    /// with everything as it was, if that doesn't help.
    fn moveParts(r: Run, source: []const u8, board: *ar.Board, space: *ar.Space, best: ar.Router.Result) !?struct { best: ar.Router.Result, moves: []const ar.Placer.Moved, source: []const u8 } {
        const total = r.total;
        var out: Io.Writer.Allocating = .init(r.arena);
        try ar.output.write(&out.writer, space, best.links, best.wires, best.tuned);
        // What there is so far, in case a later step runs out of memory.
        try Io.Dir.cwd().writeFile(r.io, .{ .sub_path = r.path, .data = out.written() });
        const found = try ar.Placer.run(std.heap.smp_allocator, r.arena, r.rules, r.config, space.shift, .{
            .source = source,
            .routed = out.written(),
            .missing = best.missing,
            .gaps = try ar.Placer.gapsOf(r.arena, space, best),
            .mates = space.mate,
        }, r.threads, stopAt(r.io, r.began, total * 0.85), stopAt(r.io, r.began, total * 0.95));
        if (best.missing > 0) std.debug.print("making room: {d} tries, {d} parts moved, {d} connections missing instead of {d}\n", .{ found.tries, found.moves.len, found.state.missing, best.missing });
        if (found.shortened > 0) std.debug.print("{d} times a net got rid of a long detour\n", .{found.shortened});
        if (found.state.missing > best.missing or (found.state.missing == best.missing and found.shortened == 0)) return null;
        try Io.Dir.cwd().writeFile(r.io, .{ .sub_path = r.path, .data = found.state.routed });
        const after = try r.again(found.state.source, found.state.routed, board, space, if (found.shortened > 0) best.missing else best.missing - 1) orelse return null;
        return .{ .best = after, .moves = found.moves, .source = found.state.source };
    }

    /// Routes a result once more. Returns null, with everything as it was, if more than `most`
    /// connections are missing then.
    fn again(r: Run, source: []const u8, routed: []const u8, board: *ar.Board, space: *ar.Space, most: usize) !?ar.Router.Result {
        const old = try ar.Board.load(r.arena, routed, r.rules);
        const new_space = try r.arena.create(ar.Space);
        const kept_board = try r.arena.create(ar.Board);
        kept_board.* = try ar.Board.load(r.arena, source, r.rules);
        new_space.* = try ar.Space.initShifted(r.arena, kept_board, r.config, space.shift);
        const after = try r.route(kept_board, new_space, &old, r.total);
        if (after.missing > most) {
            new_space.deinit();
            return null;
        }
        space.deinit();
        space.* = new_space.*;
        board.* = kept_board.*;
        space.board = board;
        return after;
    }
};

/// Leaves the last fifth of the time for untangling what still clashes.
fn stopAt(io: Io, began: Io.Timestamp, seconds: f64) ar.Router.Stop {
    if (seconds == 0) return .{ .io = io, .asked = &asked, .fit = false };
    return .{
        .io = io,
        .asked = &asked,
        .fit = false,
        .negotiate_until = began.addDuration(.{ .nanoseconds = @intFromFloat(seconds * 0.8 * std.time.ns_per_s) }),
        .until = began.addDuration(.{ .nanoseconds = @intFromFloat(seconds * std.time.ns_per_s) }),
    };
}

/// Routes the nets that need a finer grid. Returns the board with them added, or null if
/// there are none.
fn fineRoutes(arena: std.mem.Allocator, space: *const ar.Space, resumed: ?*const ar.Resume, threads: usize, stop: ar.Router.Stop) !?[]const u8 {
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

    // Those that an earlier result has already stay as they are.
    var board = space.board;
    var left: std.ArrayList(u16) = .empty;
    if (resumed) |r| {
        const strokes = try arena.alloc(?[]const ar.Router.Stroke, board.nets.len);
        const links = try arena.alloc([]const ar.Router.Link, board.nets.len);
        const wires = try arena.alloc([]const ar.pair.Wire, board.nets.len);
        @memset(strokes, null);
        @memset(links, &.{});
        @memset(wires, &.{});
        for (nets) |net| {
            const mate = space.mate[net];
            if (r.routes[net].state == .kept and (mate == 0 or r.routes[mate].state == .kept)) strokes[net] = r.routes[net].strokes else try left.append(arena, net);
        }
        var out: Io.Writer.Allocating = .init(arena);
        try ar.output.write(&out.writer, space, links, wires, strokes);
        if (left.items.len == 0) return out.written();
        const with = try arena.create(ar.Board);
        with.* = try ar.Board.load(arena, out.written(), board.rules);
        board = with;
    } else try left.appendSlice(arena, nets);

    var config = space.config.*;
    config.grid_mm /= 2;
    // The other nets of the groups are not there yet.
    config.match = &.{};
    var fine = try ar.Space.init(temp.allocator(), board, &config, left.items);
    defer fine.deinit();
    const router: *ar.Router = try .init(gpa, temp.allocator(), &fine, 0, @min(threads, config.batch));
    defer router.deinit();
    router.stop = stop;
    const result = try router.run();
    std.debug.print("{d} nets needed a {d} mm grid, {d} connections still missing\n", .{ left.items.len, config.grid_mm, result.missing });
    var out: Io.Writer.Allocating = .init(arena);
    try ar.output.write(&out.writer, &fine, result.links, result.wires, result.tuned);
    return out.written();
}

/// Threads that share out the attempts and keep the best result.
const Team = struct {
    space: *const ar.Space,
    resumed: ?*const ar.Resume,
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
        router.resumed = t.resumed;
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
