//! Shapes and distances, in mm. As in KiCad, y points down and positive angles turn
//! counter-clockwise on screen.
const std = @import("std");

pub const Point = struct {
    x: f64,
    y: f64,

    pub fn add(a: Point, b: Point) Point {
        return .{ .x = a.x + b.x, .y = a.y + b.y };
    }
    pub fn sub(a: Point, b: Point) Point {
        return .{ .x = a.x - b.x, .y = a.y - b.y };
    }
    pub fn len(a: Point) f64 {
        return @sqrt(a.x * a.x + a.y * a.y);
    }
    pub fn rotate(p: Point, degrees: f64) Point {
        const a = std.math.degreesToRadians(degrees);
        const c = @cos(a);
        const s = @sin(a);
        return .{ .x = p.x * c + p.y * s, .y = p.y * c - p.x * s };
    }
};

pub const Box = struct {
    x0: f64 = std.math.inf(f64),
    y0: f64 = std.math.inf(f64),
    x1: f64 = -std.math.inf(f64),
    y1: f64 = -std.math.inf(f64),

    pub fn include(b: *Box, p: Point, r: f64) void {
        b.x0 = @min(b.x0, p.x - r);
        b.y0 = @min(b.y0, p.y - r);
        b.x1 = @max(b.x1, p.x + r);
        b.y1 = @max(b.y1, p.y + r);
    }
    pub fn with(a: Box, b: Box) Box {
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1) };
    }
    pub fn grown(b: Box, r: f64) Box {
        return .{ .x0 = b.x0 - r, .y0 = b.y0 - r, .x1 = b.x1 + r, .y1 = b.y1 + r };
    }
    pub fn meets(a: Box, b: Box) bool {
        return a.x0 <= b.x1 and b.x0 <= a.x1 and a.y0 <= b.y1 and b.y0 <= a.y1;
    }
    pub fn holds(a: Box, b: Box) bool {
        return a.x0 <= b.x0 and a.y0 <= b.y0 and b.x1 <= a.x1 and b.y1 <= a.y1;
    }
};

pub const Distance = struct {
    d: f64,
    /// The nearest part is a corner or a round end, not a straight side.
    round: bool,
};

/// Points grown by a radius. One point makes a disc, two a track, more a polygon.
pub const Shape = struct {
    pts: []const Point,
    r: f64 = 0,

    pub fn box(s: Shape) Box {
        var b: Box = .{};
        for (s.pts) |p| b.include(p, s.r);
        return b;
    }

    pub fn contains(s: Shape, p: Point) bool {
        return s.distance(p).d <= 1e-9;
    }

    /// Distance from the shape's edge to a straight line, or 0 if they touch.
    pub fn gap(s: Shape, line: [2]Point) f64 {
        var best = @min(s.distance(line[0]).d, s.distance(line[1]).d);
        if (s.pts.len == 1) return @max(0, (Shape{ .pts = &line }).distance(s.pts[0]).d - s.r);
        const sides = if (s.pts.len == 2) 1 else s.pts.len;
        for (0..sides) |i| best = @min(best, between(line, .{ s.pts[i], s.pts[(i + 1) % s.pts.len] }) - s.r);
        return @max(0, best);
    }

    /// Distance from the shape's edge to `p`, or 0 inside.
    pub fn distance(s: Shape, p: Point) Distance {
        if (s.pts.len > 2 and insidePolygon(s.pts, p)) return .{ .d = 0, .round = false };
        var best: Distance = .{ .d = std.math.inf(f64), .round = true };
        if (s.pts.len == 1) best.d = p.sub(s.pts[0]).len();
        const sides = if (s.pts.len == 2) 1 else if (s.pts.len < 2) 0 else s.pts.len;
        for (0..sides) |i| {
            const a = s.pts[i];
            const ab = s.pts[(i + 1) % s.pts.len].sub(a);
            const l2 = ab.x * ab.x + ab.y * ab.y;
            const t = if (l2 == 0) 0 else std.math.clamp(((p.x - a.x) * ab.x + (p.y - a.y) * ab.y) / l2, 0, 1);
            const d = p.sub(.{ .x = a.x + t * ab.x, .y = a.y + t * ab.y }).len();
            if (d < best.d) best = .{ .d = d, .round = t == 0 or t == 1 };
        }
        best.d = @max(0, best.d - s.r);
        return best;
    }
};

pub fn insidePolygon(pts: []const Point, p: Point) bool {
    var in = false;
    var j = pts.len - 1;
    for (pts, 0..) |a, i| {
        const b = pts[j];
        if ((a.y > p.y) != (b.y > p.y) and p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x) in = !in;
        j = i;
    }
    return in;
}

/// An arc through three points, as short straight pieces.
pub fn arcPoints(arena: std.mem.Allocator, a: Point, m: Point, b: Point) ![]const Point {
    const d = 2 * (a.x * (m.y - b.y) + m.x * (b.y - a.y) + b.x * (a.y - m.y));
    if (@abs(d) < 1e-9) return arena.dupe(Point, &.{ a, b });
    const a2 = a.x * a.x + a.y * a.y;
    const m2 = m.x * m.x + m.y * m.y;
    const b2 = b.x * b.x + b.y * b.y;
    const c: Point = .{
        .x = (a2 * (m.y - b.y) + m2 * (b.y - a.y) + b2 * (a.y - m.y)) / d,
        .y = (a2 * (b.x - m.x) + m2 * (a.x - b.x) + b2 * (m.x - a.x)) / d,
    };
    const r = a.sub(c).len();
    const tau = std.math.tau;
    const a0 = std.math.atan2(a.y - c.y, a.x - c.x);
    const to_mid = @mod(std.math.atan2(m.y - c.y, m.x - c.x) - a0, tau);
    var sweep = @mod(std.math.atan2(b.y - c.y, b.x - c.x) - a0, tau);
    if (to_mid > sweep) sweep -= tau;
    const steps: usize = 32;
    const out = try arena.alloc(Point, steps + 1);
    for (out, 0..) |*p, i| {
        const t = a0 + sweep * @as(f64, @floatFromInt(i)) / steps;
        p.* = .{ .x = c.x + r * @cos(t), .y = c.y + r * @sin(t) };
    }
    return out;
}

/// Distance between two straight lines, 0 if they cross.
pub fn between(a: [2]Point, b: [2]Point) f64 {
    const cross = struct {
        fn f(p: Point, q: Point, x: Point) f64 {
            return (q.x - p.x) * (x.y - p.y) - (q.y - p.y) * (x.x - p.x);
        }
    }.f;
    if (cross(a[0], a[1], b[0]) * cross(a[0], a[1], b[1]) < 0 and cross(b[0], b[1], a[0]) * cross(b[0], b[1], a[1]) < 0) return 0;
    var best = std.math.inf(f64);
    for (a) |p| best = @min(best, (Shape{ .pts = &b }).distance(p).d);
    for (b) |p| best = @min(best, (Shape{ .pts = &a }).distance(p).d);
    return best;
}
