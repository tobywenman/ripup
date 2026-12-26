//! Closes an open connection where others are in the way. First a way straight through the
//! other nets' tracks, at a price. Then, at each place where it goes through one, a small box
//! is cleared and all nets in it are routed together again. Outside the boxes nothing changes.
const std = @import("std");
const geom = @import("geom.zig");
const Board = @import("Board.zig");
const Config = @import("Config.zig");
const Router = @import("Router.zig");
const Space = @import("Space.zig");
const Point = geom.Point;
const Box = geom.Box;
const Item = Board.Item;
const Untangle = @This();

/// Room round the net's copper for its way.
const margin_mm = 4;
/// Between the edge of a box and where tracks are cut off, for the new ones to join the old.
const rim_mm = 0.5;
const most_boxes = 40;
/// For going through other nets. A low one finds short ways, a high one ways through few nets.
const prices = [_]f32{ 3, 12, 6, 24, 1.5 };
const most_nets = 60;

gpa: std.mem.Allocator,
/// Holds everything until the end.
a: std.mem.Allocator,
/// The board without new tracks.
board: *const Board,
config: Config,
shift: Point,
/// Per net: its new tracks can't change, as it is left alone, has a pour or is half of a pair.
fixed: []const bool,
stop: ?Router.Stop,
seed: u64,
/// All new tracks and vias. Those without a `node` were made here.
tracks: std.ArrayList(Item) = .empty,
/// Where a box couldn't be solved, for the next way to stay clear of.
bad: std.ArrayList(Point) = .empty,
boxes_done: usize = 0,
/// Per net: may lose its place to the net, if there is no room for both. None if null.
yields: ?[]const bool = null,
/// The nets that did.
opened: std.ArrayList(Opened) = .empty,

pub const Opened = struct { net: u16, at: Point, more: usize = 0 };
/// More than this is seldom made up for.
const most_opened = 3;

/// Returns all new tracks if the net has fewer open ends than before, and no other has more.
/// With `yields`, others may have more, but not in all.
pub fn solve(u: *Untangle, net: u16, tracks: []const Item, tries: usize) !?[]const Item {
    const before = try openEnds(u.gpa, u.board, net, tracks);
    for (0..tries) |i| {
        u.tracks.clearRetainingCapacity();
        try u.tracks.appendSlice(u.a, tracks);
        u.boxes_done = 0;
        u.opened.clearRetainingCapacity();
        if (!try u.wayThrough(net, prices[(u.seed + i) % prices.len])) return null;
        const settled = try u.settle(net);
        try u.trim();
        if (settled) {
            const now = try openEnds(u.gpa, u.board, net, u.tracks.items);
            var more: usize = 0;
            for (u.opened.items) |*x| {
                try u.closeAgain(x.net, tracks, tries);
                x.more = try openEnds(u.gpa, u.board, x.net, u.tracks.items) -| try openEnds(u.gpa, u.board, x.net, tracks);
                more += x.more;
            }
            if (now < before and now + more <= before and try u.allFits()) return u.tracks.items;
        }
        if (u.stop) |s| if (s.cleanup()) return null;
    }
    return null;
}

/// Makes room for a net that just lost its place, if it can be done without opening others.
fn closeAgain(u: *Untangle, net: u16, before: []const Item, tries: usize) !void {
    const yields = u.yields;
    u.yields = null;
    defer u.yields = yields;
    const least = try openEnds(u.gpa, u.board, net, before);
    for (0..tries) |i| {
        const open = try openEnds(u.gpa, u.board, net, u.tracks.items);
        if (open <= least) return;
        const old = try u.a.dupe(Item, u.tracks.items);
        u.boxes_done = 0;
        if (try u.wayThrough(net, prices[(u.seed + i) % prices.len]) and try u.settle(net)) {
            try u.trim();
            if (try openEnds(u.gpa, u.board, net, u.tracks.items) < open) continue;
        }
        u.tracks.clearRetainingCapacity();
        try u.tracks.appendSlice(u.a, old);
        if (u.stop) |s| if (s.cleanup()) return;
    }
}

/// Shortens or drops what leads nowhere: tracks that were cut off, but joined further back.
fn trim(u: *Untangle) !void {
    var again = true;
    while (again) {
        again = false;
        var i: usize = 0;
        next: while (i < u.tracks.items.len) : (i += 1) {
            const x = u.tracks.items[i];
            const loose = for (u.opened.items) |o| {
                if (o.net == x.net) break true;
            } else false;
            if (loose and x.kind == .via and !u.isUsed(i)) {
                again = true;
                _ = u.tracks.orderedRemove(i);
                break;
            }
            if ((x.node != null and !loose) or x.kind != .track) continue;
            const ends = x.shapes[0].pts;
            const half = x.shapes[0].r;
            const d = ends[1].sub(ends[0]);
            const l2 = d.x * d.x + d.y * d.y;
            if (l2 < 1e-12) continue;
            const box = x.box();
            var held = [2]bool{ false, false };
            var from: f64 = 1;
            var to: f64 = 0;
            for ([_][]const Item{ u.board.items, u.tracks.items }, 0..) |list, k| for (list, 0..) |y, j| {
                if (y.net != x.net or (k == 1 and j == i) or !box.meets(y.box()) or x.layers.intersectWith(y.layers).count() == 0) continue;
                // Leave tracks on pads alone.
                if (y.kind == .pad and x.joins(y) and !loose) continue :next;
                if (loose and y.kind == .pad) {
                    for (y.shapes) |shape| for (ends, &held) |p, *h| {
                        h.* = h.* or shape.distance(p).d < 1e-5;
                    };
                    continue;
                }
                for (y.shapes) |shape| {
                    for (ends, &held) |p, *h| h.* = h.* or (geom.Shape{ .pts = shape.pts }).distance(p).d < shape.r - 1e-6;
                    for ([_]Point{ shape.pts[0], shape.pts[shape.pts.len - 1] }) |p| {
                        if ((geom.Shape{ .pts = ends }).distance(p).d >= half - 1e-6) continue;
                        const v = p.sub(ends[0]);
                        const t = std.math.clamp((v.x * d.x + v.y * d.y) / l2, 0, 1);
                        from = @min(from, t);
                        to = @max(to, t);
                    }
                }
            };
            if (held[0]) from = 0;
            if (held[1]) to = 1;
            const len = @sqrt(l2);
            if (from * len < 1e-3 and (1 - to) * len < 1e-3) continue;
            again = true;
            if ((to - from) * len < 1e-3) {
                _ = u.tracks.orderedRemove(i);
                break;
            }
            const pts = try u.a.dupe(Point, &.{ .{ .x = ends[0].x + from * d.x, .y = ends[0].y + from * d.y }, .{ .x = ends[0].x + to * d.x, .y = ends[0].y + to * d.y } });
            u.tracks.items[i].shapes = try u.a.dupe(geom.Shape, &.{.{ .pts = pts, .r = half }});
            u.tracks.items[i].node = null;
        }
    }
}

/// Does a via join two things?
fn isUsed(u: *Untangle, i: usize) bool {
    const x = u.tracks.items[i];
    var n: usize = 0;
    for ([_][]const Item{ u.board.items, u.tracks.items }, 0..) |list, k| for (list, 0..) |y, j| {
        if (y.net == x.net and !(k == 1 and j == i) and x.box().meets(y.box()) and x.joins(y)) n += 1;
    };
    return n > 1;
}
/// Takes away the tracks of another net that are in the way of this one.
fn giveWay(u: *Untangle, net: u16, at: Point) !bool {
    const yields = u.yields orelse return false;
    const other = u.inTheWay(net) orelse return false;
    if (u.fixed[other] or !yields[other]) return false;
    for (u.opened.items) |x| {
        if (x.net == other) break;
    } else {
        if (u.opened.items.len == most_opened) return false;
        try u.opened.append(u.a, .{ .net = other, .at = at });
    }
    var i: usize = 0;
    next: while (i < u.tracks.items.len) {
        const y = u.tracks.items[i];
        if (y.net == other) {
            const box = y.box().grown(1);
            for (u.tracks.items) |x| if (x.net == net and x.node == null and box.meets(x.box()) and u.tooClose(x, y)) {
                _ = u.tracks.orderedRemove(i);
                continue :next;
            };
        }
        i += 1;
    }
    return true;
}
/// The net that `clash` finds.
fn inTheWay(u: *Untangle, net: u16) ?u16 {
    for (u.tracks.items) |x| if (x.net == net and x.node == null) {
        const box = x.box().grown(1);
        for (u.tracks.items) |y| if (y.net != net and box.meets(y.box()) and u.tooClose(x, y)) return y.net;
    };
    return null;
}

/// Pieces of a net with pads, less one.
pub fn openEnds(gpa: std.mem.Allocator, board: *const Board, net: u16, tracks: []const Item) !usize {
    var temp: std.heap.ArenaAllocator = .init(gpa);
    defer temp.deinit();
    const a = temp.allocator();
    var mine: std.ArrayList(Item) = .empty;
    for (board.items) |x| if (x.net == net and x.shapes.len > 0) try mine.append(a, x);
    const fixed = mine.items.len;
    for (tracks) |x| if (x.net == net) try mine.append(a, x);
    const group = try a.alloc(usize, mine.items.len);
    const boxes = try a.alloc(Box, mine.items.len);
    for (group, boxes, mine.items, 0..) |*g, *b, x, i| {
        g.* = i;
        b.* = x.box().grown(1e-3);
    }
    for (mine.items, 0..) |x, i| for (mine.items[0..i], 0..) |y, j| {
        if (group[i] == group[j] or !boxes[i].meets(boxes[j]) or x.layers.intersectWith(y.layers).count() == 0 or !(if (i < fixed and j < fixed) x.touches(y) else x.joins(y))) continue;
        const from = group[i];
        for (group) |*g| if (g.* == from) {
            g.* = group[j];
        };
    };
    const pads = try a.alloc(bool, mine.items.len);
    @memset(pads, false);
    for (mine.items, group) |x, g| if (x.kind == .pad) {
        pads[g] = true;
    };
    return std.mem.countScalar(bool, pads, true) -| 1;
}

/// Adds tracks for what the net misses, through other nets if need be.
fn wayThrough(u: *Untangle, net: u16, price: f32) !bool {
    var temp: std.heap.ArenaAllocator = .init(u.gpa);
    defer temp.deinit();
    const a = temp.allocator();
    var window: Box = .{};
    for ([_][]const Item{ u.board.items, u.tracks.items }) |list| for (list) |x| if (x.net == net) {
        window = window.with(x.box());
    };
    window = window.grown(margin_mm);
    var items: std.ArrayList(Item) = .empty;
    var soft: std.ArrayList(Item) = .empty;
    for (u.board.items) |x| if (window.grown(1).meets(x.box())) try items.append(a, x);
    for (u.tracks.items) |x| if (window.grown(1).meets(x.box())) try (if (x.net == net or u.fixed[x.net]) &items else &soft).append(a, x);
    var board = u.board.*;
    board.items = items.items;
    var s: Space = try .initWindow(a, &board, &u.config, &.{net}, window, u.shift);
    defer s.deinit();
    const r: *Router = try .init(u.gpa, a, &s, u.seed, 1);
    defer r.deinit();
    r.strict = false;
    r.quick = true;
    r.clash_cost = price;
    for (soft.items) |x| r.crowd(x, 1);
    // What didn't work before had better not be tried again.
    for (u.bad.items) |p| r.crowd(.{ .net = net, .layers = .full, .shapes = &.{.{ .pts = &.{p}, .r = 0.4 }}, .kind = .via }, 3);
    try r.routeOne(net);
    var strokes: std.ArrayList(Router.Stroke) = .empty;
    defer strokes.deinit(u.gpa);
    try r.strokesOf(net, &strokes);
    try u.add(&s, r, net, strokes.items);
    return strokes.items.len > 0;
}

fn add(u: *Untangle, s: *const Space, r: *Router, net: u16, strokes: []const Router.Stroke) !void {
    for (strokes) |x| try u.tracks.append(u.a, try itemOf(u.a, u.board, net, x));
    // Pads that no grid point lies in are joined by a short extra piece.
    for (try r.endsOf(net)) |node| if (s.stubs.get(node)) |to|
        try u.tracks.append(u.a, try itemOf(u.a, u.board, net, .{ .pts = .{ s.point(node), to }, .half = s.width(net, .narrow) / 2, .layer = node / s.area }));
}
fn itemOf(a: std.mem.Allocator, b: *const Board, net: u16, x: Router.Stroke) !Item {
    const pts = try a.dupe(Point, x.pts[0..if (x.layer == null) 1 else 2]);
    var layers: Board.LayerSet = .empty;
    if (x.layer) |l| layers.set(l) else for (0..b.layers.len) |l| layers.set(l);
    return .{
        .net = net,
        .layers = layers,
        .shapes = try a.dupe(geom.Shape, &.{.{ .pts = pts, .r = x.half }}),
        .hole = if (x.layer == null) .{ .shape = .{ .pts = pts, .r = x.drill_r }, .plated = true } else null,
        .kind = if (x.layer == null) .via else .track,
    };
}

/// Solves one box after the other until nothing clashes.
fn settle(u: *Untangle, net: u16) !bool {
    while (try u.clash(net)) |at| {
        if (u.boxes_done >= most_boxes) return false;
        if (u.stop) |s| if (s.cleanup()) return false;
        const ok = for ([_]f64{ 1.5, 2.5, 4 }) |half| {
            u.boxes_done += 1;
            if (try u.redo(at, half)) break true;
        } else false;
        if (!ok) {
            if (try u.giveWay(net, at)) continue;
            try u.bad.append(u.a, at);
            return false;
        }
    }
    return true;
}

/// A place where the net's new tracks are too close to another net's.
fn clash(u: *Untangle, net: u16) !?Point {
    for (u.tracks.items) |x| if (x.net == net and x.node == null) {
        const box = x.box().grown(1);
        for (u.tracks.items) |y| if (y.net != net and box.meets(y.box()) and u.tooClose(x, y))
            return nearest(x.shapes[0].pts, y.shapes[0].pts);
    };
    return null;
}
/// Does everything that was made here keep to the rules? Exact, unlike the grid.
fn allFits(u: *Untangle) !bool {
    for (u.tracks.items) |x| if (x.node == null) {
        const box = x.box().grown(1);
        for (u.tracks.items) |y| if (box.meets(y.box()) and u.tooClose(x, y)) return false;
        for (u.board.items) |y| if (box.meets(y.box()) and u.tooClose(x, y)) return false;
    };
    return true;
}
/// `x` is a track or a via.
fn tooClose(u: *const Untangle, x: Item, y: Item) bool {
    const b = u.board;
    const rules = b.rules;
    const near = 1e-4;
    const p = x.shapes[0];
    const line = [2]Point{ p.pts[0], p.pts[p.pts.len - 1] };
    const same = x.net == y.net;
    if (!same) {
        const clearance = @max(b.classOf(x.net).clearance, y.clearance, b.classOf(y.net).clearance);
        for (y.shapes) |q| {
            const d = q.gap(line);
            if (x.layers.intersectWith(y.layers).count() > 0 and d < p.r + clearance - near) return true;
            if (x.hole) |h| if (d < h.shape.r + rules.hole_clearance - near) return true;
        }
    }
    if (y.hole) |h| {
        const d = h.shape.gap(line);
        if ((!same or !h.plated) and d < p.r + rules.hole_clearance - near) return true;
        if (x.hole) |g| {
            const centre = h.shape.gap(line);
            // Not with itself.
            if (centre < g.shape.r + rules.hole_to_hole - near and !(same and y.kind == .via and centre == 0 and x.shapes.ptr == y.shapes.ptr)) return true;
        }
    }
    return false;
}
/// About where two pieces are closest.
fn nearest(p: []const Point, q: []const Point) Point {
    var best: Point = p[0];
    var least = std.math.inf(f64);
    const line: geom.Shape = .{ .pts = q };
    for (0..33) |i| {
        const t = @as(f64, @floatFromInt(i)) / 32;
        const a = p[0];
        const d = p[p.len - 1].sub(a);
        const at: Point = .{ .x = a.x + t * d.x, .y = a.y + t * d.y };
        const far = line.distance(at).d;
        if (far < least) {
            least = far;
            best = at;
        }
    }
    return best;
}

/// Routes everything in a box again. Returns false, with nothing changed, if that leaves
/// more open than there was.
fn redo(u: *Untangle, at: Point, half: f64) !bool {
    var temp: std.heap.ArenaAllocator = .init(u.gpa);
    defer temp.deinit();
    const a = temp.allocator();
    // Cut tracks on grid lines.
    const g = u.config.grid_mm;
    const x = @round((at.x - u.shift.x) / g) * g + u.shift.x;
    const y = @round((at.y - u.shift.y) / g) * g + u.shift.y;
    const n = @round(half / g) * g;
    const inner: Box = .{ .x0 = x - n, .y0 = y - n, .x1 = x + n, .y1 = y + n };
    const window = inner.grown(rim_mm);

    var kept: std.ArrayList(Item) = .empty;
    const again = try a.alloc(bool, u.board.nets.len);
    @memset(again, false);
    var nets: std.ArrayList(u16) = .empty;
    for (u.tracks.items) |t| {
        const pts = t.shapes[0].pts;
        const cut = !u.fixed[t.net] and t.shapes.len == 1 and pts.len < 3 and inner.meets(boxOf(pts));
        if (!cut) {
            try kept.append(a, t);
            continue;
        }
        const span = inside(inner, pts[0], pts[pts.len - 1]) orelse {
            try kept.append(a, t);
            continue;
        };
        if (!again[t.net]) {
            again[t.net] = true;
            try nets.append(a, t.net);
        }
        if (t.kind == .via) continue;
        const p = pts[0];
        const q = pts[1];
        const d = q.sub(p);
        for ([_][2]f64{ .{ 0, span[0] }, .{ span[1], 1 } }) |part| {
            if ((part[1] - part[0]) * d.len() < 1e-3) continue;
            var stub = t;
            stub.node = null;
            const ends = try u.a.dupe(Point, &.{ .{ .x = p.x + part[0] * d.x, .y = p.y + part[0] * d.y }, .{ .x = p.x + part[1] * d.x, .y = p.y + part[1] * d.y } });
            stub.shapes = try u.a.dupe(geom.Shape, &.{.{ .pts = ends, .r = t.shapes[0].r }});
            try kept.append(a, stub);
        }
    }
    if (nets.items.len == 0 or nets.items.len > most_nets) return false;

    var items: std.ArrayList(Item) = .empty;
    // All copper of these nets counts, as it may be joined outside the box.
    for ([_][]const Item{ u.board.items, kept.items }) |list| for (list) |i| if (again[i.net] or window.grown(1).meets(i.box())) try items.append(a, i);
    var board = u.board.*;
    board.items = items.items;
    var config = u.config;
    config.max_rounds = 40;
    config.cleanup_passes = 1;
    config.batch = 1;
    config.repair_passes = 1;
    var s: Space = try .initWindow(a, &board, &config, nets.items, window, u.shift);
    defer s.deinit();
    const r: *Router = try .init(u.gpa, a, &s, u.seed, 1);
    defer r.deinit();
    r.stop = u.stop;
    // A box is quick, and useless if it is not finished.
    if (r.stop) |*limit| limit.negotiate_until = null;
    r.repair_after = true;
    const result = try r.run();
    if (result.missing > 0) {
        // Some may have been open before.
        var before: usize = 0;
        for (nets.items) |net| before += try openEnds(u.gpa, u.board, net, u.tracks.items);
        if (result.missing > before) return false;
    }
    const old = try a.dupe(Item, u.tracks.items);
    u.tracks.clearRetainingCapacity();
    try u.tracks.appendSlice(u.a, kept.items);
    for (nets.items) |net| {
        try r.show(result, net);
        var strokes: std.ArrayList(Router.Stroke) = .empty;
        defer strokes.deinit(u.gpa);
        try r.strokesOf(net, &strokes);
        try u.add(&s, r, net, strokes.items);
    }
    for (nets.items) |net| if (try openEnds(u.gpa, u.board, net, u.tracks.items) > try openEnds(u.gpa, u.board, net, old)) {
        u.tracks.clearRetainingCapacity();
        try u.tracks.appendSlice(u.a, old);
        return false;
    };
    return true;
}
fn boxOf(pts: []const Point) Box {
    var b: Box = .{};
    for (pts) |p| b.include(p, 0);
    return b;
}
/// The part of a line that is in the box, as shares of its length.
fn inside(b: Box, p: Point, q: Point) ?[2]f64 {
    var from: f64 = 0;
    var to: f64 = 1;
    const d = q.sub(p);
    for ([_][4]f64{ .{ p.x, d.x, b.x0, b.x1 }, .{ p.y, d.y, b.y0, b.y1 } }) |v| {
        if (@abs(v[1]) < 1e-9) {
            if (v[0] < v[2] - 1e-9 or v[0] > v[3] + 1e-9) return null;
            continue;
        }
        const s = (v[2] - v[0]) / v[1];
        const t = (v[3] - v[0]) / v[1];
        from = @max(from, @min(s, t));
        to = @min(to, @max(s, t));
    }
    return if (from > to) null else .{ from, to };
}
