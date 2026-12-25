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
    const s = try ar.Space.init(a, &b, &config, null);
    var text: [2][]u8 = undefined;
    for (&text) |*t| {
        var r: ar.Router = try .init(testing.allocator, a, &s, 1);
        defer r.deinit();
        const result = try r.run();
        try testing.expectEqual(0, result.missing);
        var out: std.Io.Writer.Allocating = .init(a);
        try ar.output.write(&out.writer, &s, result.links);
        t.* = out.written();
    }
    try testing.expectEqualStrings(text[0], text[1]);
    // Stripping the result must give the input back: nothing else was touched.
    try testing.expectEqualStrings(source, try stripped(a, text[0]));
    // Loading the result must show one piece of copper per net, apart from the pour's.
    const done = try loadBoard(a, text[0]);
    const after = try ar.Space.init(a, &done, &config, null);
    for (done.nets, after.terminals) |n, terms| {
        if (!std.mem.eql(u8, n.name, "GND")) try testing.expect(terms.len <= 1);
    }
}
