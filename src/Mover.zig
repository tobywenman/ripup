//! Small moves of parts that the settings allow to move, to make room for connections that
//! are still missing. This only finds and checks places. Whether a move helps shows when the
//! board is routed again.
const std = @import("std");
const geom = @import("geom.zig");
const sexpr = @import("sexpr.zig");
const Board = @import("Board.zig");
const Config = @import("Config.zig");
const Rules = @import("Rules.zig");
const Resume = @import("Resume.zig");
const Router = @import("Router.zig");
const Point = geom.Point;
const Shape = geom.Shape;
const Mover = @This();

const Part = struct {
    footprint: u32,
    within: f64,
    /// Stay this close to a pin.
    near: ?struct { at: Point, net: u16, within: f64 } = null,
    /// Its pads, and tracks and vias on the board that only this part's pads are joined to.
    /// Those move along.
    items: []const usize,
};
/// A part and where it goes, relative to where it is.
pub const Move = struct { part: usize, by: Point };

arena: std.mem.Allocator,
board: *const Board,
config: *const Config,
parts: []const Part,

pub fn init(arena: std.mem.Allocator, board: *const Board, config: *const Config) !Mover {
    var parts: std.ArrayList(Part) = .empty;
    // Which pieces of copper are joined, over the whole board.
    const group = try arena.alloc(usize, board.items.len);
    try findGroups(arena, board, group);
    for (board.footprints, 0..) |f, i| {
        if (f.locked or f.has_zone) continue;
        const rule = for (config.movable) |m| {
            for (m.parts) |glob| {
                if (Rules.globMatch(glob, f.ref)) break;
            } else continue;
            break m;
        } else continue;
        if (rule.within_mm <= 0) continue;
        var items: std.ArrayList(usize) = .empty;
        const alone = for (board.items, 0..) |x, k| {
            const mine = x.footprint != null and x.footprint.? == i;
            if (mine) {
                try items.append(arena, k);
                continue;
            }
            const joined = for (board.items, 0..) |y, j| {
                if (y.footprint != null and y.footprint.? == i and group[j] == group[k]) break true;
            } else false;
            if (!joined) continue;
            // It would pull away from something that stays.
            if (x.kind == .pad or x.locked) break false;
            try items.append(arena, k);
        } else true;
        if (alone and items.items.len > 0) try parts.append(arena, .{ .footprint = @intCast(i), .within = rule.within_mm, .items = items.items });
        if (rule.near.len > 0) {
            const pin = for (board.items) |x| {
                if (x.kind != .pad or x.part.len + 1 + x.pin.len != rule.near.len) continue;
                if (std.mem.startsWith(u8, rule.near, x.part) and rule.near[x.part.len] == '.' and std.mem.endsWith(u8, rule.near, x.pin)) break x;
            } else return error.UnknownPin;
            if (alone and items.items.len > 0) parts.items[parts.items.len - 1].near = .{ .at = pin.pos, .net = pin.net, .within = rule.near_mm };
        }
    }
    return .{ .arena = arena, .board = board, .config = config, .parts = parts.items };
}

/// Marks the items of all parts that may move, except those on a net in `keep`.
pub fn without(m: Mover, keep: []const bool, gone: []bool) void {
    for (m.parts) |part| for (part.items) |k| {
        gone[k] = !keep[m.board.items[k].net];
    };
}

fn findGroups(arena: std.mem.Allocator, b: *const Board, group: []usize) !void {
    for (group, 0..) |*g, i| g.* = i;
    // Only pieces of the same net can be joined.
    const nets = try arena.alloc(std.ArrayList(usize), b.nets.len);
    @memset(nets, .empty);
    for (b.items, 0..) |x, i| if (x.net != Board.no_net) try nets[x.net].append(arena, i);
    for (nets) |list| for (list.items, 0..) |i, n| for (list.items[0..n]) |j| {
        if (group[i] == group[j] or b.items[i].layers.intersectWith(b.items[j].layers).count() == 0) continue;
        if (!b.items[i].touches(b.items[j])) continue;
        const from = group[i];
        const to = group[j];
        for (list.items) |k| if (group[k] == from) {
            group[k] = to;
        };
    };
}

/// Parts that could help a net at one of these places: those that are in the `way` it would take
/// without them, those with a pad on the net, and those close by. The nearest come first.
pub fn candidates(m: Mover, net: u16, places: []const Point, way: []const Router.Stroke) ![]const usize {
    const near_mm = 2;
    const Found = struct {
        part: usize,
        distance: f64,
        fn order(_: void, a: @This(), b: @This()) bool {
            return a.distance < b.distance;
        }
    };
    var found: std.ArrayList(Found) = .empty;
    var pads: usize = 0;
    for (m.board.items) |x| pads += @intFromBool(x.kind == .pad and x.net == net);
    const few = pads <= 4;
    for (m.parts, 0..) |p, i| {
        var distance = std.math.inf(f64);
        var on_net = false;
        for (p.items) |k| {
            const item = m.board.items[k];
            on_net = on_net or item.net == net;
            for (item.shapes) |shape| for (places) |at| {
                distance = @min(distance, shape.distance(at).d);
            };
        }
        // Negative, so that these come before the others.
        for (p.items) |k| {
            const item = m.board.items[k];
            if (item.net == net) continue;
            const clearance = @max(item.clearance, m.board.classOf(item.net).clearance, m.board.classOf(net).clearance);
            for (item.shapes) |shape| for (way) |x| {
                if (x.layer) |l| if (!item.layers.isSet(l)) continue;
                const d = shape.gap(x.pts) - x.half - clearance;
                if (d < 0) distance = @min(distance, d - 1);
            };
        }
        // Big nets, such as ground, have pads all over the board.
        if (distance < near_mm or (on_net and (few or distance < 2 * near_mm))) try found.append(m.arena, .{ .part = i, .distance = distance });
    }
    std.mem.sort(Found, found.items, {}, Found.order);
    const out = try m.arena.alloc(usize, found.items.len);
    for (found.items, out) |f, *o| o.* = f.part;
    return out;
}

/// Places for a part that keep to the rules, the nearest first. `moved` is how far it is from
/// where it was at first.
pub fn placesFor(m: Mover, part: usize, moved: Point) ![]const Point {
    var out: std.ArrayList(Point) = .empty;
    const p = m.parts[part];
    for ([_]f64{ 0.25, 0.5, 0.75, 1 }) |share| for (0..8) |i| {
        const angle = @as(f64, @floatFromInt(i)) * std.math.pi / 4;
        // Whole hundredths of a mm.
        const by: Point = .{ .x = @round(@cos(angle) * share * p.within * 100) / 100, .y = @round(@sin(angle) * share * p.within * 100) / 100 };
        if (by.len() < 0.01 or moved.add(by).len() > p.within + 0.01) continue;
        if (m.fits(part, by)) try out.append(m.arena, by);
    };
    return out.items;
}

fn fits(m: Mover, part: usize, by: Point) bool {
    const b = m.board;
    const p = m.parts[part];
    const f = b.footprints[p.footprint];
    if (p.near) |n| {
        var best = std.math.inf(f64);
        var same = false;
        for (p.items) |k| same = same or (b.items[k].kind == .pad and b.items[k].net == n.net);
        for (p.items) |k| {
            const x = b.items[k];
            if (x.kind == .pad and (!same or x.net == n.net)) best = @min(best, x.pos.add(by).sub(n.at).len());
        }
        if (best > n.within) return false;
    }
    var buffer: [Board.max_court]Point = undefined;
    const court = shifted(&buffer, f.court, by);
    for (court) |q| if (!Resume.inside(b, q)) return false;
    for (b.footprints, 0..) |o, i| {
        if (i == p.footprint or o.back != f.back or o.court.len == 0) continue;
        if (overlap(court, o.court)) return false;
    }
    for (b.keepouts) |z| if (z.parts and z.layers.isSet(if (f.back) b.layers.len - 1 else 0) and overlap(court, z.outline)) return false;
    for (p.items) |k| {
        const x = b.items[k];
        if (!m.itemFits(p, x, by)) return false;
    }
    return true;
}

/// Tracks still to be made can move out of the way, so only the board itself counts.
fn itemFits(m: Mover, p: Part, x: Board.Item, by: Point) bool {
    const b = m.board;
    const rules = b.rules;
    for (x.shapes) |shape| {
        for (b.edges) |e| if (apart(shape, by, e) < rules.edge_clearance) return false;
        for (b.keepouts) |z| {
            const applies = switch (x.kind) {
                .pad => z.pads,
                .track => z.tracks,
                .via => z.vias,
            };
            if (applies and z.layers.intersectWith(x.layers).count() > 0 and apart(shape, by, .{ .pts = z.outline }) <= 0) return false;
        }
    }
    for (b.items, 0..) |y, i| {
        if (std.mem.indexOfScalar(usize, p.items, i) == null and !m.clear(x, by, y)) return false;
    }
    // Nets that are left alone hang on their copper areas.
    for (m.config.skip_nets) |name| if (std.mem.eql(u8, name, b.nets[x.net].name)) {
        if (x.kind == .track) break;
        const at = if (x.kind == .pad) x.pos else x.shapes[0].pts[0];
        for (b.zones) |z| {
            if (z.net != x.net or z.layers.intersectWith(x.layers).count() == 0 or !geom.insidePolygon(z.outline, at)) continue;
            if (!geom.insidePolygon(z.outline, at.add(by))) return false;
        }
    };
    return true;
}

/// Does a piece of the part, once moved, keep its distance from something that stays?
fn clear(m: Mover, x: Board.Item, by: Point, y: Board.Item) bool {
    const b = m.board;
    const rules = b.rules;
    const clearance = @max(x.clearance, b.classOf(x.net).clearance);
    {
        const other = y.net != x.net or x.net == Board.no_net;
        const need = @max(clearance, y.clearance, b.classOf(y.net).clearance);
        if (x.layers.intersectWith(y.layers).count() > 0) for (x.shapes) |xs| for (y.shapes) |ys| {
            const d = apart(xs, by, ys);
            // Touching other copper of its net would do no harm to that, but may leave the
            // board with a part on top of a track.
            if (d < if (other) need else 0.05) return false;
        };
        if (x.hole) |h| {
            if (other) for (y.shapes) |ys| if (apart(h.shape, by, ys) < rules.hole_clearance) return false;
            if (y.hole) |g| if (apart(h.shape, by, g.shape) < rules.hole_to_hole) return false;
        }
        if (y.hole) |g| {
            if (other) for (x.shapes) |xs| if (apart(xs, by, g.shape) < rules.hole_clearance) return false;
        }
        if (m.config.via_pad_gap_mm) |gap| {
            // The part may also bring along a via of its own.
            if ((y.kind == .via and x.isSurfacePad()) or (x.kind == .via and y.isSurfacePad())) for (x.shapes) |xs| for (y.shapes) |ys| if (apart(xs, by, ys) < gap) return false;
        }
    }
    return true;
}

fn shifted(buffer: []Point, pts: []const Point, by: Point) []const Point {
    for (pts, buffer[0..pts.len]) |p, *o| o.* = p.add(by);
    return buffer[0..pts.len];
}
/// Distance between two shapes, the first moved.
fn apart(x: Shape, by: Point, y: Shape) f64 {
    var best = std.math.inf(f64);
    const sides = if (x.pts.len < 3) 1 else x.pts.len;
    for (0..sides) |i| {
        const line = [2]Point{ x.pts[i].add(by), x.pts[(i + 1) % x.pts.len].add(by) };
        best = @min(best, y.gap(line) - x.r);
    }
    // One may be all inside the other.
    if (x.pts.len > 2 and geom.insidePolygon(x.pts, y.pts[0].sub(by))) return 0;
    return @max(0, best);
}
/// Do two courtyards overlap by more than a hair? They may touch.
fn overlap(a: []const Point, b: []const Point) bool {
    if (a.len < 3) return false;
    var centre: Point = .{ .x = 0, .y = 0 };
    for (a) |p| centre = centre.add(.{ .x = p.x / @as(f64, @floatFromInt(a.len)), .y = p.y / @as(f64, @floatFromInt(a.len)) });
    var small: [Board.max_court]Point = undefined;
    for (a, small[0..a.len]) |p, *o| {
        const d = p.sub(centre);
        const f = @max(0, 1 - 0.002 / @max(d.len(), 0.002));
        o.* = .{ .x = centre.x + d.x * f, .y = centre.y + d.y * f };
    }
    return apart(.{ .pts = small[0..a.len] }, .{ .x = 0, .y = 0 }, .{ .pts = b }) <= 0;
}

/// Would the moved part keep clear of these pieces of copper?
pub fn clearOf(m: Mover, move: Move, others: []const Board.Item) bool {
    for (m.parts[move.part].items) |k| for (others) |y| if (!m.clear(m.board.items[k], move.by, y)) return false;
    return true;
}
/// The space a part takes up, with its own tracks and vias.
pub fn boxOf(m: Mover, part: usize) geom.Box {
    var box: geom.Box = .{};
    for (m.board.footprints[m.parts[part].footprint].court) |p| box.include(p, 0);
    for (m.parts[part].items) |k| box = box.with(m.board.items[k].box());
    return box;
}
/// All copper on the board, with a part moved.
pub fn itemsAfter(m: Mover, arena: std.mem.Allocator, move: Move) ![]Board.Item {
    const items = try arena.dupe(Board.Item, m.board.items);
    for (m.parts[move.part].items) |k| {
        const x = &items[k];
        const shapes = try arena.dupe(Shape, x.shapes);
        for (shapes) |*s| s.pts = try movedPoints(arena, s.pts, move.by);
        x.shapes = shapes;
        x.pos = x.pos.add(move.by);
        if (x.hole) |*h| h.shape.pts = try movedPoints(arena, h.shape.pts, move.by);
    }
    return items;
}
fn movedPoints(arena: std.mem.Allocator, pts: []const Point, by: Point) ![]const Point {
    return shifted(try arena.alloc(Point, pts.len), pts, by);
}

/// The board file with a part moved.
pub fn apply(m: Mover, gpa: std.mem.Allocator, move: Move) ![]u8 {
    const p = m.parts[move.part];
    const b = m.board;
    var places: std.ArrayList(sexpr.Node) = .empty;
    try places.append(m.arena, b.footprints[p.footprint].at);
    for (p.items) |k| {
        const node = b.items[k].node orelse continue;
        for ([_][]const u8{ "at", "start", "mid", "end" }) |name| if (node.child(name)) |c| try places.append(m.arena, c);
    }
    std.mem.sort(sexpr.Node, places.items, {}, struct {
        fn f(_: void, x: sexpr.Node, y: sexpr.Node) bool {
            return x.start < y.start;
        }
    }.f);
    var out: std.Io.Writer.Allocating = .init(gpa);
    var pos: usize = 0;
    for (places.items) |n| {
        // Only the two numbers change. An angle after them stays.
        for ([_]usize{ 1, 2 }, [_]f64{ move.by.x, move.by.y }) |i, d| {
            try out.writer.writeAll(b.source[pos..n.items[i].start]);
            try out.writer.print("{d}", .{@round((try n.num(i) + d) * 1e6) / 1e6});
            pos = n.items[i].end;
        }
    }
    try out.writer.writeAll(b.source[pos..]);
    return out.written();
}
