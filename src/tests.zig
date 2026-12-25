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
        const one = result.wires[1].?;
        const two = result.wires[2].?;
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
