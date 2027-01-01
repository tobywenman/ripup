//! Takes over the tracks and vias of an earlier result, as far as they still fit the board.
const std = @import("std");
const geom = @import("geom.zig");
const Board = @import("Board.zig");
const Space = @import("Space.zig");
const Router = @import("Router.zig");
const Nearby = @import("Nearby.zig");
const Point = geom.Point;
const Shape = geom.Shape;
const Stroke = Router.Stroke;
const Resume = @This();

/// What is left of a net's old tracks and vias.
pub const Route = struct {
    strokes: []const Stroke = &.{},
    /// A node on each piece of copper that is cut off from the first.
    gaps: []const u32 = &.{},
    state: State = .none,
};
pub const State = enum {
    /// Not a net to route, or it has a pour. The links between a pour's islands are made anew.
    none,
    /// Had no tracks before.
    new,
    /// Everything is there and fits.
    kept,
    /// Doesn't reach all pads: it was not finished before, or a pad has moved.
    unfinished,
    /// Some of its tracks no longer fit.
    dropped,
};

/// Per net of the new board.
routes: []const Route,

pub fn count(r: Resume, state: State) usize {
    var n: usize = 0;
    for (r.routes) |x| n += @intFromBool(x.state == state);
    return n;
}

pub fn find(arena: std.mem.Allocator, s: *const Space, before: *const Board) !Resume {
    const b = s.board;
    var ids: std.StringHashMapUnmanaged(u16) = .empty;
    for (b.nets, 0..) |n, i| try ids.put(arena, n.name, @intCast(i));
    const layer_of = try arena.alloc(?u32, before.layers.len);
    for (before.layers, layer_of) |x, *out| out.* = for (b.layers, 0..) |y, i| {
        if (std.mem.eql(u8, x.name, y.name)) break @intCast(i);
    } else null;

    const strokes = try arena.alloc(std.ArrayList(Stroke), b.nets.len);
    const lost = try arena.alloc(bool, b.nets.len);
    @memset(strokes, .empty);
    @memset(lost, false);
    const check: Check = try .init(arena, s);
    // The tracks and vias that the new board has already.
    const there = try arena.alloc(std.ArrayList(Board.Item), b.nets.len);
    @memset(there, .empty);
    for (b.items) |item| if (item.kind != .pad and item.net != Board.no_net and !s.skip[item.net]) try there[item.net].append(arena, item);
    for (before.items) |item| if (item.kind != .pad) {
        const net = ids.get(before.nets[item.net].name) orelse continue;
        if (net == Board.no_net or s.skip[net]) continue;
        for (item.shapes) |shape| {
            const stroke: Stroke = if (item.kind == .via)
                .{ .pts = .{ shape.pts[0], shape.pts[0] }, .half = shape.r, .drill_r = item.hole.?.shape.r, .layer = null }
            else
                .{ .pts = .{ shape.pts[0], shape.pts[1] }, .half = shape.r, .layer = layer_of[item.layers.findFirstSet() orelse continue] orelse {
                    lost[net] = true;
                    continue;
                } };
            if (isThere(there[net].items, stroke)) continue;
            if (check.fits(net, stroke)) try strokes[net].append(arena, stroke) else lost[net] = true;
        }
    };

    const routes = try arena.alloc(Route, b.nets.len);
    @memset(routes, .{});
    var near = try Nearby.init(arena, s);
    for (routes, 0..) |*route, i| {
        const net: u16 = @intCast(i);
        if (s.skip[net] or s.terminals[net].len < 2) continue;
        for (s.pours) |p| {
            if (p.net == net) break;
        } else {
            const had = strokes[net].items.len > 0 or lost[net];
            // The rules may have changed since.
            for (strokes[net].items) |x| if (near.clash(net, 0, x) != null) {
                lost[net] = true;
                strokes[net].clearRetainingCapacity();
                break;
            };
            route.gaps = try connect(arena, s, net, &strokes[net]);
            route.strokes = strokes[net].items;
            route.state = if (route.gaps.len == 0) .kept else if (!had) .new else if (lost[net]) .dropped else .unfinished;
            try near.add(net, route.strokes);
        }
    }
    return .{ .routes = routes };
}

fn boxOf(item: Board.Item) geom.Box {
    var box: geom.Box = .{};
    for (item.shapes) |shape| for (shape.pts) |p| box.include(p, shape.r);
    if (item.hole) |h| for (h.shape.pts) |p| box.include(p, h.shape.r);
    return box;
}
/// Is this track or via already on the new board?
fn isThere(items: []const Board.Item, x: Stroke) bool {
    const near = struct {
        fn f(p: Point, q: Point) bool {
            return @abs(p.x - q.x) < 1e-5 and @abs(p.y - q.y) < 1e-5;
        }
    }.f;
    for (items) |item| {
        if ((item.kind == .via) != (x.layer == null)) continue;
        if (x.layer) |l| if (!item.layers.isSet(l)) continue;
        for (item.shapes) |shape| {
            const p = shape.pts[0];
            const q = shape.pts[shape.pts.len - 1];
            if ((near(p, x.pts[0]) and near(q, x.pts[1])) or (near(p, x.pts[1]) and near(q, x.pts[0]))) return true;
        }
    }
    return false;
}

pub const Check = struct {
    s: *const Space,
    boxes: []geom.Box,
    /// Which items each strip of the board has, from left to right. Wide ones are in several.
    strips: []std.ArrayList(u32),
    left: f64,

    const strip_mm = 1;

    pub fn init(arena: std.mem.Allocator, s: *const Space) !Check {
        const items = s.board.items;
        var c: Check = .{ .s = s, .boxes = try arena.alloc(geom.Box, items.len), .strips = &.{}, .left = std.math.inf(f64) };
        var right = -std.math.inf(f64);
        for (items, c.boxes) |item, *box| {
            box.* = boxOf(item);
            c.left = @min(c.left, box.x0);
            right = @max(right, box.x1);
        }
        if (items.len == 0) return c;
        c.strips = try arena.alloc(std.ArrayList(u32), @as(usize, @intFromFloat((right - c.left) / strip_mm)) + 1);
        @memset(c.strips, .empty);
        // An item without any shape has an empty box, with its left end past the right one.
        for (c.boxes, 0..) |box, i| if (box.x0 <= box.x1) for (c.strips[c.strip(box.x0) .. c.strip(box.x1) + 1]) |*list| try list.append(arena, @intCast(i));
        return c;
    }
    fn strip(c: Check, x: f64) usize {
        return @intFromFloat(std.math.clamp((x - c.left) / strip_mm, 0, @as(f64, @floatFromInt(c.strips.len - 1))));
    }

    /// Does it keep to the rules, as far as the board itself goes? The same rules as when the
    /// grid is set up, but exact.
    pub fn fits(c: Check, net: u16, x: Stroke) bool {
        const s = c.s;
        const b = s.board;
        const rules = b.rules;
        const kind = Nearby.kindOf(s, net, x);
        const class = b.nets[net].class;
        if (x.layer) |l| {
            if (!s.routable[l]) return false;
            for (x.pts) |p| if (!s.mayRunAt(net, l, p, 2 * s.grid)) return false;
            if (x.half < s.width(net, .narrow) / 2 - 1e-6) return false;
            if (x.half < s.width(net, .full) / 2 - 1e-6) for (x.pts) |p| if (!c.nearPads(net, p, s.narrow_within[class])) return false;
        } else {
            const least = s.viaKind(net, .narrow);
            if (x.half < least.r - 1e-6 or x.drill_r < least.drill_r - 1e-6) return false;
        }
        for (b.edges) |e| if (e.gap(x.pts) < x.half + rules.edge_clearance - 1e-5) return false;
        if (!inside(b, x.pts[0])) return false;
        for (b.keepouts) |z| {
            if (!(if (x.layer == null) z.vias else z.tracks)) continue;
            if (x.layer) |l| if (!z.layers.isSet(l)) continue;
            if ((Shape{ .pts = z.outline }).gap(x.pts) < x.half - 1e-5) return false;
        }
        const reach = x.half + 2;
        const x0 = @min(x.pts[0].x, x.pts[1].x) - reach;
        const x1 = @max(x.pts[0].x, x.pts[1].x) + reach;
        const y0 = @min(x.pts[0].y, x.pts[1].y) - reach;
        const y1 = @max(x.pts[0].y, x.pts[1].y) + reach;
        if (c.strips.len > 0) for (c.strips[c.strip(x0) .. c.strip(x1) + 1]) |list| for (list.items) |i| {
            const item = b.items[i];
            const box = c.boxes[i];
            if (box.x0 > x1 or box.x1 < x0 or box.y0 > y1 or box.y1 < y0) continue;
            if (item.net != net and (x.layer == null or item.layers.isSet(x.layer.?))) {
                const need = s.reachFrom(kind, 0, @max(item.clearance, b.classOf(item.net).clearance), 0);
                for (item.shapes) |shape| if (shape.gap(x.pts) < need - 1e-5) return false;
            }
            if (x.layer == null and item.isSurfacePad()) if (s.config.via_pad_gap_mm) |gap| {
                for (item.shapes) |shape| if (shape.gap(x.pts) < x.half + gap - 1e-5) return false;
            };
            if (item.hole) |hole| {
                const d = hole.shape.gap(x.pts);
                if ((item.net != net or !hole.plated) and d < x.half + rules.hole_clearance - 1e-5) return false;
                if (x.layer == null and d < x.drill_r + rules.hole_to_hole - 1e-5) return false;
            }
        };
        return true;
    }
    fn nearPads(c: Check, net: u16, p: Point, limit: f64) bool {
        if (limit == std.math.inf(f64)) return true;
        // The router checks the steps from one grid point to the next.
        const most = limit + 2 * c.s.grid;
        for (c.s.pads[net]) |b| {
            const x = @max(b.x0 - p.x, p.x - b.x1, 0);
            const y = @max(b.y0 - p.y, p.y - b.y1, 0);
            if (x * x + y * y < most * most) return true;
        }
        return false;
    }
};
pub fn inside(b: *const Board, p: Point) bool {
    const y = p.y + 1e-7;
    var in = false;
    for (b.edges) |e| {
        const u = e.pts[0];
        const v = e.pts[1];
        if ((u.y > y) != (v.y > y) and u.x + (v.x - u.x) * (y - u.y) / (v.y - u.y) > p.x) in = !in;
    }
    return in;
}

/// Drops tracks that lead nowhere, and finds what the rest doesn't connect.
fn connect(arena: std.mem.Allocator, s: *const Space, net: u16, strokes: *std.ArrayList(Stroke)) ![]const u32 {
    const terms = s.terminals[net];
    var again = true;
    while (again) {
        again = false;
        var i: usize = 0;
        next: while (i < strokes.items.len) {
            const x = strokes.items[i];
            var held = [2]bool{ false, false };
            if (x.layer == null) {
                var n: usize = 0;
                for (terms) |t| for (t.items) |item| {
                    n += @intFromBool(touchesItem(x, item));
                };
                for (strokes.items, 0..) |y, j| n += @intFromBool(i != j and meets(x, y));
                held = @splat(n > 1);
            } else for (x.pts, &held) |p, *h| {
                const end: Stroke = .{ .pts = .{ p, p }, .half = x.half, .layer = x.layer };
                for (terms) |t| for (t.items) |item| {
                    h.* = h.* or touchesItem(end, item);
                };
                for (strokes.items, 0..) |y, j| h.* = h.* or (i != j and meets(end, y));
            }
            if (held[0] and held[1]) {
                i += 1;
                continue :next;
            }
            again = true;
            // Others may join a track before its loose end.
            if (x.layer != null) if (upTo(s, net, strokes.items, i, held)) |pts| {
                strokes.items[i].pts = pts;
                continue :next;
            };
            _ = strokes.orderedRemove(i);
        }
    }
    // Group the pieces of copper that touch.
    const group = try arena.alloc(usize, terms.len + strokes.items.len);
    for (group, 0..) |*g, i| g.* = i;
    for (strokes.items, terms.len..) |x, i| {
        for (terms, 0..) |t, k| for (t.items) |item| if (touchesItem(x, item)) join(group, i, k);
        for (strokes.items[0 .. i - terms.len], terms.len..) |y, j| if (meets(x, y)) join(group, i, j);
    }
    var gaps: std.ArrayList(u32) = .empty;
    for (terms, 0..) |t, i| {
        for (group[0..i]) |g| {
            if (g == group[i]) break;
        } else if (i > 0) try gaps.append(arena, t.nodes[0]);
    }
    return gaps.items;
}
/// The part of a track between the places where something joins it. Null if there is just one,
/// or none.
fn upTo(s: *const Space, net: u16, strokes: []const Stroke, i: usize, held: [2]bool) ?[2]Point {
    const x = strokes[i];
    const d = x.pts[1].sub(x.pts[0]);
    const len = d.len();
    if (len < 1e-6) return null;
    var from: f64 = if (held[0]) 0 else 1;
    var to: f64 = if (held[1]) 1 else 0;
    const see = struct {
        fn f(y: Stroke, way: Point, p: Point, a: *f64, b: *f64) void {
            if ((Shape{ .pts = &y.pts }).distance(p).d >= y.half) return;
            const v = p.sub(y.pts[0]);
            const t = std.math.clamp((v.x * way.x + v.y * way.y) / (way.x * way.x + way.y * way.y), 0, 1);
            a.* = @min(a.*, t);
            b.* = @max(b.*, t);
        }
    }.f;
    for (strokes, 0..) |y, j| if (i != j and (y.layer == null or y.layer.? == x.layer.?)) for (y.pts) |p| see(x, d, p, &from, &to);
    for (s.terminals[net]) |t| for (t.items) |item| if (item.kind != .pad and item.layers.isSet(x.layer.?)) for (item.shapes) |shape| for (shape.pts) |p| see(x, d, p, &from, &to);
    if ((to - from) * len < 1e-3 or (from * len < 1e-3 and (1 - to) * len < 1e-3)) return null;
    return .{ .{ .x = x.pts[0].x + from * d.x, .y = x.pts[0].y + from * d.y }, .{ .x = x.pts[0].x + to * d.x, .y = x.pts[0].y + to * d.y } };
}
fn join(group: []usize, a: usize, b: usize) void {
    const from = group[a];
    const to = group[b];
    for (group) |*g| if (g.* == from) {
        g.* = to;
    };
}
/// As KiCad sees it: the end of one lies on the other.
fn meets(x: Stroke, y: Stroke) bool {
    if (x.layer != null and y.layer != null and x.layer.? != y.layer.?) return false;
    for (x.pts) |p| if ((Shape{ .pts = &y.pts }).distance(p).d < y.half) return true;
    for (y.pts) |p| if ((Shape{ .pts = &x.pts }).distance(p).d < x.half) return true;
    return false;
}
fn touchesItem(x: Stroke, item: Board.Item) bool {
    if (x.layer) |l| if (!item.layers.isSet(l)) return false;
    for (item.shapes) |shape| {
        for (x.pts) |p| if (shape.distance(p).d < 1e-5) return true;
        if (item.kind != .pad) for (shape.pts) |p| if ((Shape{ .pts = &x.pts }).distance(p).d < x.half) return true;
    }
    return false;
}
