//! The tracks and vias in use, by place, to measure exact distances between them. The grid
//! can't tell whether tracks that are not on it keep their distance.
const std = @import("std");
const geom = @import("geom.zig");
const Space = @import("Space.zig");
const Router = @import("Router.zig");
const Point = geom.Point;
const Stroke = Router.Stroke;
const Nearby = @This();

const cell_mm = 1;
const Entry = struct { net: u16, stroke: Stroke };
const Cell = struct { x: i32, y: i32 };

gpa: std.mem.Allocator,
s: *const Space,
cells: std.AutoHashMapUnmanaged(Cell, std.ArrayList(Entry)) = .empty,
/// Per net: the cells it is in.
of: []std.ArrayList(Cell),
/// Widest copper so far, and the largest clearance of any class.
half: f64 = 0,
clearance: f64,

pub fn init(gpa: std.mem.Allocator, s: *const Space) !Nearby {
    const of = try gpa.alloc(std.ArrayList(Cell), s.board.nets.len);
    @memset(of, .empty);
    var clearance = @max(s.board.rules.hole_clearance, s.board.rules.hole_to_hole);
    for (s.board.rules.classes) |c| clearance = @max(clearance, c.clearance);
    return .{ .gpa = gpa, .s = s, .of = of, .clearance = clearance };
}
pub fn deinit(n: *Nearby) void {
    var it = n.cells.valueIterator();
    while (it.next()) |list| list.deinit(n.gpa);
    n.cells.deinit(n.gpa);
    for (n.of) |*o| o.deinit(n.gpa);
    n.gpa.free(n.of);
}

/// Pieces no longer than a cell, each filed under its middle.
fn pieces(stroke: Stroke) usize {
    return @intFromFloat(@max(1, @ceil(stroke.pts[1].sub(stroke.pts[0]).len() / cell_mm)));
}
fn middle(stroke: Stroke, i: usize, count: usize) Point {
    const f = (@as(f64, @floatFromInt(i)) + 0.5) / @as(f64, @floatFromInt(count));
    const way = stroke.pts[1].sub(stroke.pts[0]);
    return .{ .x = stroke.pts[0].x + way.x * f, .y = stroke.pts[0].y + way.y * f };
}
fn cellAt(p: Point) Cell {
    return .{ .x = @intFromFloat(@floor(p.x / cell_mm)), .y = @intFromFloat(@floor(p.y / cell_mm)) };
}

pub fn add(n: *Nearby, net: u16, strokes: []const Stroke) !void {
    for (strokes) |stroke| {
        n.half = @max(n.half, stroke.half);
        const count = pieces(stroke);
        for (0..count) |i| {
            const cell = cellAt(middle(stroke, i, count));
            const slot = try n.cells.getOrPut(n.gpa, cell);
            if (!slot.found_existing) slot.value_ptr.* = .empty;
            try slot.value_ptr.append(n.gpa, .{ .net = net, .stroke = stroke });
            try n.of[net].append(n.gpa, cell);
        }
    }
}
pub fn remove(n: *Nearby, net: u16) void {
    for (n.of[net].items) |cell| {
        const list = n.cells.getPtr(cell).?;
        var i: usize = 0;
        while (i < list.items.len) {
            if (list.items[i].net == net) _ = list.swapRemove(i) else i += 1;
        }
    }
    n.of[net].clearRetainingCapacity();
}

/// Adds to `out` every net that `strokes` are too close to, apart from `mate`.
pub fn clashing(n: *const Nearby, gpa: std.mem.Allocator, net: u16, mate: u16, strokes: []const Stroke, out: *std.AutoArrayHashMapUnmanaged(u16, void)) !void {
    for (strokes) |x| {
        var it: Finder = .init(n, net, mate, x);
        while (it.next()) |f| try out.put(gpa, f.net, {});
    }
}
/// The first place where `stroke` is too close to another net's, apart from `mate`.
pub fn clash(n: *const Nearby, net: u16, mate: u16, stroke: Stroke) ?Point {
    var it: Finder = .init(n, net, mate, stroke);
    return if (it.next()) |f| f.at else null;
}

/// Goes through all pieces of other nets that are too close to a stroke.
const Finder = struct {
    n: *const Nearby,
    net: u16,
    mate: u16,
    stroke: Stroke,
    kind: Space.Kind,
    count: usize,
    piece: usize = 0,
    /// Cells around the piece, and where the search is in them.
    a: Cell = undefined,
    b: Cell = undefined,
    at: Cell = undefined,
    entry: usize = 0,

    fn init(n: *const Nearby, net: u16, mate: u16, stroke: Stroke) Finder {
        var f: Finder = .{ .n = n, .net = net, .mate = mate, .stroke = stroke, .kind = kindOf(n.s, net, stroke), .count = pieces(stroke) };
        f.start();
        return f;
    }
    fn start(f: *Finder) void {
        const reach = f.stroke.half + f.n.half + f.n.clearance + cell_mm;
        const m = middle(f.stroke, f.piece, f.count);
        f.a = cellAt(.{ .x = m.x - reach, .y = m.y - reach });
        f.b = cellAt(.{ .x = m.x + reach, .y = m.y + reach });
        f.at = f.a;
        f.entry = 0;
    }
    fn next(f: *Finder) ?struct { net: u16, at: Point } {
        const s = f.n.s;
        while (true) {
            const list: []const Entry = if (f.n.cells.get(f.at)) |l| l.items else &.{};
            while (f.entry < list.len) {
                const e = list[f.entry];
                f.entry += 1;
                if (e.net == f.net or e.net == f.mate) continue;
                if (e.stroke.layer != null and f.stroke.layer != null and e.stroke.layer.? != f.stroke.layer.?) continue;
                const need = s.reachFrom(f.kind, e.stroke.half, s.board.classOf(e.net).clearance, e.stroke.drill_r);
                if (geom.between(f.stroke.pts, e.stroke.pts) < need - 1e-5) return .{ .net = e.net, .at = middle(f.stroke, f.piece, f.count) };
            }
            f.entry = 0;
            if (f.at.x < f.b.x) {
                f.at.x += 1;
            } else if (f.at.y < f.b.y) {
                f.at = .{ .x = f.a.x, .y = f.at.y + 1 };
            } else {
                f.piece += 1;
                if (f.piece >= f.count) return null;
                f.start();
            }
        }
    }
};
/// Stands for copper of just this size.
pub fn kindOf(s: *const Space, net: u16, stroke: Stroke) Space.Kind {
    return .{
        .what = if (stroke.layer == null) .via else .track,
        .layers = .empty,
        .r = stroke.half,
        .clearance = s.board.classOf(net).clearance,
        .drill_r = stroke.drill_r,
    };
}
