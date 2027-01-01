//! Writes boards. Everything except tracks and vias is copied byte for byte.
const std = @import("std");
const sexpr = @import("sexpr.zig");
const Board = @import("Board.zig");
const Space = @import("Space.zig");
const Router = @import("Router.zig");
const pair = @import("pair.zig");
const Point = @import("geom.zig").Point;
const Writer = std.Io.Writer;

/// Copies a board without its tracks and vias. Locked ones stay.
pub fn strip(w: *Writer, source: []const u8, root: sexpr.Node) !usize {
    var pos: usize = 0;
    var removed: usize = 0;
    for (root.items) |n| {
        if (!n.is("segment") and !n.is("arc") and !n.is("via")) continue;
        if (n.childIs("locked", "yes")) continue;
        // Take the rest of the line with it.
        var from = n.start;
        while (from > pos and (source[from - 1] == '\t' or source[from - 1] == ' ')) from -= 1;
        if (from > pos and source[from - 1] == '\n') from -= 1;
        try w.writeAll(source[pos..from]);
        pos = n.end;
        removed += 1;
    }
    try w.writeAll(source[pos..]);
    return removed;
}

/// Copies the board and adds the routed tracks and vias at the end.
pub fn write(w: *Writer, s: *const Space, links: []const []const Router.Link, wires: []const []const pair.Wire, tuned: []const ?[]const Router.Stroke) !void {
    const b = s.board;
    const end = b.root.end - 1;
    var ids: std.Random.DefaultPrng = .init(std.hash.Wyhash.hash(0, b.source));
    try w.writeAll(std.mem.trimEnd(u8, b.source[0..end], " \t\r\n"));
    try w.writeByte('\n');
    for (links, 0..) |net_links, net| {
        const name = b.nets[net].name;
        if (tuned[net]) |strokes| {
            for (strokes) |x| if (x.layer) |layer| {
                if (x.pts[0].sub(x.pts[1]).len() > 1e-6) try segment(w, x.pts[0], x.pts[1], 2 * x.half, b.layers[layer].name, name, ids.random());
            } else try via(w, b, x.pts[0], 2 * x.half, 2 * x.drill_r, name, ids.random());
        }
        if (tuned[net] == null) for (wires[net]) |x| for (x.pts[0 .. x.pts.len - 1], x.pts[1..]) |p, q| {
            if (p.sub(q).len() > 1e-6) try segment(w, p, q, x.width, b.layers[x.layer].name, name, ids.random());
        };
        for (net_links) |link| {
            const nodes = link.nodes;
            for ([_]u32{ nodes[0], nodes[nodes.len - 1] }) |node| if (s.stubs.get(node)) |to|
                try segment(w, s.point(node), to, s.width(@intCast(net), .narrow), b.layers[node / s.area].name, name, ids.random());
            if (tuned[net] != null) continue;
            var i: usize = 0;
            while (i + 1 < nodes.len) {
                const p = s.point(nodes[i]);
                if (nodes[i] % s.area == nodes[i + 1] % s.area) {
                    const v = s.viaKind(@intCast(net), link.size[i + 1]);
                    try via(w, b, p, 2 * v.r, 2 * v.drill_r, name, ids.random());
                    i += 1;
                    continue;
                }
                const j = link.runEnd(i, s.area);
                try segment(w, p, s.point(nodes[j]), s.width(@intCast(net), link.size[j]), b.layers[nodes[i] / s.area].name, name, ids.random());
                i = j;
            }
        }
    }
    try w.writeAll(b.source[end..]);
}

/// Copies the board and adds tracks and vias at the end.
pub fn append(w: *Writer, b: *const Board, items: []const Board.Item) !void {
    const end = b.root.end - 1;
    var ids: std.Random.DefaultPrng = .init(std.hash.Wyhash.hash(1, b.source));
    try w.writeAll(std.mem.trimEnd(u8, b.source[0..end], " \t\r\n"));
    try w.writeByte('\n');
    for (items) |x| try item(w, b, x, ids.random());
    try w.writeAll(b.source[end..]);
}

/// Writes one track or via.
pub fn item(w: *Writer, b: *const Board, x: Board.Item, random: std.Random) !void {
    const shape = x.shapes[0];
    const name = b.nets[x.net].name;
    if (x.hole) |h| return via(w, b, shape.pts[0], 2 * shape.r, 2 * h.shape.r, name, random);
    try segment(w, shape.pts[0], shape.pts[1], 2 * shape.r, b.layers[x.layers.findFirstSet().?].name, name, random);
}
fn via(w: *Writer, b: *const Board, at: Point, size: f64, drill: f64, net: []const u8, random: std.Random) !void {
    try w.print("\t(via\n\t\t(at {d} {d})\n\t\t(size {d})\n\t\t(drill {d})\n\t\t(layers ", .{ mm(at.x), mm(at.y), mm(size), mm(drill) });
    try sexpr.quote(w, b.layers[0].name);
    try w.writeByte(' ');
    try sexpr.quote(w, b.layers[b.layers.len - 1].name);
    try w.writeAll(")\n");
    try tail(w, net, random);
}
fn segment(w: *Writer, a: Point, b: Point, width: f64, layer: []const u8, net: []const u8, random: std.Random) !void {
    try w.print("\t(segment\n\t\t(start {d} {d})\n\t\t(end {d} {d})\n\t\t(width {d})\n\t\t(layer ", .{ mm(a.x), mm(a.y), mm(b.x), mm(b.y), mm(width) });
    try sexpr.quote(w, layer);
    try w.writeAll(")\n");
    try tail(w, net, random);
}
fn tail(w: *Writer, net: []const u8, random: std.Random) !void {
    var id: [16]u8 = undefined;
    random.bytes(&id);
    id[6] = id[6] & 0x0f | 0x40; // UUID version 4
    id[8] = id[8] & 0x3f | 0x80;
    try w.writeAll("\t\t(net ");
    try sexpr.quote(w, net);
    try w.print(")\n\t\t(uuid \"{x}-{x}-{x}-{x}-{x}\")\n\t)\n", .{ id[0..4], id[4..6], id[6..8], id[8..10], id[10..16] });
}
/// Rounds to KiCad's own unit, one nanometre.
fn mm(v: f64) f64 {
    return @round(v * 1e6) / 1e6;
}
