const std = @import("std");
const ar = @import("root.zig");
const testing = std.testing;
const board_path = "testdata/pmod_hub75/pmod_hub75.kicad_pcb";

fn read(a: std.mem.Allocator, path: []const u8) ![]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(1 << 28));
}
fn loadBoard(a: std.mem.Allocator, source: []const u8) !ar.Board {
    const rules = try ar.Rules.parse(a, try read(a, "testdata/pmod_hub75/pmod_hub75.kicad_pro"));
    return ar.Board.load(a, source, rules);
}
fn stripped(a: std.mem.Allocator, source: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    _ = try ar.output.strip(&out.writer, source, try ar.sexpr.parse(a, source));
    return out.written();
}

test "s-expressions" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = try ar.sexpr.parse(a, "(via (at 1.5 -2) (net \"a\\\"b (c)\"))\n");
    try testing.expectEqual(-2, try n.child("at").?.num(2));
    try testing.expectEqualStrings("a\"b (c)", n.childStr("net").?);
    try testing.expectError(error.UnexpectedEnd, ar.sexpr.parse(a, "(a (b)"));
    try testing.expectError(error.UnexpectedEnd, ar.sexpr.parse(a, "(a \"b\\"));
    try testing.expectError(error.UnexpectedText, ar.sexpr.parse(a, "(a) b"));
}

test "fuzz s-expressions" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var arena: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena.deinit();
            var buf: [256]u8 = undefined;
            const len = smith.valueRangeAtMost(u16, 0, buf.len);
            smith.bytes(buf[0..len]);
            _ = ar.sexpr.parse(arena.allocator(), buf[0..len]) catch return;
        }
    }.one, .{});
}

test "net class patterns" {
    const m = ar.Rules.globMatch;
    try testing.expect(m("*DDR4_DQ?", "/DDR4/DDR4_DQ7"));
    try testing.expect(!m("*DDR4_DQ?", "/DDR4/DDR4_DQ17"));
    try testing.expect(m("*_SW", "/A_SW_SW"));
    try testing.expect(!m("GND", "AGND"));
}

test "rotation is counter-clockwise on screen" {
    const p = (ar.geom.Point{ .x = 1, .y = 0 }).rotate(90);
    try testing.expectApproxEqAbs(0, p.x, 1e-9);
    try testing.expectApproxEqAbs(-1, p.y, 1e-9);
}

test "settings" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: std.zon.parse.Diagnostics = undefined;
    const c = try ar.Config.parse(arena.allocator(), ".{ .via_cost = 3, .layers = .{.{ .name = \"B.Cu\", .cost = 2 }} }", &diag);
    try testing.expectEqual(3, c.via_cost);
    try testing.expectEqual(0.1, c.grid_mm);
    try c.check();
    try testing.expectError(error.ParseZon, ar.Config.parse(arena.allocator(), ".{ .via_cots = 3 }", &diag));
    try testing.expectError(error.BadConfig, (ar.Config{ .grid_mm = 0 }).check());
}

test "strip removes tracks and nothing else" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try read(a, board_path);
    const once = try stripped(a, source);
    try testing.expect(std.mem.indexOf(u8, once, "\n\t(segment") == null);
    try testing.expect(std.mem.indexOf(u8, once, "\n\t(via") == null);
    try testing.expectEqualStrings(once, try stripped(a, once));
    const b = try loadBoard(a, once);
    try testing.expectEqual(139, b.items.len);
    try testing.expectEqual(2, b.layers.len);
}

test "route the whole board, twice the same" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = try stripped(a, try read(a, board_path));
    const b = try loadBoard(a, source);
    const config: ar.Config = .{ .cleanup_passes = 1 };
    var s = try ar.Space.init(a, &b, &config, null);
    defer s.deinit();
    var text: [2][]u8 = undefined;
    for (&text) |*t| {
        const r: *ar.Router = try .init(testing.allocator, a, &s, 1, 1);
        defer r.deinit();
        const result = try r.run();
        try testing.expectEqual(0, result.missing);
        var out: std.Io.Writer.Allocating = .init(a);
        try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
        t.* = out.written();
    }
    try testing.expectEqualStrings(text[0], text[1]);
    // Stripping the result must give the input back: nothing else was touched.
    try testing.expectEqualStrings(source, try stripped(a, text[0]));
    // Loading the result must show one piece of copper per net, apart from the pour's.
    const done = try loadBoard(a, text[0]);
    var after = try ar.Space.init(a, &done, &config, null);
    defer after.deinit();
    for (done.nets, after.terminals) |n, terms| {
        if (!std.mem.eql(u8, n.name, "GND")) try testing.expect(terms.len <= 1);
    }
}

/// A 10 x 10 ball grid at 0.8 mm pitch, too tight for tracks between the balls, with a row of test pads
/// beside it. A chip with 0.2 mm pads pulls the grid 0.05 mm off the balls.
fn ballBoard(a: std.mem.Allocator) !ar.Board {
    var layers: [2]ar.Board.LayerSet = @splat(.empty);
    layers[0].set(0);
    var nets: std.ArrayList(ar.Board.Net) = .empty;
    try nets.append(a, .{ .name = "", .class = 0 });
    var items: std.ArrayList(ar.Board.Item) = .empty;
    const add = struct {
        fn pad(al: std.mem.Allocator, list: *std.ArrayList(ar.Board.Item), top: ar.Board.LayerSet, net: u16, x: f64, y: f64, w: f64, h: f64) !void {
            // A pad's shape is a line with a width: round for balls, long for the chip.
            const r = @min(w, h) / 2;
            const pts = try al.dupe(ar.geom.Point, &.{ .{ .x = x, .y = y - (h / 2 - r) }, .{ .x = x, .y = y + (h / 2 - r) } });
            try list.append(al, .{ .kind = .pad, .net = net, .layers = top, .shapes = try al.dupe(ar.geom.Shape, &.{.{ .pts = if (w == h) pts[0..1] else pts, .r = r }}), .pos = .{ .x = x, .y = y }, .size = .{ .x = w, .y = h } });
        }
    }.pad;
    for (0..100) |i| {
        const net: u16 = @intCast(i + 1);
        try nets.append(a, .{ .name = try std.fmt.allocPrint(a, "N{d}", .{i}), .class = 0 });
        const x: f64 = @floatFromInt(i % 10);
        const y: f64 = @floatFromInt(i / 10);
        try add(a, &items, layers[0], net, 5 + 0.8 * x, 5 + 0.8 * y, 0.51, 0.51);
        try add(a, &items, layers[0], net, 20 + 2 * x, 5 + 2 * y, 0.6, 0.6);
    }
    for (0..150) |i| try add(a, &items, layers[0], 0, 5.05 + 0.5 * @as(f64, @floatFromInt(i % 60)), 30.05 + 2 * @as(f64, @floatFromInt(i / 60)), 0.2, 1);
    const corners = [_]ar.geom.Point{ .{ .x = 0, .y = 0 }, .{ .x = 45, .y = 0 }, .{ .x = 45, .y = 40 }, .{ .x = 0, .y = 40 } };
    var edges: std.ArrayList(ar.geom.Shape) = .empty;
    for (corners, 0..) |c, i| try edges.append(a, .{ .pts = try a.dupe(ar.geom.Point, &.{ c, corners[(i + 1) % 4] }) });
    var rules = try ar.Rules.parse(a, try read(a, "testdata/pmod_hub75/pmod_hub75.kicad_pro"));
    rules.classes = try a.dupe(ar.Rules.Class, &.{.{ .name = "Default", .track = 0.1, .clearance = 0.1, .via = 0.4, .drill = 0.2 }});
    rules.min_track = 0.1;
    rules.min_via = 0.4;
    rules.min_drill = 0.2;
    rules.hole_clearance = 0.2;
    return .{
        .source = "",
        .root = undefined,
        .rules = rules,
        .layers = &.{ .{ .name = "F.Cu", .signal = true }, .{ .name = "B.Cu", .signal = true } },
        .nets = nets.items,
        .items = items.items,
        .zones = &.{},
        .keepouts = &.{},
        .edges = edges.items,
    };
}

test "the grid leaves room for vias between the balls of a chip" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try ballBoard(a);
    const config: ar.Config = .{};
    var s = try ar.Space.init(a, &b, &config, null);
    defer s.deinit();
    const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 4);
    defer r.deinit();
    try testing.expectEqual(0, (try r.unroutable()).len);
}

test "nets routed side by side: same result on one thread or four" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try loadBoard(a, try stripped(a, try read(a, board_path)));
    const config: ar.Config = .{ .batch = 8 };
    var s = try ar.Space.init(a, &b, &config, null);
    defer s.deinit();
    var text: [2][]u8 = undefined;
    for (&text, [_]usize{ 1, 4 }) |*t, threads| {
        const r: *ar.Router = try .init(testing.allocator, a, &s, 1, threads);
        defer r.deinit();
        const result = try r.run();
        try testing.expectEqual(0, result.missing);
        var out: std.Io.Writer.Allocating = .init(a);
        try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
        t.* = out.written();
    }
    try testing.expectEqualStrings(text[0], text[1]);
}

test "stopped at once, it still gives a result without clashes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try loadBoard(a, try stripped(a, try read(a, board_path)));
    const config: ar.Config = .{ .batch = 8 };
    var s = try ar.Space.init(a, &b, &config, null);
    defer s.deinit();
    const r: *ar.Router = try .init(testing.allocator, a, &s, 1, 4);
    defer r.deinit();
    const asked: std.atomic.Value(bool) = .init(true);
    r.stop = .{ .io = testing.io, .asked = &asked };
    const result = try r.run();
    try testing.expect(result.missing < 20);
    var out: std.Io.Writer.Allocating = .init(a);
    try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
    try expectClearances(try loadBoard(a, out.written()));
}

/// Measures the gaps between the copper of different nets, a point every 0.05 mm.
fn expectClearances(b: ar.Board) !void {
    for (b.items) |x| for (b.items) |y| {
        if (x.net == y.net or x.kind == .pad or x.layers.intersectWith(y.layers).count() == 0) continue;
        const gap = @max(b.classOf(x.net).clearance, b.classOf(y.net).clearance);
        for (x.shapes) |xs| for (y.shapes) |ys| {
            const from = xs.pts[0];
            const way = xs.pts[xs.pts.len - 1].sub(from);
            const steps: usize = @intFromFloat(@ceil(way.len() / 0.05));
            for (0..steps + 1) |i| {
                const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(@max(1, steps)));
                const d = ys.distance(from.add(.{ .x = way.x * t, .y = way.y * t })).d - xs.r;
                try testing.expect(d > gap - 1e-4);
            }
        };
    };
}

test "a grid for some nets only covers the part of the board around them" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try ballBoard(a);
    const config: ar.Config = .{ .grid_mm = 0.05 };
    // Ball and test pad of net 1 are at 5, 5 and 20, 5.
    var s = try ar.Space.init(a, &b, &config, &.{1});
    defer s.deinit();
    try testing.expect(s.w < 45 * 20 and s.h < 20 * 20);
    const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
    defer r.deinit();
    try testing.expectEqual(0, (try r.run()).missing);
}

/// Two chips 40 mm apart with a pair of pads each, and a wall between them that leaves a
/// 1 mm gap. `extra` is added to the board.
fn pairBoard(a: std.mem.Allocator, names: [2][]const u8, extra: []const u8) !ar.Board {
    const source = try std.fmt.allocPrint(a,
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 60 30) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 10 10)
        \\    (pad "1" smd rect (at 0 0) (size 0.6 0.3) (layers "F.Cu") (net "{0s}"))
        \\    (pad "2" smd rect (at 0 0.8) (size 0.6 0.3) (layers "F.Cu") (net "{1s}")))
        \\  (footprint "b" (layer "F.Cu") (at 50 20)
        \\    (pad "1" smd rect (at 0 0) (size 0.6 0.3) (layers "F.Cu") (net "{0s}"))
        \\    (pad "2" smd rect (at 0 0.8) (size 0.6 0.3) (layers "F.Cu") (net "{1s}")))
        \\  {2s})
    , .{ names[0], names[1], extra });
    var rules = try ar.Rules.parse(a, try read(a, "testdata/pmod_hub75/pmod_hub75.kicad_pro"));
    rules.classes = try a.dupe(ar.Rules.Class, &.{.{ .name = "Default", .track = 0.3, .clearance = 0.1, .via = 0.6, .drill = 0.3, .pair_width = 0.13, .pair_gap = 0.17 }});
    rules.patterns = &.{};
    return ar.Board.load(a, source, rules);
}
const wall =
    \\(zone (layers "F.Cu" "B.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 29 0) (xy 31 0) (xy 31 14.5) (xy 29 14.5))))
    \\(zone (layers "F.Cu" "B.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 29 15.5) (xy 31 15.5) (xy 31 30) (xy 29 30))))
;

test "a differential pair runs side by side at its width and gap" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{ .{ "D_P", "D_N" }, .{ "X_N", "X_P" } }) |names| {
        const b = try pairBoard(a, names, wall);
        const config: ar.Config = .{};
        var s = try ar.Space.init(a, &b, &config, null);
        defer s.deinit();
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 2);
        defer r.deinit();
        const result = try r.run();
        try testing.expectEqual(0, result.missing);
        try testing.expectEqual(1, result.pairs);
        try testing.expectEqual(1, result.coupled);
        try testing.expect(result.coupled_share > 0.85);
        const one = result.wires[1][0];
        const two = result.wires[2][0];
        // Without the short pieces at the ends, which lead onto the grid.
        for (one.pts[1 .. one.pts.len - 2], one.pts[2 .. one.pts.len - 1]) |p, q| {
            var d = std.math.inf(f64);
            const mid: ar.geom.Point = .{ .x = (p.x + q.x) / 2, .y = (p.y + q.y) / 2 };
            for (two.pts[0 .. two.pts.len - 1], two.pts[1..]) |x, y| d = @min(d, (ar.geom.Shape{ .pts = &.{ x, y } }).distance(mid).d);
            if (p.sub(q).len() > 0.2) try testing.expectApproxEqAbs(0.3, d, 1e-6);
        }
        var out: std.Io.Writer.Allocating = .init(a);
        try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
        const done = try loadBoard(a, out.written());
        try expectClearances(.{ .source = done.source, .root = done.root, .rules = b.rules, .layers = done.layers, .nets = b.nets, .items = done.items, .zones = done.zones, .keepouts = done.keepouts, .edges = done.edges });
    }
}

test "neither half of a pair shuts the other in" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The two pads on the right are in a lane with room for one track. The short way for each
    // leads past the other's pad, but there is a way out at both ends.
    const source =
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 22 31) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 9.6 14)
        \\    (pad "1" smd rect (at 0 0) (size 0.3 0.3) (layers "F.Cu") (net "D_P"))
        \\    (pad "2" smd rect (at 0 3) (size 0.3 0.3) (layers "F.Cu") (net "D_N")))
        \\  (footprint "b" (layer "F.Cu") (at 6 28)
        \\    (pad "1" smd rect (at 0 0) (size 0.3 0.3) (layers "F.Cu") (net "D_P"))
        \\    (pad "2" smd rect (at 0 -25) (size 0.3 0.3) (layers "F.Cu") (net "D_N")))
        \\  (zone (layers "F.Cu" "B.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 5 5) (xy 9.8 5)
        \\    (xy 9.8 13.7) (xy 9.3 13.7) (xy 9.3 14.3) (xy 9.8 14.3) (xy 9.8 16.7) (xy 9.3 16.7) (xy 9.3 17.3) (xy 9.8 17.3) (xy 9.8 26) (xy 5 26))))
        \\  (zone (layers "F.Cu" "B.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 10.35 5) (xy 15 5) (xy 15 26) (xy 10.35 26)))))
    ;
    var rules = try ar.Rules.parse(a, try read(a, "testdata/pmod_hub75/pmod_hub75.kicad_pro"));
    rules.classes = try a.dupe(ar.Rules.Class, &.{.{ .name = "Default", .track = 0.2, .clearance = 0.1, .via = 0.6, .drill = 0.3, .pair_width = 0.13, .pair_gap = 0.17 }});
    rules.patterns = &.{};
    const b = try ar.Board.load(a, source, rules);
    const config: ar.Config = .{ .pair_skew_mm = 0, .pair_apart_mm = 100 };
    var s = try ar.Space.init(a, &b, &config, null);
    defer s.deinit();
    const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
    defer r.deinit();
    const result = try r.run();
    try testing.expectEqual(0, result.missing);
    // Both have to go round the outside.
    try testing.expectEqual(0, (try ar.Router.longWays(a, &s, result, 10)).len);
    const far = try ar.Router.longWays(a, &s, result, 1.5);
    try testing.expect(far.len > 0);
    try testing.expect(far[0].length > 1.5 * far[0].straight);
    try testing.expectApproxEqAbs(14.5, far[0].straight, 0.3);
}

/// Length of a net that has a pad at each end and no branches, vias included.
fn lengthOf(b: ar.Board, net: []const u8) f64 {
    var sum: f64 = 0;
    for (b.items) |x| if (std.mem.eql(u8, b.nets[x.net].name, net)) {
        if (x.kind == .via) sum += 1.6;
        if (x.kind == .track) sum += x.shapes[0].pts[0].sub(x.shapes[0].pts[x.shapes[0].pts.len - 1]).len();
    };
    // From the ends of the tracks to the middle of the pads.
    for (b.items) |pad| if (pad.kind == .pad and std.mem.eql(u8, b.nets[pad.net].name, net)) {
        var d = std.math.inf(f64);
        for (b.items) |x| if (x.kind == .track and x.net == pad.net) for (x.shapes[0].pts) |p| {
            d = @min(d, p.sub(pad.pos).len());
        };
        sum += d;
    };
    return sum;
}

test "the two tracks of a pair get the same length" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try pairBoard(a, .{ "D_P", "D_N" }, wall);
    for ([_]f64{ 0, 0.02 }) |skew| {
        const config: ar.Config = .{ .pair_skew_mm = skew };
        var s = try ar.Space.init(a, &b, &config, null);
        defer s.deinit();
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 2);
        defer r.deinit();
        const result = try r.run();
        try testing.expectEqual(0, result.missing);
        try testing.expectEqual(1, result.coupled);
        var out: std.Io.Writer.Allocating = .init(a);
        try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
        const done = try loadBoard(a, out.written());
        const apart = @abs(lengthOf(done, "D_P") - lengthOf(done, "D_N"));
        if (skew == 0) {
            try testing.expect(apart > 0.1);
            continue;
        }
        try testing.expectEqual(1, result.lengths.matched);
        try testing.expect(apart <= skew + 1e-3);
        try expectClearances(.{ .source = done.source, .root = done.root, .rules = b.rules, .layers = done.layers, .nets = b.nets, .items = done.items, .zones = done.zones, .keepouts = done.keepouts, .edges = done.edges });
    }
}

test "nets of a group get the same length where there is room" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 60 30) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 10 10) (property "Reference" "U1")
        \\    (pad "1" smd rect (at 0 0) (size 0.6 0.3) (layers "F.Cu") (net "DQ0"))
        \\    (pad "2" smd rect (at 0 6) (size 0.6 0.3) (layers "F.Cu") (net "DQ1"))
        \\    (pad "3" smd rect (at 0 12) (size 0.6 0.3) (layers "F.Cu") (net "DQ2")))
        \\  (footprint "b" (layer "F.Cu") (at 30 10) (property "Reference" "U2")
        \\    (pad "1" smd rect (at 0 0) (size 0.6 0.3) (layers "F.Cu") (net "DQ0"))
        \\    (pad "2" smd rect (at 10 6) (size 0.6 0.3) (layers "F.Cu") (net "DQ1"))
        \\    (pad "3" smd rect (at 15 12) (size 0.6 0.3) (layers "F.Cu") (net "DQ2"))))
    ;
    const b = try loadBoard(a, source);
    for ([_]?f64{ null, 4 }) |longer| {
        const config: ar.Config = .{ .match = &.{.{ .nets = &.{"DQ*"}, .from = "U1", .to = "U2", .within_mm = 0.05, .longer_mm = longer }} };
        var s = try ar.Space.init(a, &b, &config, null);
        defer s.deinit();
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 2);
        defer r.deinit();
        const result = try r.run();
        try testing.expectEqual(0, result.missing);
        try testing.expectEqual(3, result.lengths.compared);
        try testing.expectEqual(3, result.lengths.matched);
        var out: std.Io.Writer.Allocating = .init(a);
        try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
        const done = try loadBoard(a, out.written());
        for ([_][]const u8{ "DQ0", "DQ1", "DQ2" }) |net|
            try testing.expectApproxEqAbs(35 + (longer orelse 0), lengthOf(done, net), 0.06);
        try expectClearances(done);
    }
}

test "nets are only pairs if their names say so" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try pairBoard(a, .{ "CK_T0", "CK_C0" }, "");
    for ([_][]const ar.Config.Pair{ &.{.{ .p = "_P", .n = "_N" }}, &.{.{ .p = "CK_T", .n = "CK_C" }} }, 0..) |pairs, expected| {
        const config: ar.Config = .{ .pairs = pairs };
        var s = try ar.Space.init(a, &b, &config, null);
        defer s.deinit();
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
        defer r.deinit();
        try testing.expectEqual(expected, (try r.run()).pairs);
    }
}

test "a class that may not be narrowed keeps its width away from its pads" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Pads of another net on both sides leave only 0.4 mm around each pad.
    const b = try pairBoard(a, .{ "A", "B" },
        \\(footprint "c" (layer "F.Cu") (at 0 0)
        \\ (pad "1" smd rect (at 12.45 9.75) (size 6.1 0.1) (layers "F.Cu") (net "Z")) (pad "2" smd rect (at 12.45 10.25) (size 6.1 0.1) (layers "F.Cu") (net "Z"))
        \\ (pad "3" smd rect (at 9.55 10) (size 0.1 0.6) (layers "F.Cu") (net "Z")))
        \\(zone (layers "F.Cu" "B.Cu") (keepout (tracks allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 0 0) (xy 60 0) (xy 60 30) (xy 0 30))))
    );
    for ([_]f64{ std.math.inf(f64), 6, 2 }) |limit| {
        const config: ar.Config = .{ .neck_mm = 0.1, .classes = &.{.{ .name = "Wide", .narrow_within_mm = limit }}, .skip_nets = &.{"Z"} };
        var rules = b;
        rules.rules.min_track = 0.1;
        rules.rules.classes = &.{ b.rules.classes[0], wide: {
            var c = b.rules.classes[0];
            c.name = "Wide";
            break :wide c;
        } };
        const nets = try a.dupe(ar.Board.Net, b.nets);
        for (nets) |*n| n.class = 1;
        rules.nets = nets;
        var s = try ar.Space.init(a, &rules, &config, null);
        defer s.deinit();
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
        defer r.deinit();
        const result = try r.run();
        // The way out between the other net's pads is 5 mm long and too narrow for full width.
        try testing.expectEqual(@as(usize, if (limit == 2) 1 else 0), result.missing);
        for (result.links[1]) |link| for (link.nodes, link.size) |node, size| {
            if (size != .full) try testing.expect(s.point(node).sub(.{ .x = 10, .y = 10 }).len() < limit + 0.5);
        };
    }
}

/// Three nets from one part to another, with the second part's pads and nets as given.
fn threeNets(a: std.mem.Allocator, pads: [3][]const u8, nets: [3][]const u8, extra: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 60 30) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 10 10) (property "Reference" "U1")
        \\    (pad "1" smd rect (at 0 0) (size 0.6 0.3) (layers "F.Cu") (net "A"))
        \\    (pad "2" smd rect (at 0 3) (size 0.6 0.3) (layers "F.Cu") (net "B"))
        \\    (pad "3" smd rect (at 0 6) (size 0.6 0.3) (layers "F.Cu") (net "C")))
        \\  (footprint "b" (layer "F.Cu") (at 40 10) (property "Reference" "U2")
        \\    (pad "1" smd rect (at {s}) (size 0.6 0.3) (layers "F.Cu") (net "{s}"))
        \\    (pad "2" smd rect (at {s}) (size 0.6 0.3) (layers "F.Cu") (net "{s}"))
        \\    (pad "3" smd rect (at {s}) (size 0.6 0.3) (layers "F.Cu") (net "{s}")))
        \\  {s})
    , .{ pads[0], nets[0], pads[1], nets[1], pads[2], nets[2], extra });
}
fn resumeFrom(a: std.mem.Allocator, b: *const ar.Board, before: ?*const ar.Board, config: *const ar.Config) !struct { done: ar.Board, result: ar.Router.Result, from: ?ar.Resume } {
    var s = try ar.Space.init(a, b, config, null);
    defer s.deinit();
    const from: ?ar.Resume = if (before) |x| try .find(a, &s, x) else null;
    const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 2);
    defer r.deinit();
    if (from) |*x| r.resumed = x;
    const result = try r.run();
    var out: std.Io.Writer.Allocating = .init(a);
    try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
    return .{ .done = try loadBoard(a, out.written()), .result = result, .from = from };
}
/// Does the net have the same tracks and vias on both boards?
fn sameTracks(x: ar.Board, y: ar.Board, net: []const u8) bool {
    var counts: [2]usize = .{ 0, 0 };
    for ([_]ar.Board{ x, y }, &counts) |b, *n| for (b.items) |i| {
        n.* += @intFromBool(i.kind != .pad and std.mem.eql(u8, b.nets[i.net].name, net));
    };
    if (counts[0] != counts[1]) return false;
    for (x.items) |i| if (i.kind != .pad and std.mem.eql(u8, x.nets[i.net].name, net)) {
        for (y.items) |j| {
            if (j.kind == i.kind and j.layers.eql(i.layers) and std.mem.eql(u8, y.nets[j.net].name, net) and
                std.meta.eql(j.shapes[0].pts[0], i.shapes[0].pts[0]) and
                std.meta.eql(j.shapes[0].pts[j.shapes[0].pts.len - 1], i.shapes[0].pts[i.shapes[0].pts.len - 1])) break;
        } else return false;
    };
    return true;
}

test "resuming only changes what the board's changes ask for" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const places: [3][]const u8 = .{ "0 0", "0 3", "0 6" };
    const names: [3][]const u8 = .{ "A", "B", "C" };
    const config: ar.Config = .{};
    const b = try loadBoard(a, try threeNets(a, places, names, ""));
    const first = (try resumeFrom(a, &b, null, &config)).done;

    // Nothing changed, but the grid is another. Old tracks need not be on it.
    for ([_]f64{ 0.1, 0.13 }) |grid| {
        const other: ar.Config = .{ .grid_mm = grid };
        const again = try resumeFrom(a, &b, &first, &other);
        try testing.expectEqual(3, again.from.?.count(.kept));
        try testing.expectEqual(0, again.result.moved);
        for (names) |n| try testing.expect(sameTracks(first, again.done, n));
    }
    // A pad moved, two pads swapped their nets, and something in the way of a track.
    const Case = struct { places: [3][]const u8, names: [3][]const u8, extra: []const u8, same: [3]bool };
    for ([_]Case{
        .{ .places = .{ "4 -3", "0 3", "0 6" }, .names = names, .extra = "", .same = .{ false, true, true } },
        .{ .places = places, .names = .{ "B", "A", "C" }, .extra = "", .same = .{ false, false, true } },
        .{
            .places = places,
            .names = names,
            .extra = "(zone (layers \"F.Cu\") (keepout (tracks not_allowed) (vias allowed) (copperpour allowed)) (polygon (pts (xy 20 12) (xy 22 12) (xy 22 14) (xy 20 14))))",
            .same = .{ true, false, true },
        },
    }) |c| {
        const changed = try loadBoard(a, try threeNets(a, c.places, c.names, c.extra));
        const next = try resumeFrom(a, &changed, &first, &config);
        try testing.expectEqual(0, next.result.missing);
        try testing.expect(next.from.?.count(.kept) < 3);
        for (names, c.same) |n, same| try testing.expectEqual(same, sameTracks(first, next.done, n));
        try expectClearances(next.done);
    }
}

/// The smallest gap between a via and a surface pad, or 0 if they touch.
fn viaPadGap(b: ar.Board) f64 {
    var best = std.math.inf(f64);
    for (b.items) |v| if (v.kind == .via) for (b.items) |pad| if (pad.isSurfacePad()) for (pad.shapes) |shape| {
        best = @min(best, @max(0, shape.distance(v.shapes[0].pts[0]).d - v.shapes[0].r));
    };
    return best;
}

test "vias keep away from surface pads, also in an earlier result" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // All have to go to the back to get past a wall on the front.
    const front = "(zone (layers \"F.Cu\") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 20 0) (xy 22 0) (xy 22 30) (xy 20 30))))";
    const places: [3][]const u8 = .{ "0 0", "0 3", "0 6" };
    const names: [3][]const u8 = .{ "A", "B", "C" };
    const b = try loadBoard(a, try threeNets(a, places, names, front));
    for ([_]f64{ 0, 0.1, 0.35 }) |gap| {
        const config: ar.Config = .{ .via_pad_gap_mm = gap };
        const x = try resumeFrom(a, &b, null, &config);
        try testing.expectEqual(0, x.result.missing);
        try testing.expect(x.result.vias >= 6);
        try testing.expect(viaPadGap(x.done) > gap - 1e-4);
    }
    // Net A of the earlier result has a via in its pad.
    const in_pad = "(via (at 10 10) (size 0.6) (drill 0.3) (layers \"F.Cu\" \"B.Cu\") (net \"A\")) (segment (start 10 10) (end 38 10) (width 0.25) (layer \"B.Cu\") (net \"A\"))" ++
        "(via (at 38 10) (size 0.6) (drill 0.3) (layers \"F.Cu\" \"B.Cu\") (net \"A\")) (segment (start 38 10) (end 40 10) (width 0.25) (layer \"F.Cu\") (net \"A\"))";
    const old = try loadBoard(a, try threeNets(a, places, names, try std.mem.concat(a, u8, &.{ front, in_pad })));
    const never: ar.Config = .{};
    const always: ar.Config = .{ .via_pad_gap_mm = null };
    try testing.expectEqual(1, (try ar.Space.viasInPads(a, &old, &never)).len);
    try testing.expectEqual(0, (try ar.Space.viasInPads(a, &old, &always)).len);
    const cleared = try resumeFrom(a, &b, &old, &never);
    try testing.expectEqual(1, cleared.from.?.count(.dropped));
    try testing.expectEqual(0, cleared.result.missing);
    try testing.expect(viaPadGap(cleared.done) > 0);
    const kept = try resumeFrom(a, &b, &old, &always);
    try testing.expectEqual(1, kept.from.?.count(.kept));
    try testing.expectEqual(0, viaPadGap(kept.done));
}

test "pads and other nets' vias get ground vias close by" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Net C is the ground. The wall sends A and B to the back.
    const extra = "(zone (layers \"F.Cu\") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 20 0) (xy 22 0) (xy 22 30) (xy 20 30))))" ++
        "(zone (net \"C\") (layers \"F.Cu\" \"B.Cu\") (connect_pads (clearance 0.2)) (min_thickness 0.2) (fill yes (thermal_gap 0.25) (thermal_bridge_width 0.3)) (polygon (pts (xy 1 1) (xy 59 1) (xy 59 29) (xy 1 29))))";
    const source = try threeNets(a, .{ "0 0", "0 3", "0 6" }, .{ "A", "B", "C" }, extra);
    const rules = (try loadBoard(a, source)).rules;
    for ([_]bool{ true, false }) |before| {
        const config: ar.Config = .{ .via_pad_gap_mm = 0.1, .stitch = &.{.{ .net = "C", .before = before }} };
        const first = try ar.Stitch.run(a, source, rules, &config, .before);
        try testing.expectEqual(@as(usize, if (before) 2 else 0), first.at_pads);
        const b = try loadBoard(a, first.source);
        var s = try ar.Space.init(a, &b, &config, null);
        defer s.deinit();
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
        defer r.deinit();
        const result = try r.run();
        try testing.expectEqual(0, result.missing);
        var out: std.Io.Writer.Allocating = .init(a);
        try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
        const last = try ar.Stitch.run(a, out.written(), rules, &config, .after);
        try testing.expectEqual(0, last.left.len);
        try testing.expectEqual(0, last.alone);
        try testing.expect(last.at_vias > 0);
        const done = try loadBoard(a, last.source);
        try expectClearances(done);
        try testing.expect(viaPadGap(done) > 0.1 - 1e-4);
        for (done.items) |x| {
            const ground = std.mem.eql(u8, done.nets[x.net].name, "C");
            if (x.kind == .track or (x.kind == .pad) != ground) continue;
            var near = std.math.inf(f64);
            for (done.items) |v| if (v.kind == .via and v.net != x.net and !ground) {
                if (std.mem.eql(u8, done.nets[v.net].name, "C")) near = @min(near, v.shapes[0].pts[0].sub(x.shapes[0].pts[0]).len());
            } else if (v.kind == .via and v.net == x.net and ground) {
                near = @min(near, x.shapes[0].distance(v.shapes[0].pts[0]).d);
            };
            try testing.expect(near <= if (ground) @as(f64, 1) else 1.5);
        }
        // There is nothing left to do.
        const again = try ar.Stitch.run(a, last.source, rules, &config, .after);
        try testing.expectEqual(0, again.at_pads + again.at_vias);
    }
}

test "a ground via doesn't shut in the pad next to it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Pad 1 can only leave to the right, past the place where pad 2 would like its via.
    const source =
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 30 20) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 10 10) (property "Reference" "U1")
        \\    (pad "1" smd rect (at 0 0) (size 0.9 0.25) (layers "F.Cu") (net "A")) (pad "2" smd rect (at 0 0.5) (size 0.9 0.25) (layers "F.Cu") (net "GND")))
        \\  (footprint "b" (layer "F.Cu") (at 20 10) (property "Reference" "U2") (pad "1" smd rect (at 0 0) (size 0.9 0.25) (layers "F.Cu") (net "A")))
        \\  (zone (layers "F.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 9 8) (xy 14 8) (xy 14 9.8) (xy 9 9.8))))
        \\  (zone (layers "F.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 8 8) (xy 9.5 8) (xy 9.5 13) (xy 8 13))))
        \\  (zone (layers "F.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 9 11.2) (xy 14 11.2) (xy 14 13) (xy 9 13))))
        \\  (zone (net "GND") (layers "B.Cu") (connect_pads (clearance 0.2)) (min_thickness 0.2) (fill yes (thermal_gap 0.25) (thermal_bridge_width 0.3)) (polygon (pts (xy 1 1) (xy 29 1) (xy 29 19) (xy 1 19)))))
    ;
    const rules = (try loadBoard(a, source)).rules;
    const config: ar.Config = .{ .stitch = &.{.{ .net = "GND", .size_mm = 0.5, .drill_mm = 0.3 }} };
    const first = try ar.Stitch.run(a, source, rules, &config, .before);
    const b = try loadBoard(a, first.source);
    var s = try ar.Space.init(a, &b, &config, null);
    defer s.deinit();
    const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
    defer r.deinit();
    try testing.expectEqual(0, (try r.run()).missing);
}

test "resuming never ends with more missing than it started with" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try loadBoard(a, try stripped(a, try read(a, board_path)));
    const quick: ar.Config = .{ .max_rounds = 1, .cleanup_passes = 0, .grid_mm = 0.2 };
    const first = try resumeFrom(a, &b, null, &quick);
    try testing.expect(first.result.missing > 0);
    const again = try resumeFrom(a, &b, &first.done, &quick);
    try testing.expect(again.result.missing <= first.result.missing);
    try expectClearances(again.done);
}

/// A wall with one gap, and a resistor in it that is in net A's way. The resistor has a short
/// track to a via of its own.
fn pluggedBoard(a: std.mem.Allocator, how: []const u8, extra: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a,
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 30 20) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 5 10) (property "Reference" "J1") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")))
        \\  (footprint "b" (layer "F.Cu") (at 25 10) (property "Reference" "J2") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")))
        \\  (footprint "r" (layer "F.Cu") {s} (at 15 10 90) (property "Reference" "R1")
        \\    (fp_rect (start -0.9 -0.5) (end 0.9 0.5) (layer "F.CrtYd"))
        \\    (pad "1" smd rect (at -0.5 0 90) (size 0.5 0.6) (layers "F.Cu") (net "X")) (pad "2" smd rect (at 0.5 0 90) (size 0.5 0.6) (layers "F.Cu") (net "Y")))
        \\  (segment (start 15 10.5) (end 15.8 10.5) (width 0.2) (layer "F.Cu") (net "X"))
        \\  (via (at 15.8 10.5) (size 0.5) (drill 0.3) (layers "F.Cu" "B.Cu") (net "X"))
        \\  (zone (layers "F.Cu" "B.Cu") (keepout (tracks not_allowed) (vias not_allowed) (pads allowed) (copperpour allowed)) (polygon (pts (xy 14 0) (xy 16 0) (xy 16 9) (xy 14 9))))
        \\  (zone (layers "F.Cu" "B.Cu") (keepout (tracks not_allowed) (vias not_allowed) (pads allowed) (copperpour allowed)) (polygon (pts (xy 14 11) (xy 16 11) (xy 16 20) (xy 14 20))))
        \\  {s})
    , .{ how, extra });
}
const one_side: []const ar.Config.Layer = &.{.{ .name = "B.Cu", .route = false }};

fn place(a: std.mem.Allocator, source: []const u8, config: *const ar.Config) !struct { start: usize, out: ar.Placer.Outcome } {
    const b = try loadBoard(a, source);
    var s = try ar.Space.init(a, &b, config, null);
    defer s.deinit();
    const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
    defer r.deinit();
    const result = try r.run();
    var out: std.Io.Writer.Allocating = .init(a);
    try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
    return .{ .start = result.missing, .out = try ar.Placer.run(testing.allocator, a, b.rules, config, s.shift, .{
        .source = source,
        .routed = out.written(),
        .missing = result.missing,
        .gaps = try ar.Placer.gapsOf(a, &s, result),
        .mates = s.mate,
    }, 4, null, null) };
}

test "a part in the way moves, with its own track and via" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config: ar.Config = .{ .layers = one_side, .movable = &.{.{ .parts = &.{"R*"}, .within_mm = 3 }} };
    const source = try pluggedBoard(a, "", "");
    const done = try place(a, source, &config);
    try testing.expectEqual(1, done.start);
    try testing.expectEqual(0, done.out.state.missing);
    try testing.expectEqual(1, done.out.moves.len);
    try testing.expectEqualStrings("R1", done.out.moves[0].ref);
    const by = done.out.moves[0].to.sub(done.out.moves[0].from);
    try testing.expect(by.len() > 0.1 and by.len() < 3.02);
    const before = try loadBoard(a, source);
    const after = try loadBoard(a, done.out.state.routed);
    try expectClearances(after);
    // Everything on the board that belongs to R1 moved by the same, and nothing else did.
    for (before.items, after.items[0..before.items.len]) |x, y| {
        const own = !std.mem.eql(u8, before.nets[x.net].name, "A");
        const p = x.shapes[0].pts[0].add(if (own) by else .{ .x = 0, .y = 0 });
        try testing.expect(p.sub(y.shapes[0].pts[0]).len() < 1e-5);
    }
}

test "parts stay put if they are locked, not listed, joined to others, or needn't move" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r: []const ar.Config.Movable = &.{.{ .parts = &.{"R*"}, .within_mm = 3 }};
    const c: []const ar.Config.Movable = &.{.{ .parts = &.{"C*"}, .within_mm = 3 }};
    const both: []const ar.Config.Layer = &.{};
    const Case = struct { how: []const u8 = "", extra: []const u8 = "", movable: []const ar.Config.Movable, layers: []const ar.Config.Layer = one_side, start: usize = 1 };
    for ([_]Case{
        .{ .movable = &.{} },
        .{ .movable = c },
        .{ .movable = r, .how = "(locked yes)" },
        // The track from its via leads to another part.
        .{ .movable = r, .extra = "(segment (start 15.8 10.5) (end 20 14) (width 0.2) (layer \"B.Cu\") (net \"X\")) (footprint \"c\" (layer \"B.Cu\") (at 20 14) (property \"Reference\" \"C1\") (pad \"1\" smd rect (at 0 0) (size 0.6 0.6) (layers \"B.Cu\") (net \"X\")))" },
        // There is a way on the other side.
        .{ .movable = r, .layers = both, .start = 0 },
    }) |case| {
        const config: ar.Config = .{ .layers = case.layers, .movable = case.movable };
        const source = try pluggedBoard(a, case.how, case.extra);
        const done = try place(a, source, &config);
        try testing.expectEqual(case.start, done.start);
        try testing.expectEqual(case.start, done.out.state.missing);
        try testing.expectEqual(0, done.out.moves.len);
        try testing.expectEqualStrings(source, done.out.state.source);
    }
}

test "places for parts keep to the rules" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config: ar.Config = .{ .layers = one_side, .movable = &.{.{ .parts = &.{"R1"}, .within_mm = 3 }} };
    const zero: ar.geom.Point = .{ .x = 0, .y = 0 };
    // Another part's space to the left, and nothing may be placed on the right.
    const extra =
        \\(footprint "u" (layer "F.Cu") (at 11.5 10) (property "Reference" "U1") (fp_rect (start -1.5 -4) (end 1.5 4) (layer "F.CrtYd")))
        \\(zone (layers "F.Cu") (keepout (tracks allowed) (vias allowed) (pads allowed) (copperpour allowed) (footprints not_allowed)) (polygon (pts (xy 17 5) (xy 20 5) (xy 20 15) (xy 17 15))))
    ;
    for ([_][]const u8{ "", extra }, [_]bool{ true, false }) |more, free| {
        const b = try loadBoard(a, try pluggedBoard(a, "", more));
        const m: ar.Mover = try .init(a, &b, &config);
        try testing.expectEqual(1, m.parts.len);
        var left = false;
        var right = false;
        for (try m.placesFor(0, zero)) |by| {
            left = left or by.x < -1.7;
            right = right or by.x > 1.7;
        }
        try testing.expectEqual(free, left);
        try testing.expectEqual(free, right);
        // Never further from the first place than allowed.
        for (try m.placesFor(0, .{ .x = 2, .y = 0 })) |by| try testing.expect(by.add(.{ .x = 2, .y = 0 }).len() < 3.02);
    }
    // Close to a pin: pad 1 starts out 10 mm from J1.
    {
        const near: ar.Config = .{ .layers = one_side, .movable = &.{.{ .parts = &.{"R1"}, .within_mm = 3, .near = "J1.1", .near_mm = 9 }} };
        const b = try loadBoard(a, try pluggedBoard(a, "", ""));
        const m: ar.Mover = try .init(a, &b, &near);
        const places = try m.placesFor(0, zero);
        try testing.expect(places.len > 0);
        for (places) |by| try testing.expect(by.x < -0.9);
        const wrong: ar.Config = .{ .movable = &.{.{ .parts = &.{"R1"}, .near = "J1.9" }} };
        try testing.expectError(error.UnknownPin, ar.Mover.init(a, &b, &wrong));
    }
    // Next to the edge of the board it can't go further out.
    const text = try std.mem.replaceOwned(u8, a, try pluggedBoard(a, "", ""), "(end 30 20)", "(end 30 11.8)");
    const b = try loadBoard(a, text);
    const m: ar.Mover = try .init(a, &b, &config);
    for (try m.placesFor(0, zero)) |by| try testing.expect(by.y < 0.9);
}

test "says what closes in an open connection" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const config: ar.Config = .{ .layers = one_side };
    // R1 plugs the only gap.
    const source = try pluggedBoard(a, "", "");
    const board = try loadBoard(a, source);
    const zero: ar.geom.Point = .{ .x = 0, .y = 0 };
    const plugged = try ar.Explain.find(testing.allocator, a, &board, board.items, &config, zero);
    try testing.expectEqual(1, plugged.len);
    try testing.expectEqual(.fixed, plugged[0].cause);
    try testing.expect(for (plugged[0].neighbours) |n| {
        if (std.mem.eql(u8, n.name, "R1")) break n.fixed;
    } else false);

    // The same place, but closed by a new track, or by nothing.
    var bare: std.ArrayList(ar.Board.Item) = .empty;
    for (board.items) |x| if (!std.mem.eql(u8, x.part, "R1") and x.kind != .via and (x.kind == .pad or x.net == ar.Board.no_net)) try bare.append(a, x);
    var b = board;
    b.items = bare.items;
    const free = try ar.Explain.find(testing.allocator, a, &b, b.items, &config, zero);
    try testing.expectEqual(1, free.len);
    try testing.expectEqual(.none, free[0].cause);
}

test "makes room for a connection by rerouting others in small boxes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 30 20) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 5 10) (property "Reference" "J1") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")))
        \\  (footprint "b" (layer "F.Cu") (at 25 10) (property "Reference" "J2") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")))
        \\  (footprint "c" (layer "F.Cu") (at 15 3) (property "Reference" "J3") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "B")))
        \\  (footprint "d" (layer "F.Cu") (at 15 17) (property "Reference" "J4") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "B")))
        \\  (segment (start 15 3) (end 15.03 10) (width 0.2) (layer "F.Cu") (net "B"))
        \\  (segment (start 15.03 10) (end 15 17) (width 0.2) (layer "F.Cu") (net "B")))
    ;
    const after = try loadBoard(a, source);
    var board = after;
    board.items = after.items[0..4];
    const tracks = after.items[4..];
    const nets = [2]u16{ board.items[0].net, board.items[2].net };
    const gpa = testing.allocator;
    try testing.expectEqual(1, try ar.Untangle.openEnds(gpa, &board, nets[0], tracks));
    const fixed = try a.alloc(bool, board.nets.len);
    @memset(fixed, false);
    // Straight through is cheaper than two vias.
    var u: ar.Untangle = .{ .gpa = gpa, .a = a, .board = &board, .config = .{}, .shift = .{ .x = 0, .y = 0 }, .fixed = fixed, .stop = null, .seed = 0 };
    const done = (try u.solve(nets[0], tracks, 1)).?;
    try testing.expect(u.boxes_done > 0);
    for (nets) |net| try testing.expectEqual(0, try ar.Untangle.openEnds(gpa, &board, net, done));
    // The ends of the old track stay.
    for (done) |x| {
        if (x.net == nets[1] and x.box().y0 < 3) break;
    } else return error.TestUnexpectedResult;
    // Nobody may move, so there is no way through.
    @memset(fixed, true);
    fixed[nets[0]] = false;
    const one: ar.Config = .{ .layers = &.{.{ .name = "B.Cu", .route = false }} };
    var v: ar.Untangle = .{ .gpa = gpa, .a = a, .board = &board, .config = one, .shift = .{ .x = 0, .y = 0 }, .fixed = fixed, .stop = null, .seed = 0 };
    const stuck = try v.solve(nets[0], tracks, 1);
    if (stuck) |x| for (nets) |net| try testing.expectEqual(0, try ar.Untangle.openEnds(gpa, &board, net, x));
}

test "tracks are joined if an end lies on the other, not if their edges touch" {
    var layers: ar.Board.LayerSet = .empty;
    layers.set(0);
    var shapes: [3][1]ar.geom.Shape = undefined;
    var items: [3]ar.Board.Item = undefined;
    const lines = [3][2]ar.geom.Point{
        .{ .{ .x = 0, .y = 0 }, .{ .x = 5, .y = 0 } },
        .{ .{ .x = 2, .y = 0.03 }, .{ .x = 2, .y = 4 } },
        .{ .{ .x = 3, .y = 0.08 }, .{ .x = 3, .y = 4 } },
    };
    for (&items, &shapes, &lines) |*item, *shape, *line| {
        shape.* = .{.{ .pts = line, .r = 0.05 }};
        item.* = .{ .net = 1, .layers = layers, .kind = .track, .shapes = shape };
    }
    try testing.expect(items[0].joins(items[1]));
    try testing.expect(items[0].touches(items[2]));
    try testing.expect(!items[0].joins(items[2]));
}

test "a pair stays open rather than ending up with very different lengths" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try loadBoard(a,
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 40 20) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 5 10) (property "Reference" "U1")
        \\    (pad "1" smd rect (at 0 0) (size 0.6 0.3) (layers "F.Cu") (net "D_P"))
        \\    (pad "2" smd rect (at 0 1) (size 0.6 0.3) (layers "F.Cu") (net "D_N")))
        \\  (footprint "b" (layer "F.Cu") (at 15 10) (property "Reference" "U2")
        \\    (pad "1" smd rect (at 0 0) (size 0.6 0.3) (layers "F.Cu") (net "D_P"))
        \\    (pad "2" smd rect (at 20 1) (size 0.6 0.3) (layers "F.Cu") (net "D_N"))))
    );
    // The way of one is 20 mm longer, whatever the router does.
    for ([_]f64{ 5, 0, 30 }) |limit| {
        const config: ar.Config = .{ .pair_apart_mm = limit, .pair_skew_mm = 0 };
        var s = try ar.Space.init(a, &b, &config, null);
        defer s.deinit();
        var none = b;
        none.items = &.{};
        const from: ar.Resume = try .find(a, &s, &none);
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
        defer r.deinit();
        r.resumed = &from;
        const result = try r.run();
        try testing.expectEqual(limit == 5, result.missing > 0);
        try testing.expectEqual(0, result.apart.len);
    }
    // A new board is routed as well as it can be, and the output says so.
    const config: ar.Config = .{ .pair_skew_mm = 0 };
    var s = try ar.Space.init(a, &b, &config, null);
    defer s.deinit();
    const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
    defer r.deinit();
    const result = try r.run();
    try testing.expectEqual(0, result.missing);
    try testing.expectEqual(1, result.apart.len);
    try testing.expect(result.apart[0].by > 15);
}

test "a pair that visits several chips runs side by side and matches on every leg" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const more =
        \\(footprint "c" (layer "F.Cu") (at 30 12)
        \\  (pad "1" smd rect (at 0 0) (size 0.6 0.3) (layers "F.Cu") (net "D_P"))
        \\  (pad "2" smd rect (at 0 0.8) (size 0.6 0.3) (layers "F.Cu") (net "D_N")))
    ;
    const b = try pairBoard(a, .{ "D_P", "D_N" }, more);
    const config: ar.Config = .{ .pair_skew_mm = 0.05 };
    var s = try ar.Space.init(a, &b, &config, null);
    defer s.deinit();
    const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 2);
    defer r.deinit();
    const result = try r.run();
    try testing.expectEqual(0, result.missing);
    try testing.expectEqual(2, result.wires[1].len);
    try testing.expectEqual(2, result.wires[2].len);
    try testing.expect(result.coupled_share > 0.75);
    // One comparison per leg.
    try testing.expectEqual(2, result.lengths.compared);
    try testing.expectEqual(2, result.lengths.matched);
    var out: std.Io.Writer.Allocating = .init(a);
    try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
    const done = try loadBoard(a, out.written());
    try expectClearances(.{ .source = done.source, .root = done.root, .rules = b.rules, .layers = done.layers, .nets = b.nets, .items = done.items, .zones = done.zones, .keepouts = done.keepouts, .edges = done.edges });
}

test "a pair in a group only gets longer as far as both of its nets can" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The third net is a lot longer. There is no room beside one track of the pair in the first
    // case, and plenty in the second. In the third, the pair may also go another way.
    for ([_]bool{ true, false, true }, [_]f64{ 0, 0, 0.25 }) |tight, share| {
        const source = try std.fmt.allocPrint(a,
            \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
            \\  (gr_rect (start 0 0) (end 60 30) (layer "Edge.Cuts"))
            \\  (footprint "a" (layer "F.Cu") (at 10 10) (property "Reference" "U1")
            \\    (pad "1" smd rect (at 0 0) (size 0.3 0.15) (layers "F.Cu") (net "D_P"))
            \\    (pad "2" smd rect (at 0 0.3) (size 0.3 0.15) (layers "F.Cu") (net "D_N"))
            \\    (pad "3" smd rect (at 0 15) (size 0.6 0.3) (layers "F.Cu") (net "D_X")))
            \\  (footprint "b" (layer "F.Cu") (at 40 10) (property "Reference" "U2")
            \\    (pad "1" smd rect (at 0 0) (size 0.3 0.15) (layers "F.Cu") (net "D_P"))
            \\    (pad "2" smd rect (at 0 0.3) (size 0.3 0.15) (layers "F.Cu") (net "D_N"))
            \\    (pad "3" smd rect (at 6 15) (size 0.6 0.3) (layers "F.Cu") (net "D_X")))
            \\  (zone (layers "B.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 0 0) (xy 60 0) (xy 60 30) (xy 0 30))))
            \\  {s})
        , .{if (tight)
            \\(zone (layers "F.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 0 5) (xy 60 5) (xy 60 9.8) (xy 0 9.8))))
        else
            ""});
        var rules = try ar.Rules.parse(a, try read(a, "testdata/pmod_hub75/pmod_hub75.kicad_pro"));
        rules.classes = try a.dupe(ar.Rules.Class, &.{.{ .name = "Default", .track = 0.13, .clearance = 0.1, .via = 0.6, .drill = 0.3, .pair_width = 0.13, .pair_gap = 0.17 }});
        rules.patterns = &.{};
        const b = try ar.Board.load(a, source, rules);
        const config: ar.Config = .{ .fit_share = share, .match = &.{.{ .nets = &.{"D_*"}, .from = "U1", .to = "U2", .within_mm = 0.5 }} };
        var s = try ar.Space.init(a, &b, &config, null);
        defer s.deinit();
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
        defer r.deinit();
        const result = try r.run();
        try testing.expectEqual(0, result.missing);
        var out: std.Io.Writer.Allocating = .init(a);
        try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
        const done = try loadBoard(a, out.written());
        const p = lengthOf(done, "D_P");
        const n = lengthOf(done, "D_N");
        try testing.expect(@abs(p - n) < 0.3);
        try testing.expectEqual(1, result.coupled);
        if (tight and share == 0) try testing.expect(n < 33) else try testing.expect(@min(p, n) > 35);
    }
}

test "a net may take another's place, which then is open instead" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One layer, and a gap in the wall that only one track fits through.
    const after = try loadBoard(a,
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 30 20) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 8 9) (property "Reference" "J1") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")))
        \\  (footprint "b" (layer "F.Cu") (at 22 9) (property "Reference" "J2") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")))
        \\  (footprint "c" (layer "F.Cu") (at 8 11) (property "Reference" "J3") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "B")))
        \\  (footprint "d" (layer "F.Cu") (at 22 11) (property "Reference" "J4") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "B")))
        \\  (zone (layers "B.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 0 0) (xy 30 0) (xy 30 20) (xy 0 20))))
        \\  (zone (layers "F.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 14 0) (xy 16 0) (xy 16 9.7) (xy 14 9.7))))
        \\  (zone (layers "F.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 14 10.3) (xy 16 10.3) (xy 16 20) (xy 14 20))))
        \\  (segment (start 8 11) (end 12 10) (width 0.2) (layer "F.Cu") (net "B"))
        \\  (segment (start 12 10) (end 18 10) (width 0.2) (layer "F.Cu") (net "B"))
        \\  (segment (start 18 10) (end 22 11) (width 0.2) (layer "F.Cu") (net "B")))
    );
    var board = after;
    board.items = after.items[0..4];
    const tracks = after.items[4..];
    const nets = [2]u16{ board.items[0].net, board.items[2].net };
    const gpa = testing.allocator;
    const fixed = try a.alloc(bool, board.nets.len);
    @memset(fixed, false);
    const yields = try a.alloc(bool, board.nets.len);
    for ([_]?bool{ null, false, true }) |may| {
        if (may) |x| @memset(yields, x);
        var u: ar.Untangle = .{ .gpa = gpa, .a = a, .board = &board, .config = .{}, .shift = .{ .x = 0, .y = 0 }, .fixed = fixed, .stop = null, .seed = 0, .yields = if (may != null) yields else null };
        const done = try u.solve(nets[0], tracks, 1);
        try testing.expectEqual(may orelse false, done != null);
        if (done) |x| {
            try testing.expectEqual(0, try ar.Untangle.openEnds(gpa, &board, nets[0], x));
            try testing.expectEqual(1, try ar.Untangle.openEnds(gpa, &board, nets[1], x));
            try testing.expectEqual(nets[1], u.opened.items[0].net);
            try testing.expectEqual(1, u.opened.items[0].more);
        }
    }
}

test "a track with a loose end still joins what meets it before that" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const before = try loadBoard(a,
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 30 20) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 5 10) (property "Reference" "J1") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")))
        \\  (footprint "b" (layer "F.Cu") (at 15 15) (property "Reference" "J2") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")))
        \\  (segment (start 5 10) (end 20 10) (width 0.3) (layer "F.Cu") (net "A"))
        \\  (segment (start 15 10) (end 15 15) (width 0.3) (layer "F.Cu") (net "A")))
    );
    var board = before;
    board.items = before.items[0..2];
    const config: ar.Config = .{};
    var s = try ar.Space.init(a, &board, &config, null);
    defer s.deinit();
    const from: ar.Resume = try .find(a, &s, &before);
    const route = from.routes[board.items[0].net];
    try testing.expectEqual(ar.Resume.State.kept, route.state);
    try testing.expectEqual(2, route.strokes.len);
    // Without the part that leads nowhere.
    for (route.strokes) |x| for (x.pts) |p| try testing.expect(p.x < 15.01);
}

test "a net that goes a long way round gets a shorter way" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head =
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 40 30) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 10 5) (property "Reference" "J1") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")))
        \\  (footprint "b" (layer "F.Cu") (at 20 5) (property "Reference" "J2") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")))
        \\
    ;
    const source = head ++ ")\n";
    const routed = head ++
        \\  (segment (start 10 5) (end 10 25) (width 0.3) (layer "F.Cu") (net "A"))
        \\  (segment (start 10 25) (end 20 25) (width 0.3) (layer "F.Cu") (net "A"))
        \\  (segment (start 20 25) (end 20 5) (width 0.3) (layer "F.Cu") (net "A")))
        \\
    ;
    const board = try loadBoard(a, source);
    const rules = board.rules;
    const mates = try a.alloc(u16, board.nets.len);
    @memset(mates, 0);
    // In the last case it is this long on purpose.
    for ([_]f64{ 15, 0, 60, 15 }, 0..) |detour, case| {
        const config: ar.Config = .{ .detour_mm = detour, .match = if (case < 3) &.{} else &.{.{ .nets = &.{"A"}, .from = "J1", .to = "J2", .length_mm = 50 }} };
        const found = try ar.Placer.run(testing.allocator, a, rules, &config, .{ .x = 0, .y = 0 }, .{ .source = source, .routed = routed, .missing = 0, .gaps = &.{}, .mates = mates }, 1, null, null);
        const length = lengthOf(try loadBoard(a, found.state.routed), "A");
        try testing.expectEqual(0, found.state.missing);
        try testing.expectEqual(@as(usize, @intFromBool(case == 0)), found.shortened);
        if (case == 0) try testing.expect(length < 12) else try testing.expect(length > 49);
    }
}

test "a net goes from part to part in the order asked for" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The straight way to U5 leads past U4.
    const source =
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 40 30) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 5 15) (property "Reference" "U1") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A0")))
        \\  (footprint "b" (layer "F.Cu") (at 15 15) (property "Reference" "U4") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A0")))
        \\  (footprint "c" (layer "F.Cu") (at 25 15) (property "Reference" "U5") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A0")))
        \\  (footprint "d" (layer "F.Cu") (at 15 20) (property "Reference" "R7") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A0"))))
    ;
    const b = try loadBoard(a, source);
    for ([_]bool{ false, true }) |ordered| {
        const config: ar.Config = .{ .order = if (ordered) &.{.{ .nets = &.{"A*"}, .parts = &.{ "U1", "U5", "U4", "R*" } }} else &.{} };
        var s = try ar.Space.init(a, &b, &config, null);
        defer s.deinit();
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
        defer r.deinit();
        const result = try r.run();
        try testing.expectEqual(0, result.missing);
        var out: std.Io.Writer.Allocating = .init(a);
        try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
        const length = lengthOf(try loadBoard(a, out.written()), "A0");
        // 20 mm to U5, 10 back to U4 and 5 to R7, instead of 20 in a line and 5.
        if (ordered) try testing.expect(length > 34 and length < 40) else try testing.expect(length < 26);
    }
}

test "a net is made as long as asked for" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 60 30) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 5 15) (property "Reference" "U1") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A0")))
        \\  (footprint "b" (layer "F.Cu") (at 25 15) (property "Reference" "U5") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A0")))
        \\  (footprint "c" (layer "F.Cu") (at 45 15) (property "Reference" "U4") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A0"))))
    ;
    const b = try loadBoard(a, source);
    const config: ar.Config = .{
        .order = &.{.{ .nets = &.{"A*"}, .parts = &.{ "U1", "U5", "U4" } }},
        .match = &.{
            .{ .nets = &.{"A*"}, .from = "U1", .to = "U5", .within_mm = 0.05, .length_mm = 26 },
            .{ .nets = &.{"A*"}, .from = "U5", .to = "U4", .within_mm = 0.05, .length_mm = 23 },
        },
    };
    var s = try ar.Space.init(a, &b, &config, null);
    defer s.deinit();
    const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
    defer r.deinit();
    const result = try r.run();
    try testing.expectEqual(0, result.missing);
    try testing.expectEqual(2, result.lengths.matched);
    var out: std.Io.Writer.Allocating = .init(a);
    try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
    // Within the pads, the way to the middle counts even where there is no track.
    const length = lengthOf(try loadBoard(a, out.written()), "A0");
    try testing.expect(length > 48.2 and length < 49.1);
}

test "nets are matched by the time to the chips" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One net on either side of the board, and one that changes sides.
    const b = try loadBoard(a,
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 60 40) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 10 10) (property "Reference" "U1")
        \\    (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A0") (die_delay 60))
        \\    (pad "2" smd rect (at 0 10) (size 0.6 0.6) (layers "B.Cu") (net "A1"))
        \\    (pad "3" smd rect (at 0 20) (size 0.6 0.6) (layers "F.Cu") (net "A2") (die_delay 5)))
        \\  (footprint "b" (layer "F.Cu") (at 40 10) (property "Reference" "U2")
        \\    (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A0"))
        \\    (pad "2" smd rect (at 0 10) (size 0.6 0.6) (layers "B.Cu") (net "A1"))
        \\    (pad "3" smd rect (at 0 20) (size 0.6 0.6) (layers "B.Cu") (net "A2"))))
    );
    const speed = [2]f64{ 6, 7 };
    var config: ar.Config = .{
        .layers = &.{ .{ .name = "F.Cu", .ps_per_mm = speed[0] }, .{ .name = "B.Cu", .ps_per_mm = speed[1] } },
        .via_ps_per_mm = 8,
        // This goes before the 5 ps in the board.
        .pad_delays = &.{.{ .pad = "U1.3", .ps = 40 }},
        .match = &.{.{ .nets = &.{"A*"}, .from = "U1", .to = "U2", .target_ps = 300, .within_ps = 0.5, .offsets = &.{.{ .net = "A1", .ps = 20 }} }},
    };
    try config.check();
    var s = try ar.Space.init(a, &b, &config, null);
    defer s.deinit();
    const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
    defer r.deinit();
    const result = try r.run();
    try testing.expectEqual(0, result.missing);
    try testing.expectEqual(3, result.lengths.matched);
    var out: std.Io.Writer.Allocating = .init(a);
    try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
    const done = try loadBoard(a, out.written());
    for ([_][]const u8{ "A0", "A1", "A2" }, [_]f64{ 60, 0, 40 }, [_]f64{ 300, 320, 300 }) |name, die, target| {
        var time = die;
        for (done.items) |x| if (std.mem.eql(u8, done.nets[x.net].name, name)) switch (x.kind) {
            .via => time += 1.6 * 8,
            .track => time += speed[if (x.layers.isSet(0)) 0 else 1] * x.shapes[0].pts[0].sub(x.shapes[0].pts[x.shapes[0].pts.len - 1]).len(),
            .pad => {
                var d = std.math.inf(f64);
                for (done.items) |y| if (y.kind == .track and y.net == x.net) for (y.shapes[0].pts) |p| {
                    d = @min(d, p.sub(x.pos).len());
                };
                time += speed[if (x.layers.isSet(0)) 0 else 1] * d;
            },
        };
        try testing.expectApproxEqAbs(target, time, 2);
    }
    // Typing errors don't go unnoticed.
    config.pad_delays = &.{.{ .pad = "U1.9", .ps = 40 }};
    try testing.expectError(error.UnknownPad, ar.Space.checkNames(&b, &config));
    config.match = &.{.{ .nets = &.{"A*"}, .length_mm = 50 }};
    try testing.expectError(error.BadConfig, config.check());
}

test "lengths are measured where only the edges of the copper meet" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The locked track from U2 is thin, and the earlier track ends just beside its end. The other
    // net has a via that the track doesn't end in the middle of.
    const before =
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 50 40) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 10 10) (property "Reference" "U1")
        \\    (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A0"))
        \\    (pad "2" smd rect (at 0 10) (size 0.6 0.6) (layers "F.Cu") (net "A1")))
        \\  (footprint "b" (layer "F.Cu") (at 40 10) (property "Reference" "U2")
        \\    (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A0"))
        \\    (pad "2" smd rect (at 0 10) (size 0.6 0.6) (layers "B.Cu") (net "A1")))
        \\  (segment (start 30 10) (end 40 10) (width 0.1) (locked yes) (layer "F.Cu") (net "A0"))
    ;
    const tracks =
        \\  (segment (start 10 10) (end 29.9 10.05) (width 0.25) (layer "F.Cu") (net "A0"))
        \\  (segment (start 10 20) (end 24.8 20.1) (width 0.25) (layer "F.Cu") (net "A1"))
        \\  (via (at 25 20) (size 0.6) (drill 0.3) (layers "F.Cu" "B.Cu") (net "A1"))
        \\  (segment (start 25 20) (end 40 20) (width 0.25) (layer "B.Cu") (net "A1"))
    ;
    const b = try loadBoard(a, before ++ ")");
    const old = try loadBoard(a, before ++ tracks ++ ")");
    // Both are 30 mm long, one of them and a via.
    const config: ar.Config = .{ .fit_share = 0, .match = &.{
        .{ .nets = &.{"A0"}, .from = "U1", .to = "U2", .within_mm = 0.1, .length_mm = 30 },
        .{ .nets = &.{"A1"}, .from = "U1", .to = "U2", .within_mm = 0.1, .length_mm = 31.6 },
    } };
    const result = (try resumeFrom(a, &b, &old, &config)).result;
    try testing.expectEqual(0, result.missing);
    try testing.expectEqual(0, result.lengths.unmeasured.len);
    try testing.expectEqual(2, result.lengths.matched);
}

test "a finished net is routed again with the one that needs its place" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // One layer and a wall with two gaps. A goes through the one that B needs, and only one track fits. There is no room
    // to go round the pads of A at the edge.
    const before =
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 4 0) (end 46 30) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 5 10) (property "Reference" "J1")
        \\    (pad "1" smd rect (at 0 0) (size 1 1) (layers "F.Cu") (net "A"))
        \\    (pad "2" smd rect (at 0 10) (size 1 1) (layers "F.Cu") (net "B")))
        \\  (footprint "b" (layer "F.Cu") (at 45 10) (property "Reference" "J2")
        \\    (pad "1" smd rect (at 0 0) (size 1 1) (layers "F.Cu") (net "A"))
        \\    (pad "2" smd rect (at 0 10) (size 1 1) (layers "F.Cu") (net "B")))
        \\  (zone (layers "B.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 0 0) (xy 50 0) (xy 50 30) (xy 0 30))))
        \\  (zone (layers "F.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 24 0) (xy 26 0) (xy 26 9.7) (xy 24 9.7))))
        \\  (zone (layers "F.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 24 10.3) (xy 26 10.3) (xy 26 19.7) (xy 24 19.7))))
        \\  (zone (layers "F.Cu") (keepout (tracks not_allowed) (vias not_allowed) (copperpour allowed)) (polygon (pts (xy 24 20.3) (xy 26 20.3) (xy 26 30) (xy 24 30))))
    ;
    const tracks =
        \\  (segment (start 5 10) (end 15 20) (width 0.25) (layer "F.Cu") (net "A"))
        \\  (segment (start 15 20) (end 35 20) (width 0.25) (layer "F.Cu") (net "A"))
        \\  (segment (start 35 20) (end 45 10) (width 0.25) (layer "F.Cu") (net "A"))
    ;
    const source = before ++ ")\n";
    const board = try loadBoard(a, source);
    const mates = try a.alloc(u16, board.nets.len);
    @memset(mates, 0);
    const net = for (board.nets, 0..) |n, i| {
        if (std.mem.eql(u8, n.name, "B")) break i;
    } else unreachable;
    const out = try ar.Placer.run(testing.allocator, a, board.rules, &.{}, .{ .x = 0, .y = 0 }, .{
        .source = source,
        .routed = before ++ tracks ++ ")\n",
        .missing = 1,
        .gaps = &.{.{ .net = @intCast(net), .at = .{ .x = 45, .y = 20 } }},
        .mates = mates,
    }, 4, null, null);
    try testing.expectEqual(0, out.state.missing);
}

test "a walled-in pad doesn't make the router search the whole board" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 110 110) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 20 20) (property "Reference" "U1") (pad "1" smd rect (at 0 0) (size 0.3 0.3) (layers "F.Cu") (net "A")))
        \\  (footprint "b" (layer "F.Cu") (at 90 90) (property "Reference" "U2") (pad "1" smd rect (at 0 0) (size 0.3 0.3) (layers "F.Cu") (net "A")))
        \\  (segment (start 19.6 19.6) (end 20.4 19.6) (width 0.2) (layer "F.Cu") (net "B"))
        \\  (segment (start 20.4 19.6) (end 20.4 20.4) (width 0.2) (layer "F.Cu") (net "B"))
        \\  (segment (start 20.4 20.4) (end 19.6 20.4) (width 0.2) (layer "F.Cu") (net "B"))
        \\  (segment (start 19.6 20.4) (end 19.6 19.6) (width 0.2) (layer "F.Cu") (net "B")))
    ;
    const b = try loadBoard(a, source);
    const config: ar.Config = .{ .grid_mm = 0.1, .fine_pass = false };
    var s = try ar.Space.init(a, &b, &config, null);
    defer s.deinit();
    const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
    defer r.deinit();
    const result = try r.run();
    try testing.expectEqual(1, result.missing);
    // Only set when it had to search everywhere.
    for (r.nets) |n| try testing.expect(!n.reachable);
}

test "a net without room for bumps goes another way to get the right length" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Fixed tracks on both sides leave no room for bumps, on either layer.
    const source =
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 50 50) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 10 25) (property "Reference" "U1") (pad "1" smd rect (at 0 0) (size 0.4 0.4) (layers "F.Cu") (net "A")))
        \\  (footprint "b" (layer "F.Cu") (at 35 25) (property "Reference" "U5") (pad "1" smd rect (at 0 0) (size 0.4 0.4) (layers "F.Cu") (net "A")))
        \\  (segment (start 9 24.4) (end 36 24.4) (width 0.2) (layer "F.Cu") (net "B"))
        \\  (segment (start 9 25.6) (end 36 25.6) (width 0.2) (layer "F.Cu") (net "B")))
    ;
    const b = try loadBoard(a, source);
    for ([_]f64{ 0, 0.25 }) |share| {
        const config: ar.Config = .{ .fit_share = share, .match = &.{.{ .nets = &.{"A"}, .from = "U1", .to = "U5", .within_mm = 0.1, .length_mm = 38 }} };
        var s = try ar.Space.init(a, &b, &config, null);
        defer s.deinit();
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
        defer r.deinit();
        const result = try r.run();
        try testing.expectEqual(0, result.missing);
        try testing.expectEqual(@as(u32, @intFromBool(share > 0)), result.lengths.matched);
        if (share == 0) continue;
        var out: std.Io.Writer.Allocating = .init(a);
        try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
        const length = lengthOf(try loadBoard(a, out.written()), "A");
        // Vias count too.
        try testing.expect(length > 34 and length < 38.2);
    }
}

test "a net only uses the layers it is limited to" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source =
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (4 "In1.Cu" signal) (6 "In2.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 60 40) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 10 10) (property "Reference" "U1") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A"))
        \\    (pad "2" smd rect (at 0 10) (size 0.4 0.4) (layers "F.Cu") (net "D_P")) (pad "3" smd rect (at 0 11) (size 0.4 0.4) (layers "F.Cu") (net "D_N"))
        \\    (pad "4" smd rect (at 0 20) (size 0.6 0.6) (layers "F.Cu") (net "C")) (pad "5" smd rect (at 0 25) (size 0.6 0.6) (layers "F.Cu") (net "E")))
        \\  (footprint "b" (layer "F.Cu") (at 40 10) (property "Reference" "U2") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A"))
        \\    (pad "2" smd rect (at 0 10) (size 0.4 0.4) (layers "F.Cu") (net "D_P")) (pad "3" smd rect (at 0 11) (size 0.4 0.4) (layers "F.Cu") (net "D_N"))
        \\    (pad "4" smd rect (at 0 20) (size 0.6 0.6) (layers "F.Cu") (net "C")) (pad "5" smd rect (at 0 25) (size 0.6 0.6) (layers "F.Cu") (net "E"))))
    ;
    const b = try loadBoard(a, source);
    // The length asked for A takes bumps, and those have to stay on the layer too.
    const match: []const ar.Config.Match = &.{.{ .nets = &.{"A"}, .from = "U1", .to = "U2", .within_mm = 0.1, .length_mm = 40 }};
    const config: ar.Config = .{ .match = match, .only_layers = &.{
        .{ .nets = &.{ "A", "E", "D_*" }, .layers = &.{"In2.Cu"} },
        .{ .nets = &.{"*"}, .layers = &.{ "F.Cu", "B.Cu" } },
    } };
    var s = try ar.Space.init(a, &b, &config, null);
    defer s.deinit();
    const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
    defer r.deinit();
    const result = try r.run();
    try testing.expectEqual(0, result.missing);
    try testing.expectEqual(1, result.lengths.matched - result.pairs);
    try testing.expectEqual(1, result.coupled);
    var out: std.Io.Writer.Allocating = .init(a);
    try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
    const done = try loadBoard(a, out.written());
    var inner: f64 = 0;
    for (done.items) |x| if (x.kind == .track) {
        if (std.mem.eql(u8, done.nets[x.net].name, "C")) {
            try testing.expect(x.layers.isSet(0));
            continue;
        }
        const pts = x.shapes[0].pts;
        if (x.layers.isSet(2)) {
            inner += pts[0].sub(pts[1]).len();
            continue;
        }
        // Only the way from a pad to its via.
        try testing.expect(x.layers.isSet(0));
        for (pts) |p| try testing.expect(for (done.items) |pad| {
            if (pad.kind == .pad and pad.net == x.net and pad.shapes[0].distance(p).d < 1.001) break true;
        } else false);
    };
    try testing.expect(inner > 120);

    // Taking it over keeps it, and with another layer asked for it has to go.
    for ([_][]const u8{ "In2.Cu", "B.Cu" }, [_]ar.Resume.State{ .kept, .dropped }) |layer, state| {
        const other: ar.Config = .{ .only_layers = &.{.{ .nets = &.{ "A", "E", "D_*" }, .layers = &.{layer} }} };
        var t = try ar.Space.init(a, &b, &other, null);
        defer t.deinit();
        const from: ar.Resume = try .find(a, &t, &done);
        for (from.routes, b.nets) |route, net| {
            if (net.name.len > 0) try testing.expectEqual(if (std.mem.eql(u8, net.name, "C")) ar.Resume.State.kept else state, route.state);
        }
    }

    // Names that aren't there are mistakes, and so are layers without tracks.
    const wrong = [_]ar.Config.OnlyLayers{
        .{ .nets = &.{"A"}, .layers = &.{"In7.Cu"} },
        .{ .nets = &.{"A"}, .layers = &.{"In1.Cu"} },
    };
    for (wrong, [_]anyerror{ error.UnknownLayer, error.LayerWithoutTracks }) |o, e| {
        const bad: ar.Config = .{ .only_layers = &.{o}, .layers = &.{.{ .name = "In1.Cu", .route = false }} };
        try testing.expectError(e, ar.Space.init(a, &b, &bad, null));
    }
    const typo: ar.Config = .{ .only_layers = &.{.{ .nets = &.{"X*"}, .layers = &.{"F.Cu"} }} };
    try testing.expectError(error.UnknownNet, ar.Space.checkNames(&b, &typo));
    try testing.expectError(error.BadConfig, (ar.Config{ .only_layers = &.{.{ .nets = &.{"A"}, .layers = &.{} }} }).check());
}

test "a net stays open if there is no way on its layers, and the report says so" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b = try loadBoard(a,
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 40 20) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 10 10) (property "Reference" "J1") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")))
        \\  (footprint "b" (layer "F.Cu") (at 30 10) (property "Reference" "J2") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")))
        \\  (zone (layers "B.Cu") (keepout (tracks not_allowed) (vias allowed) (copperpour allowed)) (polygon (pts (xy 19 0) (xy 21 0) (xy 21 20) (xy 19 20)))))
    );
    for ([_]bool{ false, true }) |only| {
        const config: ar.Config = .{ .max_rounds = 5, .only_layers = if (only) &.{.{ .nets = &.{"A"}, .layers = &.{"B.Cu"} }} else &.{} };
        var s = try ar.Space.init(a, &b, &config, null);
        defer s.deinit();
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
        defer r.deinit();
        try testing.expectEqual(@as(usize, @intFromBool(only)), (try r.run()).missing);
        const opens = try ar.Explain.find(testing.allocator, a, &b, b.items, &config, .{ .x = 0, .y = 0 });
        try testing.expectEqual(1, opens.len);
        try testing.expectEqual(@as(ar.Explain.Cause, if (only) .fixed else .none), opens[0].cause);
        try testing.expectEqual(only, opens[0].limited);
    }
}

test "a finished net is still finished after writing and loading it again" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The first ends just inside its pad and meets the via off its middle. The second has one
    // end of many short fixed tracks.
    var fixed: std.Io.Writer.Allocating = .init(a);
    for (0..60) |i| try fixed.writer.print("(segment (start {d} 25) (end {d} 25) (width 0.25) (layer \"F.Cu\") (net \"B\"))\n", .{ 10 + 0.1 * @as(f64, @floatFromInt(i)), 10 + 0.1 * @as(f64, @floatFromInt(i + 1)) });
    const head = try std.fmt.allocPrint(a,
        \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
        \\  (gr_rect (start 0 0) (end 40 30) (layer "Edge.Cuts"))
        \\  (footprint "a" (layer "F.Cu") (at 10 10) (property "Reference" "J1") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "F.Cu") (net "A")) (pad "2" smd rect (at 0 15) (size 0.6 0.6) (layers "F.Cu") (net "B")))
        \\  (footprint "b" (layer "B.Cu") (at 30 10) (property "Reference" "J2") (pad "1" smd rect (at 0 0) (size 0.6 0.6) (layers "B.Cu") (net "A")) (pad "2" smd rect (at 0 15) (size 0.6 0.6) (layers "B.Cu") (net "B")))
        \\  {s}
    , .{fixed.written()});
    const b = try loadBoard(a, try std.mem.concat(a, u8, &.{ head, ")" }));
    var before = try loadBoard(a, try std.mem.concat(a, u8, &.{
        head,
        \\  (segment (start 10.25 10) (end 10.35 10) (width 0.25) (layer "F.Cu") (net "A"))
        \\  (segment (start 10.35 10) (end 20 10) (width 0.25) (layer "F.Cu") (net "A"))
        \\  (via (at 20.1 10.1) (size 0.6) (drill 0.3) (layers "F.Cu" "B.Cu") (net "A"))
        \\  (segment (start 20.1 10.1) (end 30 10) (width 0.25) (layer "B.Cu") (net "A")))
    }));
    const config: ar.Config = .{ .fit_share = 0, .match = &.{.{ .nets = &.{ "A", "B" }, .from = "J1", .to = "J2", .length_mm = 22 }} };
    for (0..3) |pass| {
        var s = try ar.Space.init(a, &b, &config, null);
        defer s.deinit();
        const from: ar.Resume = try .find(a, &s, &before);
        for (from.routes, b.nets) |route, net| if (net.name.len > 0) {
            const new = pass == 0 and std.mem.eql(u8, net.name, "B");
            try testing.expectEqual(@as(ar.Resume.State, if (new) .new else .kept), route.state);
        };
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
        defer r.deinit();
        r.resumed = &from;
        const result = try r.run();
        try testing.expectEqual(0, result.missing);
        try testing.expectEqual(2, result.lengths.compared);
        var out: std.Io.Writer.Allocating = .init(a);
        try ar.output.write(&out.writer, &s, result.links, result.wires, result.tuned);
        before = try loadBoard(a, out.written());
    }
}

test "a pad only counts as joined to a pour where its spokes end in it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Two pads close together. Fixed tracks keep the pour away from the first one's spokes, or
    // all but one, or none.
    const all = [_][]const u8{
        \\(segment (start 8.9 8) (end 8.9 12) (width 0.2) (layer "F.Cu") (net "X"))
        \\(segment (start 8.9 8) (end 10.35 8) (width 0.2) (layer "F.Cu") (net "X"))
        ,
        \\(segment (start 8.9 12) (end 10.35 12) (width 0.2) (layer "F.Cu") (net "X"))
        ,
        "",
    };
    for (0..3) |case| {
        const b = try loadBoard(a, try std.fmt.allocPrint(a,
            \\(kicad_pcb (version 20260206) (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
            \\  (gr_rect (start 0 0) (end 30 20) (layer "Edge.Cuts"))
            \\  (footprint "a" (layer "F.Cu") (at 10 10) (property "Reference" "U1") (pad "1" smd roundrect (at 0 0) (size 0.3 3) (layers "F.Cu") (roundrect_rratio 0.25) (net "GND"))
            \\    (pad "2" smd roundrect (at 0.5 0) (size 0.3 3) (layers "F.Cu") (roundrect_rratio 0.25) (net "GND")))
            \\  (zone (net "GND") (layers "F.Cu") (connect_pads (clearance 0.2)) (min_thickness 0.2) (fill yes (thermal_gap 0.25) (thermal_bridge_width 0.3)) (polygon (pts (xy 1 1) (xy 29 1) (xy 29 19) (xy 1 19))))
            \\  {s}{s})
        , .{ if (case < 2) all[0] else "", if (case == 0) all[1] else "" }));
        const config: ar.Config = .{};
        var s = try ar.Space.init(a, &b, &config, null);
        defer s.deinit();
        const r: *ar.Router = try .init(testing.allocator, a, &s, 0, 1);
        defer r.deinit();
        const result = try r.run();
        try testing.expectEqual(0, result.missing);
        const net = b.items[0].net;
        // Only the first pad of the first case needs a track of its own, to the other pad or the pour.
        try testing.expectEqual(@as(usize, @intFromBool(case == 0)), result.links[net].len);
        for (result.links[net]) |link| {
            var ends: usize = 0;
            for ([_]u32{ link.nodes[0], link.nodes[link.nodes.len - 1] }) |n| ends += @intFromBool(b.items[0].shapes[0].contains(s.point(n)));
            try testing.expectEqual(1, ends);
        }
    }
}

/// K(k) of an elliptic integral, by the arithmetic-geometric mean.
fn ellipticK(k: f64) f64 {
    var a: f64 = 1;
    var b = @sqrt(1 - k * k);
    for (0..20) |_| {
        const c = (a + b) / 2;
        b = @sqrt(a * b);
        a = c;
    }
    return std.math.pi / (2 * a);
}

test "impedance and coupling of tracks" {
    // Published values for thin strips on a surface.
    try testing.expectApproxEqRel(126.5, ar.Line.alone(.{ .surface = true, .er = 1, .thickness = 0, .h = 1 }, 1).ohm, 0.005);
    try testing.expectApproxEqRel(49.5, ar.Line.alone(.{ .surface = true, .er = 9.8, .thickness = 0, .h = 1 }, 1).ohm, 0.01);
    // Between two planes there is an exact solution (Cohn).
    const spot: ar.Line.Place = .{ .surface = false, .er = 4, .thickness = 0, .h = 0.5, .h2 = 0.5 };
    const tanh = std.math.tanh;
    const quarter: f64 = std.math.pi / 2.0;
    const k = tanh(quarter * 0.4);
    const single = ar.Line.alone(spot, 0.4);
    try testing.expectApproxEqRel(30 * std.math.pi / 2.0 * ellipticK(@sqrt(1 - k * k)) / ellipticK(k), single.ohm, 0.003);
    try testing.expectApproxEqRel(0.299792458 / 2.0, single.speed, 1e-6);
    const ke = tanh(quarter * 0.4) * tanh(quarter * 0.7);
    const ko = tanh(quarter * 0.4) / tanh(quarter * 0.7);
    const even = ellipticK(@sqrt(1 - ke * ke)) / ellipticK(ke);
    const odd = ellipticK(@sqrt(1 - ko * ko)) / ellipticK(ko);
    const c = ar.Line.coupling(spot, 0.4, 0.4, 0.7);
    try testing.expectApproxEqRel((even - odd) / (even + odd) / 2, c.back, 0.01);
    // With the same material all round, both directions cancel.
    try testing.expectApproxEqAbs(0, c.ahead, 1e-9);
}

const two_tracks =
    \\(kicad_pcb (version 20260206) (general (thickness 1))
    \\ (layers (0 "F.Cu" signal) (2 "B.Cu" signal))
    \\ (setup (stackup (layer "F.Cu" (type "copper") (thickness 0.001)) (layer "d" (type "core") (thickness 0.2) (epsilon_r 4.3) (loss_tangent 0))
    \\  (layer "B.Cu" (type "copper") (thickness 0.001))))
    \\ (gr_rect (start -5 -5) (end 65 5) (layer "Edge.Cuts"))
    \\ (zone (net "GND") (layer "B.Cu") (polygon (pts (xy -5 -5) (xy 65 -5) (xy 65 5) (xy -5 5))))
    \\ (footprint "a" (layer "F.Cu") (at 0 0) (property "Reference" "A")
    \\  (pad "1" smd circle (at 0 0) (size 0.2 0.2) (layers "F.Cu") (net "loud")) (pad "2" smd circle (at 0 0.5) (size 0.2 0.2) (layers "F.Cu") (net "still")))
    \\ (footprint "b" (layer "F.Cu") (at 60 0) (property "Reference" "B")
    \\  (pad "1" smd circle (at 0 0) (size 0.2 0.2) (layers "F.Cu") (net "loud")) (pad "2" smd circle (at 0 0.5) (size 0.2 0.2) (layers "F.Cu") (net "still")))
    \\ (segment (start 0 0) (end 60 0) (width 0.3) (layer "F.Cu") (net "loud"))
    \\ (segment (start 60 0.5) (end 0 0.5) (width 0.3) (layer "F.Cu") (net "still")))
;
fn arrival(x: []const f32, v: f64) f64 {
    return for (x[0 .. x.len - 1], x[1..], 0..) |a, b, i| {
        if ((a < v) != (b < v)) break @as(f64, @floatFromInt(i)) + (v - a) / (b - a);
    } else std.math.inf(f64);
}

test "signals on two tracks" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const board = try ar.Board.load(a, two_tracks, try ar.Rules.parse(a, try read(a, "testdata/pmod_hub75/pmod_hub75.kicad_pro")));
    const spot: ar.Line.Place = .{ .surface = true, .er = 4.3, .thickness = 0.001, .h = 0.2 };
    const line = ar.Line.alone(spot, 0.3);
    const flight = 60 / line.speed;

    const Group = ar.Sim.Config.Group;
    var groups = [_]Group{
        .{ .name = "loud", .nets = &.{"loud"}, .mbps = 500, .toggle = &.{"*"}, .driver = .{ .part = "A", .ohm = line.ohm, .high = 1, .rise_ps = 100 }, .loads = &.{.{ .part = "B" }} },
        .{ .name = "still", .nets = &.{"still"}, .mbps = 500, .toggle = &.{"*"}, .driver = .{ .part = "A", .ohm = line.ohm, .high = 1e-9, .rise_ps = 100 }, .loads = &.{ .{ .part = "B", .ohm = line.ohm }, .{ .part = "A" } } },
    };
    const config: ar.Sim.Config = .{ .groups = &groups, .bits = 32, .step_ps = 0.5 };

    // The driver matches the line, so an open end shows the whole swing at once and nothing comes back.
    var r = try ar.Sim.run(a, &board, &config);
    try testing.expectEqual(0, r.missing.len);
    try testing.expectEqual(3, r.eyes.len);
    const loud = r.quiet[0];
    try testing.expectApproxEqAbs(0, loud.low, 0.01);
    try testing.expectApproxEqAbs(1, loud.high, 0.01);
    // Half of the first edge is there after half the rise time.
    try testing.expectApproxEqAbs(50 + flight, 0.5 * arrival(loud.samples, 0.5), 1);
    // Without neighbours the other track is silent.
    try testing.expect(r.quiet[1].high < 1e-6 and r.quiet[2].high < 1e-6);

    // The wires in the packages add their time.
    var packed_config = config;
    packed_config.packages = &.{ .{ .pad = "A.*", .ps = 40, .ohm = line.ohm }, .{ .pad = "B.1", .ps = 25, .ohm = line.ohm } };
    r = try ar.Sim.run(a, &board, &packed_config);
    try testing.expectApproxEqAbs(50 + flight + 65, 0.5 * arrival(r.quiet[0].samples, 0.5), 1);

    // Matched at both ends: half the swing.
    groups[0].loads = &.{.{ .part = "B", .ohm = line.ohm }};
    r = try ar.Sim.run(a, &board, &config);
    try testing.expectApproxEqAbs(0.5, r.quiet[0].high, 0.01);
    // At the near end, crosstalk stays at a level. At the far end it is a pulse as steep as the edge.
    const c = ar.Line.coupling(spot, 0.3, 0.3, 0.5);
    var near: f64 = 0;
    var far: f64 = 0;
    for (r.eyes[1..]) |e| if (std.mem.eql(u8, e.part, "A")) {
        near = e.high;
    } else {
        far = e.low;
    };
    try testing.expectApproxEqRel(0.5 * c.back, near, 0.03);
    // The steepest part of the edge is 1.5 times the mean.
    try testing.expectApproxEqRel(0.5 * c.ahead * 60 * 1.5 / 100, far, 0.03);

    // A low resistance pulls towards its voltage.
    groups[0].loads = &.{.{ .part = "B", .ohm = line.ohm / 2, .v = 1 }};
    r = try ar.Sim.run(a, &board, &config);
    try testing.expectApproxEqAbs(2.0 / 3.0, r.quiet[0].low, 0.01);
    try testing.expectApproxEqAbs(1, r.quiet[0].high, 0.01);

    // A mask that is too large is noticed, and so is a wire that is cut.
    groups[0].mask_v = 0.9;
    r = try ar.Sim.run(a, &board, &config);
    try testing.expect(!r.eyes[0].ok and r.eyes[1].ok);
    const cut = try std.mem.replaceOwned(u8, a, two_tracks, "(start 0 0) (end 60 0)", "(start 0 0) (end 50 0)");
    const broken = try ar.Board.load(a, cut, board.rules);
    r = try ar.Sim.run(a, &broken, &config);
    try testing.expectEqual(1, r.missing.len);
}

test "example of a simulation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var diag: std.zon.parse.Diagnostics = undefined;
    const config = try ar.Sim.Config.parse(a, try a.dupeSentinel(u8, try read(a, "config/ddr4_write.zon"), 0), &diag);
    try config.check();
}
