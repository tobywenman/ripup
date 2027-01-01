//! Joins a net's pads to its planes with vias of their own, and puts vias of it beside those of other
//! nets. A copper area alone connects such pads too, but often only a long way round, and the current
//! of a signal that changes layers needs a way back close by.
const std = @import("std");
const geom = @import("geom.zig");
const Board = @import("Board.zig");
const Rules = @import("Rules.zig");
const Config = @import("Config.zig");
const Space = @import("Space.zig");
const Resume = @import("Resume.zig");
const Router = @import("Router.zig");
const output = @import("output.zig");
const Point = geom.Point;
const Stroke = Router.Stroke;
const Stitch = @This();

pub const Result = struct {
    /// The board with the new vias and tracks.
    source: []const u8,
    at_pads: usize = 0,
    at_vias: usize = 0,
    /// Pads that there was no room for a via at.
    left: []const Board.Item = &.{},
    /// Other nets' vias without one close by.
    alone: usize = 0,
};
/// What to put vias at. Before routing there is the most room at the pads.
pub const Step = enum { before, after };

const step_mm = 0.1;
/// A pad isn't shut in if a track gets this far from it.
const way_out_mm = 1;

pub fn run(arena: std.mem.Allocator, source: []const u8, rules: Rules, config: *const Config, step: Step) !Result {
    var result: Result = .{ .source = source };
    var left: std.ArrayList(Board.Item) = .empty;
    for (config.stitch) |c| {
        if (step == .before and !c.before) continue;
        const board = try arena.create(Board);
        board.* = try Board.load(arena, result.source, rules);
        // Only for its rules: what matters here is where the copper is, not the grid.
        var space = try Space.initShifted(arena, board, config, .{ .x = 0, .y = 0 });
        defer space.deinit();
        const net = for (board.nets, 0..) |n, i| {
            if (std.mem.eql(u8, n.name, c.net)) break @as(u16, @intCast(i));
        } else return error.UnknownNet;
        if (net == Board.no_net or space.skip[net]) return error.UnknownNet;
        var one: One = .{ .arena = arena, .s = &space, .c = c, .net = net, .check = try .init(arena, &space), .early = step == .before };
        try one.findHoles();
        if (c.pad_mm) |most| for (board.items) |pad| if (pad.net == net and pad.isSurfacePad() and pad.shapes.len > 0) {
            if (one.nearest(pad.shapes) <= most) continue;
            if (try one.atPad(pad, most)) result.at_pads += 1 else try left.append(arena, pad);
        };
        if (step == .after) if (c.via_mm) |most| for (board.items) |via| if (via.kind == .via and via.net != net) {
            const middle: geom.Shape = .{ .pts = via.shapes[0].pts };
            if (one.nearest(&.{middle}) <= most) continue;
            if (try one.atVia(middle, most)) result.at_vias += 1 else result.alone += 1;
        };
        var out: std.Io.Writer.Allocating = .init(arena);
        try output.append(&out.writer, board, one.added.items);
        result.source = out.written();
    }
    result.left = left.items;
    return result;
}

const One = struct {
    arena: std.mem.Allocator,
    s: *const Space,
    c: Config.Stitch,
    net: u16,
    check: Resume.Check,
    added: std.ArrayList(Board.Item) = .empty,
    /// The net's holes, old and new.
    holes: std.ArrayList(Point) = .empty,
    /// The new vias and tracks, which `check` doesn't know of.
    new: std.ArrayList(Stroke) = .empty,
    /// Are the other nets still to be routed?
    early: bool,

    const Spot = struct { at: Point, far: f64 };

    fn findHoles(o: *One) !void {
        for (o.s.board.items) |x| if (x.net == o.net) if (x.hole) |h| if (h.plated) try o.holes.append(o.arena, h.shape.pts[0]);
    }
    fn nearest(o: One, shapes: []const geom.Shape) f64 {
        var best = std.math.inf(f64);
        for (o.holes.items) |p| best = @min(best, distance(shapes, p));
        return best;
    }

    /// Places up to `most` from the shapes, the nearest first.
    fn spots(o: One, shapes: []const geom.Shape, middle: Point, most: f64) ![]const Spot {
        var box: geom.Box = .{};
        for (shapes) |x| box = box.with(x.box());
        box = box.grown(most);
        var out: std.ArrayList(Spot) = .empty;
        // From the middle outwards, so that vias line up with their pads.
        const left: i32 = @intFromFloat(@ceil((box.x0 - middle.x) / step_mm));
        const right: i32 = @intFromFloat(@floor((box.x1 - middle.x) / step_mm));
        const top: i32 = @intFromFloat(@ceil((box.y0 - middle.y) / step_mm));
        const bottom: i32 = @intFromFloat(@floor((box.y1 - middle.y) / step_mm));
        var y = top;
        while (y <= bottom) : (y += 1) {
            var x = left;
            while (x <= right) : (x += 1) {
                const p: Point = .{ .x = middle.x + step_mm * @as(f64, @floatFromInt(x)), .y = middle.y + step_mm * @as(f64, @floatFromInt(y)) };
                const d = distance(shapes, p);
                if (d <= most and o.onPlane(p)) try out.append(o.arena, .{ .at = p, .far = d + p.sub(middle).len() / 100 });
            }
        }
        std.mem.sort(Spot, out.items, {}, struct {
            fn f(_: void, a: Spot, b: Spot) bool {
                return a.far < b.far;
            }
        }.f);
        return out.items;
    }
    fn onPlane(o: One, p: Point) bool {
        for (o.s.board.zones) |z| if (z.net == o.net and geom.insidePolygon(z.outline, p)) return true;
        return false;
    }

    /// The size asked for and the smallest, which is for places where the other doesn't fit.
    fn sizes(o: One) [2]Stroke {
        const class = o.s.board.classOf(o.net);
        const small = o.s.viaKind(o.net, .narrow);
        const none: [2]Point = @splat(.{ .x = 0, .y = 0 });
        return .{
            .{ .pts = none, .half = (o.c.size_mm orelse class.via) / 2, .drill_r = (o.c.drill_mm orelse class.drill) / 2, .layer = null },
            .{ .pts = none, .half = small.r, .drill_r = small.drill_r, .layer = null },
        };
    }
    fn viaFits(o: One, via: Stroke) bool {
        for (o.new.items) |x| if (x.layer == null and x.pts[0].sub(via.pts[0]).len() < x.drill_r + via.drill_r + o.s.board.rules.hole_to_hole - 1e-5) return false;
        return o.check.fits(o.net, via);
    }

    fn atPad(o: *One, pad: Board.Item, most: f64) !bool {
        const spots_near = try o.spots(pad.shapes, pad.pos, most);
        // A track may also leave a long pad near its ends.
        const slack = @abs(pad.size.x - pad.size.y) / 2;
        const along = (if (pad.size.x > pad.size.y) Point{ .x = slack, .y = 0 } else Point{ .x = 0, .y = slack }).rotate(pad.angle);
        const starts = [_]Point{ pad.pos, pad.pos.add(along), pad.pos.sub(along) };
        const widest = @min(pad.size.x, pad.size.y, o.s.width(o.net, .full));
        const narrow = o.s.width(o.net, .narrow);
        for (o.sizes()) |size| for (spots_near) |spot| {
            var via = size;
            via.pts = @splat(spot.at);
            if (!o.viaFits(via)) continue;
            for ([_]f64{ widest, (widest + narrow) / 2, narrow }) |width| for (starts) |from| {
                if (distance(pad.shapes, from) > 1e-6) continue;
                const track: Stroke = .{ .pts = .{ from, spot.at }, .half = @max(width, narrow) / 2, .layer = @intCast(pad.layers.findFirstSet().?) };
                if (!o.check.fits(o.net, track) or (o.early and o.shutsIn(&.{ via, track }))) continue;
                try o.add(via);
                try o.add(track);
                return true;
            };
        };
        return false;
    }
    /// Would these take the last way out of a pad of another net?
    fn shutsIn(o: One, strokes: []const Stroke) bool {
        const b = o.s.board;
        const at = strokes[0].pts[0];
        for (b.items) |pad| {
            if (pad.net == o.net or pad.net == Board.no_net or !pad.isSurfacePad() or o.s.skip[pad.net] or o.s.terminals[pad.net].len < 2) continue;
            if (distance(pad.shapes, at) > 2 * way_out_mm) continue;
            if (o.hasWayOut(pad, &.{}) and !o.hasWayOut(pad, strokes)) return true;
        }
        return false;
    }
    /// Can a straight track of the least width leave the pad?
    fn hasWayOut(o: One, pad: Board.Item, more: []const Stroke) bool {
        const long = @max(pad.size.x, pad.size.y) / 2;
        const slack = long - @min(pad.size.x, pad.size.y) / 2;
        const along = (if (pad.size.x > pad.size.y) Point{ .x = slack, .y = 0 } else Point{ .x = 0, .y = slack }).rotate(pad.angle);
        const layer: u32 = @intCast(pad.layers.findFirstSet().?);
        for ([_]Point{ pad.pos, pad.pos.add(along), pad.pos.sub(along) }) |from| for (0..16) |i| {
            const way = (Point{ .x = long + way_out_mm, .y = 0 }).rotate(22.5 * @as(f64, @floatFromInt(i)));
            const track: Stroke = .{ .pts = .{ from, from.add(way) }, .half = o.s.width(pad.net, .narrow) / 2, .layer = layer };
            if (o.clears(pad.net, track, o.new.items) and o.clears(pad.net, track, more) and o.check.fits(pad.net, track)) return true;
        };
        return false;
    }
    /// Does another net's track keep its distance from new copper of this one?
    fn clears(o: One, net: u16, track: Stroke, strokes: []const Stroke) bool {
        const b = o.s.board;
        const clearance = @max(b.classOf(net).clearance, b.classOf(o.net).clearance);
        for (strokes) |x| {
            if (x.layer != null and x.layer.? != track.layer.?) continue;
            const gap = geom.between(track.pts, x.pts) - track.half;
            if (gap < x.half + clearance - 1e-5) return false;
            if (x.layer == null and gap < x.drill_r + b.rules.hole_clearance - 1e-5) return false;
        }
        return true;
    }

    fn atVia(o: *One, other: geom.Shape, most: f64) !bool {
        const near = try o.spots(&.{other}, other.pts[0], most);
        for (o.sizes()) |size| for (near) |spot| {
            var via = size;
            via.pts = @splat(spot.at);
            if (!o.viaFits(via)) continue;
            try o.add(via);
            return true;
        };
        return false;
    }

    fn add(o: *One, x: Stroke) !void {
        const pts = try o.arena.dupe(Point, if (x.layer == null) x.pts[0..1] else &x.pts);
        const shapes = try o.arena.dupe(geom.Shape, &.{.{ .pts = pts, .r = x.half }});
        var layers: Board.LayerSet = .empty;
        if (x.layer) |l| layers.set(l);
        try o.added.append(o.arena, .{
            .net = o.net,
            .kind = if (x.layer == null) .via else .track,
            .layers = layers,
            .shapes = shapes,
            .hole = if (x.layer == null) .{ .shape = .{ .pts = pts, .r = x.drill_r }, .plated = true } else null,
        });
        try o.new.append(o.arena, x);
        if (x.layer == null) try o.holes.append(o.arena, x.pts[0]);
    }
};

fn distance(shapes: []const geom.Shape, p: Point) f64 {
    var best = std.math.inf(f64);
    for (shapes) |x| best = @min(best, x.distance(p).d);
    return best;
}
