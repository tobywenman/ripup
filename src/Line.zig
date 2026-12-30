//! Impedance, speed and coupling of tracks, from the charges on their cross-section.
//!
//! The outline of the copper is cut into cells, each with an even charge. The potential of a cell is known in closed form
//! for the places a track can be in, so what is left is a set of linear equations.
const std = @import("std");
const Line = @This();

const eps0 = 8.8541878128e-12;
const c0 = 299792458.0;
/// Cells along the top or bottom of a track, and along a side. They get narrower towards the corners, where the charge gathers.
const wide = 14;
const tall = 6;
const cells = 2 * wide + 2 * tall;

/// Lengths in mm.
pub const Place = struct {
    /// On the surface, with air above. Otherwise the material is the same all round.
    surface: bool,
    er: f64,
    thickness: f64,
    /// To the nearest plane: from the bottom of the copper on the surface, else from its middle. Then to the one on the
    /// other side, if there is one.
    h: f64,
    h2: ?f64 = null,
};
pub const Result = struct {
    ohm: f64,
    /// Speed, in mm per ps.
    speed: f64,
};
pub const Coupling = struct {
    /// Share of the voltage that a long parallel run sends back towards the start.
    back: f64,
    /// ps per mm: what arrives at the far end is this times the length times the slope.
    ahead: f64,
};

pub fn alone(p: Place, width: f64) Result {
    const strips = [_]Strip{.{ .x = 0, .w = width }};
    const c = capacitance(1, p, strips);
    var air = p;
    air.er = 1;
    const c1 = capacitance(1, air, strips);
    return .{ .ohm = 1 / (c0 * @sqrt(c[0][0] * c1[0][0])), .speed = c0 * @sqrt(c1[0][0] / c[0][0]) * 1e-9 };
}

/// Between two tracks whose centre lines are `apart`.
pub fn coupling(p: Place, w1: f64, w2: f64, apart: f64) Coupling {
    const strips = [_]Strip{ .{ .x = 0, .w = w1 }, .{ .x = @max(apart, (w1 + w2) / 2 + 0.002), .w = w2 } };
    const c = capacitance(2, p, strips);
    var air = p;
    air.er = 1;
    const c1 = capacitance(2, air, strips);
    // The inductance matrix is the inverse of the capacitance in air.
    const lm = -c1[0][1] / @sqrt(c1[0][0] * c1[1][1]);
    const cm = -c[0][1] / @sqrt(c[0][0] * c[1][1]);
    return .{ .back = (lm + cm) / 4, .ahead = (cm - lm) / 2 / alone(p, w1).speed };
}

const Strip = struct { x: f64, w: f64 };
/// Middle and half length. `y` is the height above the lower plane.
const Cell = struct { x: f64, y: f64, half: f64, upright: bool };

fn cut(p: Place, s: Strip) [cells]Cell {
    var out: [cells]Cell = undefined;
    const t = @max(p.thickness, 1e-4 * s.w);
    const y0 = if (p.surface) p.h else p.h - t / 2;
    for (0..wide) |k| {
        const x, const half = part(k, wide, s.w);
        out[2 * k] = .{ .x = s.x + x, .y = y0, .half = half, .upright = false };
        out[2 * k + 1] = .{ .x = s.x + x, .y = y0 + t, .half = half, .upright = false };
    }
    for (0..tall) |k| {
        const y, const half = part(k, tall, t);
        out[2 * (wide + k)] = .{ .x = s.x - s.w / 2, .y = y0 + t / 2 + y, .half = half, .upright = true };
        out[2 * (wide + k) + 1] = .{ .x = s.x + s.w / 2, .y = y0 + t / 2 + y, .half = half, .upright = true };
    }
    return out;
}
/// Middle and half length of a cell, from the middle of a side.
fn part(k: usize, n: usize, len: f64) struct { f64, f64 } {
    const step = std.math.pi / @as(f64, @floatFromInt(n));
    const a = -@cos(step * @as(f64, @floatFromInt(k))) * len / 2;
    const b = -@cos(step * @as(f64, @floatFromInt(k + 1))) * len / 2;
    return .{ (a + b) / 2, (b - a) / 2 };
}

/// Capacitance matrix in F/m.
fn capacitance(comptime n: usize, p: Place, strips: [n]Strip) [n][n]f64 {
    const size = n * cells;
    var list: [size]Cell = undefined;
    for (strips, 0..) |s, i| list[i * cells ..][0..cells].* = cut(p, s);
    var m: [size][size + n]f64 = undefined;
    for (&m, list, 0..) |*row, a, i| {
        for (row[0..size], list) |*v, b| v.* = potential(p, a, b) / (2.0 * std.math.pi * eps0);
        for (row[size..], 0..) |*v, k| v.* = if (i / cells == k) 1 else 0;
    }
    for (0..size) |i| {
        var best = i;
        for (i + 1..size) |j| if (@abs(m[j][i]) > @abs(m[best][i])) {
            best = j;
        };
        std.mem.swap([size + n]f64, &m[i], &m[best]);
        for (i + 1..size) |j| {
            const f = m[j][i] / m[i][i];
            for (m[j][i..], m[i][i..]) |*x, y| x.* -= f * y;
        }
    }
    var out: [n][n]f64 = @splat(@splat(0));
    for (0..n) |k| {
        var q: [size]f64 = undefined;
        var i: usize = size;
        while (i > 0) {
            i -= 1;
            var v = m[i][size + k];
            for (m[i][i + 1 .. size], q[i + 1 ..]) |x, y| v -= x * y;
            q[i] = v / m[i][i];
            out[i / cells][k] += q[i];
        }
    }
    return out;
}

/// Potential in the middle of `a` from a charge of 1 spread over `b`, times 2 pi eps0.
fn potential(p: Place, a: Cell, b: Cell) f64 {
    const dx = a.x - b.x;
    const own = -logMean(dx, a.y - b.y, b);
    if (p.surface) {
        // Mirrored at the surface, and again and again at the plane and the surface.
        const k = (p.er - 1) / (p.er + 1);
        const up = a.y + b.y - 2 * p.h;
        var sum = own + k * logMean(dx, up, b);
        var f = 1 - k * k;
        var n: f64 = 1;
        while (n < 200 and @abs(f) > 1e-7) : (n += 1) {
            sum += f * logMean(dx, up + 2 * n * p.h, b);
            f *= -k;
        }
        return sum;
    }
    const h2 = p.h2 orelse return (own + logMean(dx, a.y + b.y, b)) / p.er;
    // Between two planes. The part near the charge is taken exactly, the rest changes slowly over a cell.
    const w = std.math.pi / (p.h + h2);
    const r = @max(@sqrt(dx * dx + (a.y - b.y) * (a.y - b.y)), 1e-5);
    const x = @min(w * @abs(dx), 300);
    const top = std.math.cosh(x) - @cos(w * (a.y + b.y));
    const bottom = if (w * r < 1e-3) w * w * r * r / 2 else std.math.cosh(x) - @cos(w * (a.y - b.y));
    return (own + 0.5 * @log(top / bottom) + @log(r)) / p.er;
}
/// Mean of ln(distance) from a point to the cell `b`, or to its mirror image. The middle of that is `x`, `y` away.
fn logMean(x: f64, y: f64, b: Cell) f64 {
    const u = if (b.upright) y else x;
    const v = if (b.upright) x else y;
    const f = struct {
        fn f(t: f64, c: f64) f64 {
            const r2 = t * t + c * c;
            if (r2 == 0) return 0;
            return t * (0.5 * @log(r2) - 1) + if (c == 0) 0 else c * std.math.atan(t / c);
        }
    }.f;
    return (f(u + b.half, v) - f(u - b.half, v)) / (2 * b.half);
}
