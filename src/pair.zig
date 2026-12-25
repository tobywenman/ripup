//! Geometry of differential pairs: splits one path into two tracks at a fixed distance.
const std = @import("std");
const geom = @import("geom.zig");
const Point = geom.Point;

/// One net's half of a pair: a track on one layer that doesn't follow the grid.
pub const Wire = struct {
    pts: []const Point,
    layer: u32,
    width: f64,
    /// Grid nodes at its two ends, for joining it to the rest of the net.
    ends: [2]u32,
    /// Grid nodes along the middle of the pair.
    centre: []const u32,
};

fn unit(a: Point, b: Point) Point {
    const d = b.sub(a);
    return .{ .x = d.x / d.len(), .y = d.y / d.len() };
}
fn dot(a: Point, b: Point) f64 {
    return a.x * b.x + a.y * b.y;
}
fn along(p: Point, d: Point, t: f64) Point {
    return .{ .x = p.x + d.x * t, .y = p.y + d.y * t };
}

/// Track that runs beside `path` at distance `off`, to the right of it on screen if `off` is
/// positive. `path` needs two points or more and no sharp bends.
pub fn beside(a: std.mem.Allocator, path: []const Point, off: f64) ![]Point {
    const Line = struct { p: Point, d: Point };
    var lines: std.ArrayList(Line) = .empty;
    var out: std.ArrayList(Point) = .empty;
    for (path[0 .. path.len - 1], path[1..]) |p, q| {
        const d = unit(p, q);
        if (lines.items.len > 0 and dot(lines.getLast().d, d) > 1 - 1e-9) continue;
        const line: Line = .{ .p = along(p, .{ .x = -d.y, .y = d.x }, off), .d = d };
        while (lines.items.len > 0) {
            const last = lines.getLast();
            const cross = last.d.x * d.y - last.d.y * d.x;
            const to = line.p.sub(last.p);
            const corner = along(last.p, last.d, (to.x * d.y - to.y * d.x) / cross);
            // On the inside of two quick bends the piece between them vanishes.
            const before = if (out.items.len > 0) out.getLast() else last.p;
            if (lines.items.len > 1 and dot(corner.sub(before), last.d) <= 0 and @abs(lines.items[lines.items.len - 2].d.x * d.y - lines.items[lines.items.len - 2].d.y * d.x) > 1e-9) {
                _ = lines.pop();
                _ = out.pop();
                continue;
            }
            try out.append(a, corner);
            break;
        } else try out.append(a, line.p);
        if (out.items.len == 0) try out.append(a, line.p);
        try lines.append(a, line);
    }
    const last = lines.getLast();
    const end = path[path.len - 1];
    try out.append(a, along(end, .{ .x = -last.d.y, .y = last.d.x }, off));
    // The loop puts the corners in; the first point is where the first line starts.
    const first = lines.items[0].p;
    if (first.sub(out.items[0]).len() > 1e-9) try out.insert(a, 0, first);
    return out.items;
}

/// Distance between two straight lines that don't cross.
pub fn gap(a: [2]Point, b: [2]Point) f64 {
    var best = std.math.inf(f64);
    for ([_][2]Point{ a, b }, [_][2]Point{ b, a }) |x, y| {
        for (x) |p| best = @min(best, (geom.Shape{ .pts = &y }).distance(p).d);
    }
    return best;
}

test beside {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Two bends one step apart: the inner track has no room for the piece between them.
    const path = [_]Point{ .{ .x = 0, .y = 0 }, .{ .x = 1, .y = 0 }, .{ .x = 1.1, .y = 0.1 }, .{ .x = 1.1, .y = 2 }, .{ .x = 2, .y = 2.9 } };
    for ([_]f64{ 0.2, -0.2 }) |off| {
        const side = try beside(a, &path, off);
        try std.testing.expectApproxEqAbs(off, side[0].y, 1e-9);
        for (side[0 .. side.len - 1], side[1..]) |p, q| {
            // Every piece stays at the same distance from the path, on average and at its middle.
            const mid: Point = .{ .x = (p.x + q.x) / 2, .y = (p.y + q.y) / 2 };
            var d = std.math.inf(f64);
            for (path[0 .. path.len - 1], path[1..]) |r, s| d = @min(d, (geom.Shape{ .pts = &.{ r, s } }).distance(mid).d);
            try std.testing.expectApproxEqAbs(0.2, d, 0.02);
        }
    }
}
