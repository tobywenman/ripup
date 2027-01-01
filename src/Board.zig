//! The parts of a .kicad_pcb file that matter for routing.
const std = @import("std");
const sexpr = @import("sexpr.zig");
const geom = @import("geom.zig");
const Rules = @import("Rules.zig");
const Node = sexpr.Node;
const Point = geom.Point;
const Shape = geom.Shape;
const Board = @This();

/// The only file version this was written for and checked against (KiCad 10).
pub const file_version = 20260206;
/// `net` of copper that belongs to no net.
pub const no_net = 0;
pub const max_layers = 32;
pub const LayerSet = std.bit_set.IntegerBitSet(max_layers);

pub const Layer = struct { name: []const u8, signal: bool };
pub const Net = struct { name: []const u8, class: usize };
pub const PourJoin = enum { none, thermal, solid };
pub const Hole = struct { shape: Shape, plated: bool };

/// A pad, or a track or via that is already on the board.
pub const Item = struct {
    net: u16,
    layers: LayerSet,
    shapes: []const Shape,
    hole: ?Hole = null,
    kind: enum { pad, track, via },
    /// Reference of the part a pad belongs to, and its number in `footprints`.
    part: []const u8 = "",
    footprint: ?u32 = null,
    /// Name of the pad.
    pin: []const u8 = "",
    /// From the pad to the chip in the package, in mm and in ps.
    die_mm: f64 = 0,
    die_ps: f64 = 0,
    /// Where a track or via is in the file.
    node: ?Node = null,
    locked: bool = false,
    clearance: f64 = 0,
    /// Pads only.
    pos: Point = .{ .x = 0, .y = 0 },
    size: Point = .{ .x = 0, .y = 0 },
    angle: f64 = 0,
    join: ?PourJoin = null,
    /// Direction of the thermal spokes, relative to the pad.
    spoke_angle: f64 = 90,

    /// Is this the pad with a name such as "U1.A5"?
    pub fn isPad(x: Item, name: []const u8) bool {
        return x.kind == .pad and name.len == x.part.len + 1 + x.pin.len and
            std.mem.startsWith(u8, name, x.part) and name[x.part.len] == '.' and std.mem.endsWith(u8, name, x.pin);
    }

    pub fn box(a: Item) geom.Box {
        var b: geom.Box = .{};
        for (a.shapes) |s| b = b.with(s.box());
        if (a.hole) |h| b = b.with(h.shape.box());
        return b;
    }
    /// Solder on these would run down the hole of a via.
    pub fn isSurfacePad(i: Item) bool {
        return i.kind == .pad and i.hole == null;
    }
    /// Joined, as KiCad sees it: an end of a track or via lies on the other piece. It is not
    /// enough that their edges touch.
    pub fn joins(a: Item, b: Item) bool {
        if (a.kind == .pad and b.kind == .pad) return a.touches(b);
        if (a.layers.intersectWith(b.layers).count() == 0) return false;
        return a.endsOn(b) or b.endsOn(a);
    }
    fn endsOn(a: Item, b: Item) bool {
        if (a.kind == .pad) return false;
        for (a.shapes) |x| for ([_]Point{ x.pts[0], x.pts[x.pts.len - 1] }) |p| for (b.shapes) |y| {
            const d = y.distance(p).d;
            if (if (b.kind == .pad) d < 1e-5 else (Shape{ .pts = y.pts }).distance(p).d < y.r - 1e-6) return true;
        };
        return false;
    }
    pub fn touches(a: Item, b: Item) bool {
        return a.reaches(b) or b.reaches(a);
    }
    fn reaches(a: Item, b: Item) bool {
        for (a.shapes) |x| for (b.shapes) |y| for (x.pts) |p| {
            if (y.distance(p).d <= x.r + 1e-6) return true;
        };
        return false;
    }
};
pub const max_court = 64;
pub const Footprint = struct {
    ref: []const u8,
    /// Its position in the file.
    at: Node,
    pos: Point,
    angle: f64,
    back: bool,
    locked: bool,
    has_zone: bool,
    /// Convex outline of the space it takes up.
    court: []const Point,
};
pub const Zone = struct {
    net: u16,
    layers: LayerSet,
    outline: []const Point,
    priority: i64,
    clearance: f64,
    min_thickness: f64,
    thermal_gap: f64,
    join: enum { none, thermal, solid, thermal_holes_only },
};
pub const Keepout = struct { layers: LayerSet, outline: []const Point, tracks: bool, vias: bool, pour: bool, pads: bool = false, parts: bool = false };

source: []const u8,
root: Node,
rules: Rules,
layers: []const Layer,
/// Entry 0 stands for "no net".
nets: []const Net,
items: []const Item,
zones: []const Zone,
keepouts: []const Keepout,
edges: []const Shape,
footprints: []const Footprint = &.{},
/// Of the middle of each copper layer below the top, in mm.
depths: []const f64 = &@as([max_layers]f64, @splat(0)),

const Loader = struct {
    arena: std.mem.Allocator,
    rules: Rules,
    layers: std.ArrayList(Layer) = .empty,
    nets: std.ArrayList(Net) = .empty,
    net_ids: std.StringHashMapUnmanaged(u16) = .empty,
    items: std.ArrayList(Item) = .empty,
    zones: std.ArrayList(Zone) = .empty,
    keepouts: std.ArrayList(Keepout) = .empty,
    edges: std.ArrayList(Shape) = .empty,
    footprints: std.ArrayList(Footprint) = .empty,

    fn netId(l: *Loader, n: Node) !u16 {
        const c = n.child("net") orelse return no_net;
        const name = c.str(c.items.len - 1) orelse return no_net;
        if (name.len == 0) return no_net;
        const e = try l.net_ids.getOrPut(l.arena, name);
        if (!e.found_existing) {
            e.value_ptr.* = std.math.cast(u16, l.nets.items.len) orelse return error.TooManyNets;
            try l.nets.append(l.arena, .{ .name = name, .class = l.rules.classOf(name) });
        }
        return e.value_ptr.*;
    }

    fn layerSet(l: *Loader, n: Node) LayerSet {
        var set: LayerSet = .empty;
        for ([_][]const u8{ "layer", "layers" }) |key| if (n.child(key)) |c| for (c.items[1..]) |a| {
            for (l.layers.items, 0..) |layer, i| {
                const outer = i == 0 or i + 1 == l.layers.items.len;
                if (std.mem.eql(u8, a.text, layer.name) or std.mem.eql(u8, a.text, "*.Cu") or
                    (outer and std.mem.eql(u8, a.text, "F&B.Cu"))) set.set(i);
            }
        };
        return set;
    }

    fn points(l: *Loader, n: Node, origin: Point, angle: f64) ![]const Point {
        const pts = n.child("pts") orelse return error.MissingPoints;
        var out: std.ArrayList(Point) = .empty;
        for (pts.items[1..]) |p| {
            if (p.is("xy")) {
                try out.append(l.arena, (try xy(p)).rotate(angle).add(origin));
            } else if (p.is("arc")) {
                for (try geom.arcPoints(l.arena, try xyOf(p, "start"), try xyOf(p, "mid"), try xyOf(p, "end"))) |q|
                    try out.append(l.arena, q.rotate(angle).add(origin));
            }
        }
        if (out.items.len < 3) return error.BadPolygon;
        return out.items;
    }

    /// The outline of a drawing, as thin shapes. Used for the board edge.
    fn drawing(l: *Loader, n: Node, origin: Point, angle: f64) !void {
        if (!n.childIs("layer", "Edge.Cuts")) return;
        const kind = n.tag();
        if (!std.mem.startsWith(u8, kind, "gr_") and !std.mem.startsWith(u8, kind, "fp_")) return;
        const what = kind[3..];
        var pts: std.ArrayList(Point) = .empty;
        var closed = false;
        if (std.mem.eql(u8, what, "line")) {
            try pts.appendSlice(l.arena, &.{ try xyOf(n, "start"), try xyOf(n, "end") });
        } else if (std.mem.eql(u8, what, "rect")) {
            const a = try xyOf(n, "start");
            const b = try xyOf(n, "end");
            try pts.appendSlice(l.arena, &.{ a, .{ .x = b.x, .y = a.y }, b, .{ .x = a.x, .y = b.y } });
            closed = true;
        } else if (std.mem.eql(u8, what, "arc")) {
            try pts.appendSlice(l.arena, try geom.arcPoints(l.arena, try xyOf(n, "start"), try xyOf(n, "mid"), try xyOf(n, "end")));
        } else if (std.mem.eql(u8, what, "circle")) {
            const c = try xyOf(n, "center");
            const r = (try xyOf(n, "end")).sub(c).len();
            for (0..64) |i| {
                const t = std.math.tau * @as(f64, @floatFromInt(i)) / 64;
                try pts.append(l.arena, .{ .x = c.x + r * @cos(t), .y = c.y + r * @sin(t) });
            }
            closed = true;
        } else if (std.mem.eql(u8, what, "poly")) {
            try pts.appendSlice(l.arena, try l.points(n, .{ .x = 0, .y = 0 }, 0));
            closed = true;
        } else return error.UnsupportedBoardEdge;
        const p = pts.items;
        for (p) |*q| q.* = q.rotate(angle).add(origin);
        for (0..if (closed) p.len else p.len - 1) |i|
            try l.edges.append(l.arena, .{ .pts = try l.arena.dupe(Point, &.{ p[i], p[(i + 1) % p.len] }) });
    }

    fn footprint(l: *Loader, f: Node) !void {
        const at = f.child("at") orelse return error.MissingPosition;
        const origin = try xy(at);
        const angle = if (at.items.len > 3) try at.num(3) else 0;
        const join = try joinOf(f);
        const clearance = try f.childNum("clearance") orelse 0;
        const first = l.items.items.len;
        defer {
            const part = for (f.items) |n| {
                if (n.is("property") and std.mem.eql(u8, n.str(1) orelse "", "Reference")) break n.str(2) orelse "";
            } else "";
            for (l.items.items[first..]) |*i| {
                i.part = part;
                i.footprint = @intCast(l.footprints.items.len - 1);
            }
            l.footprints.items[l.footprints.items.len - 1].ref = part;
        }
        var court: std.ArrayList(Point) = .empty;
        var has_zone = false;
        for (f.items) |n| {
            if (n.is("zone")) has_zone = true;
            const layer = n.childStr("layer") orelse continue;
            if (!std.mem.endsWith(u8, layer, ".CrtYd") or !std.mem.startsWith(u8, n.tag(), "fp_")) continue;
            if (n.is("fp_circle")) {
                const c = try xyOf(n, "center");
                const r = (try xyOf(n, "end")).sub(c).len() / @cos(std.math.pi / 8.0);
                for (0..8) |i| {
                    const t = std.math.tau * (@as(f64, @floatFromInt(i)) + 0.5) / 8;
                    try court.append(l.arena, .{ .x = c.x + r * @cos(t), .y = c.y + r * @sin(t) });
                }
            } else if (n.is("fp_poly")) {
                try court.appendSlice(l.arena, try l.points(n, .{ .x = 0, .y = 0 }, 0));
            } else if (n.is("fp_arc")) {
                try court.appendSlice(l.arena, try geom.arcPoints(l.arena, try xyOf(n, "start"), try xyOf(n, "mid"), try xyOf(n, "end")));
            } else if (n.child("start") != null and n.child("end") != null) {
                const a = try xyOf(n, "start");
                const b = try xyOf(n, "end");
                try court.appendSlice(l.arena, &.{ a, b });
                if (n.is("fp_rect")) try court.appendSlice(l.arena, &.{ .{ .x = a.x, .y = b.y }, .{ .x = b.x, .y = a.y } });
            }
        }
        for (court.items) |*p| p.* = p.rotate(angle).add(origin);
        try l.footprints.append(l.arena, .{
            .ref = "",
            .at = at,
            .pos = origin,
            .angle = angle,
            .back = f.childIs("layer", "B.Cu"),
            .locked = f.childIs("locked", "yes"),
            .has_zone = has_zone,
            .court = try hull(l.arena, court.items),
        });
        for (f.items) |n| {
            if (n.is("pad")) {
                try l.pad(n, origin, angle, join, clearance);
            } else if (n.is("zone")) {
                try l.zone(n);
            } else try l.drawing(n, origin, angle);
        }
    }

    fn pad(l: *Loader, n: Node, origin: Point, fp_angle: f64, fp_join: ?PourJoin, fp_clearance: f64) !void {
        const at = n.child("at") orelse return error.MissingPosition;
        const pos = (try xy(at)).rotate(fp_angle).add(origin);
        // A pad's angle in the file already includes the footprint's.
        const angle = if (at.items.len > 3) try at.num(3) else 0;
        const size = try xyOf(n, "size");
        const shape = n.str(3) orelse return error.BadPad;
        const unplated = std.mem.eql(u8, n.str(2) orelse "", "np_thru_hole");

        var hole: ?Hole = null;
        var centre = pos;
        if (n.child("drill")) |d| {
            if (d.child("offset")) |o| centre = (try xy(o)).rotate(angle).add(pos);
            const oval = std.mem.eql(u8, d.str(1) orelse "", "oval");
            const first: usize = if (oval) 2 else 1;
            if (d.str(first) != null) {
                const w = try d.num(first);
                const h = if (oval and d.str(first + 1) != null) try d.num(first + 1) else w;
                hole = .{ .shape = try stadium(l.arena, pos, .{ .x = w, .y = h }, angle), .plated = !unplated };
            }
        }

        var shapes: std.ArrayList(Shape) = .empty;
        const eql = std.mem.eql;
        if (eql(u8, shape, "circle")) {
            try shapes.append(l.arena, .{ .pts = try l.arena.dupe(Point, &.{centre}), .r = size.x / 2 });
        } else if (eql(u8, shape, "oval")) {
            try shapes.append(l.arena, try stadium(l.arena, centre, size, angle));
        } else if (eql(u8, shape, "roundrect")) {
            const r = (try n.childNum("roundrect_rratio") orelse 0) * @min(size.x, size.y);
            try shapes.append(l.arena, try rect(l.arena, centre, size, angle, r));
        } else if (eql(u8, shape, "custom")) {
            const round = if (n.child("options")) |o| o.childIs("anchor", "circle") else false;
            try shapes.append(l.arena, if (round)
                .{ .pts = try l.arena.dupe(Point, &.{centre}), .r = size.x / 2 }
            else
                try rect(l.arena, centre, size, angle, 0));
            if (n.child("primitives")) |ps| for (ps.items[1..]) |p| {
                const w = (try p.childNum("width") orelse 0) / 2;
                if (p.is("gr_poly")) {
                    try shapes.append(l.arena, .{ .pts = try l.points(p, centre, angle), .r = w });
                } else if (p.is("gr_circle")) {
                    const c = try xyOf(p, "center");
                    const r = (try xyOf(p, "end")).sub(c).len();
                    try shapes.append(l.arena, .{ .pts = try l.arena.dupe(Point, &.{c.rotate(angle).add(centre)}), .r = r + w });
                } else if (p.is("gr_line")) {
                    const a = (try xyOf(p, "start")).rotate(angle).add(centre);
                    const b = (try xyOf(p, "end")).rotate(angle).add(centre);
                    try shapes.append(l.arena, .{ .pts = try l.arena.dupe(Point, &.{ a, b }), .r = w });
                } else if (p.is("gr_rect")) {
                    const a = try xyOf(p, "start");
                    const b = try xyOf(p, "end");
                    const mid: Point = .{ .x = (a.x + b.x) / 2, .y = (a.y + b.y) / 2 };
                    var s = try rect(l.arena, mid.rotate(angle).add(centre), .{ .x = @abs(b.x - a.x), .y = @abs(b.y - a.y) }, angle, 0);
                    s.r = w;
                    try shapes.append(l.arena, s);
                } else if (p.is("gr_arc")) {
                    const arc = try geom.arcPoints(l.arena, try xyOf(p, "start"), try xyOf(p, "mid"), try xyOf(p, "end"));
                    for (arc[0 .. arc.len - 1], arc[1..]) |a, b|
                        try shapes.append(l.arena, .{ .pts = try l.arena.dupe(Point, &.{ a.rotate(angle).add(centre), b.rotate(angle).add(centre) }), .r = w });
                } else return error.UnsupportedPadShape;
            };
        } else if (eql(u8, shape, "rect")) {
            try shapes.append(l.arena, try rect(l.arena, centre, size, angle, 0));
        } else return error.UnsupportedPadShape;

        const layers = l.layerSet(n);
        if (layers.count() == 0 and hole == null) return; // paste or mask only
        try l.items.append(l.arena, .{
            .kind = .pad,
            .pin = n.str(1) orelse "",
            .die_mm = try n.childNum("die_length") orelse 0,
            .die_ps = try n.childNum("die_delay") orelse 0,
            .net = try l.netId(n),
            .layers = layers,
            .shapes = if (unplated) &.{} else shapes.items,
            .hole = hole,
            .clearance = try n.childNum("clearance") orelse fp_clearance,
            .pos = centre,
            .size = size,
            .angle = angle,
            .join = try joinOf(n) orelse fp_join,
            // The file only gives the angle where it differs from these defaults.
            .spoke_angle = try n.childNum("thermal_bridge_angle") orelse if (eql(u8, shape, "circle")) 45 else 90,
        });
    }

    fn zone(l: *Loader, n: Node) !void {
        const layers = l.layerSet(n);
        if (layers.count() == 0) return;
        const net = try l.netId(n);
        for (n.items) |poly| if (poly.is("polygon")) {
            const outline = try l.points(poly, .{ .x = 0, .y = 0 }, 0);
            if (n.child("keepout")) |k| {
                try l.keepouts.append(l.arena, .{
                    .layers = layers,
                    .outline = outline,
                    .tracks = k.childIs("tracks", "not_allowed"),
                    .vias = k.childIs("vias", "not_allowed"),
                    .pour = k.childIs("copperpour", "not_allowed"),
                    .pads = k.childIs("pads", "not_allowed"),
                    .parts = k.childIs("footprints", "not_allowed"),
                });
                continue;
            }
            const pads = n.child("connect_pads");
            const mode = if (pads) |p| p.str(1) orelse "" else "";
            const fill = n.child("fill");
            try l.zones.append(l.arena, .{
                .net = net,
                .layers = layers,
                .outline = outline,
                .priority = @intFromFloat(try n.childNum("priority") orelse 0),
                .clearance = (if (pads) |p| try p.childNum("clearance") else null) orelse 0,
                .min_thickness = try n.childNum("min_thickness") orelse 0.25,
                .thermal_gap = (if (fill) |f| try f.childNum("thermal_gap") else null) orelse 0.5,
                .join = if (std.mem.eql(u8, mode, "yes")) .solid else if (std.mem.eql(u8, mode, "no")) .none else if (std.mem.eql(u8, mode, "thru_hole_only")) .thermal_holes_only else .thermal,
            });
        };
    }

    fn track(l: *Loader, n: Node) !void {
        const a = try xyOf(n, "start");
        const b = try xyOf(n, "end");
        const r = (try n.childNum("width") orelse return error.MissingWidth) / 2;
        const pts = if (n.is("arc")) try geom.arcPoints(l.arena, a, try xyOf(n, "mid"), b) else try l.arena.dupe(Point, &.{ a, b });
        const shapes = try l.arena.alloc(Shape, pts.len - 1);
        for (shapes, 0..) |*s, i| s.* = .{ .pts = pts[i .. i + 2], .r = r };
        const net = try l.netId(n);
        try l.items.append(l.arena, .{ .kind = .track, .net = net, .layers = l.layerSet(n), .shapes = shapes, .node = n, .locked = n.childIs("locked", "yes") });
    }

    fn via(l: *Loader, n: Node) !void {
        // Only through vias are supported, so a via takes up every layer.
        const pos = try xyOf(n, "at");
        const pts = try l.arena.dupe(Point, &.{pos});
        const net = try l.netId(n);
        var all: LayerSet = .empty;
        for (0..l.layers.items.len) |i| all.set(i);
        try l.items.append(l.arena, .{
            .kind = .via,
            .node = n,
            .locked = n.childIs("locked", "yes"),
            .net = net,
            .layers = all,
            .shapes = try l.arena.dupe(Shape, &.{.{ .pts = pts, .r = (try n.childNum("size") orelse return error.MissingWidth) / 2 }}),
            .hole = .{ .shape = .{ .pts = pts, .r = (try n.childNum("drill") orelse return error.MissingWidth) / 2 }, .plated = true },
        });
    }
};

/// Reads a board. The result keeps pointers into `source`.
pub fn load(arena: std.mem.Allocator, source: []const u8, rules: Rules) !Board {
    const root = try sexpr.parse(arena, source);
    if (!root.is("kicad_pcb")) return error.NotABoard;
    if ((try root.childNum("version") orelse 0) != file_version) return error.UnsupportedFileVersion;

    var l: Loader = .{ .arena = arena, .rules = rules };
    try l.nets.append(arena, .{ .name = "", .class = 0 });
    // KiCad lists the copper layers from front to back.
    for ((root.child("layers") orelse return error.NoLayers).items[1..]) |n| {
        const name = n.str(1) orelse continue;
        if (!std.mem.endsWith(u8, name, ".Cu")) continue;
        if (l.layers.items.len == max_layers) return error.TooManyLayers;
        try l.layers.append(arena, .{ .name = name, .signal = !std.mem.eql(u8, n.str(2) orelse "", "power") });
    }
    for (root.items) |n| {
        if (n.is("footprint")) try l.footprint(n) else if (n.is("segment") or n.is("arc")) try l.track(n) else if (n.is("via")) try l.via(n) else if (n.is("zone")) try l.zone(n) else try l.drawing(n, .{ .x = 0, .y = 0 }, 0);
    }
    if (l.edges.items.len == 0) return error.NoBoardEdge;
    return .{
        .source = source,
        .root = root,
        .rules = rules,
        .layers = l.layers.items,
        .nets = l.nets.items,
        .items = l.items.items,
        .zones = l.zones.items,
        .keepouts = l.keepouts.items,
        .edges = l.edges.items,
        .footprints = l.footprints.items,
        .depths = try layerDepths(arena, root, l.layers.items),
    };
}
/// Without one, nobody knows how deep the layers are.
pub fn hasStackup(root: Node) bool {
    return (root.child("setup") orelse return false).child("stackup") != null;
}

/// From the stackup if the board has one. Otherwise the layers are taken to be evenly spaced.
fn layerDepths(arena: std.mem.Allocator, root: Node, layers: []const Layer) ![]const f64 {
    const out = try arena.alloc(f64, layers.len);
    const total = (if (root.child("general")) |g| try g.childNum("thickness") else null) orelse 1.6;
    for (out, 0..) |*d, i| d.* = total * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(@max(1, layers.len - 1)));
    const stackup = (root.child("setup") orelse return out).child("stackup") orelse return out;
    const from_stackup = try arena.alloc(f64, layers.len);
    var found: usize = 0;
    var depth: f64 = 0;
    for (stackup.items) |n| if (n.is("layer")) {
        var thickness: f64 = 0;
        for (n.items) |c| if (c.is("thickness")) {
            thickness += try c.num(1);
        };
        // Mask and silkscreen come first, but only distances between layers matter.
        for (layers, from_stackup) |layer, *d| if (std.mem.eql(u8, layer.name, n.str(1) orelse "")) {
            d.* = depth + thickness / 2;
            found += 1;
        };
        depth += thickness;
    };
    return if (found == layers.len) from_stackup else out;
}

pub fn classOf(b: Board, net: u16) Rules.Class {
    return b.rules.classes[b.nets[net].class];
}

/// The smallest convex outline around some points. If that takes too many corners, a box.
fn hull(arena: std.mem.Allocator, pts: []Point) ![]const Point {
    if (pts.len < 3) return &.{};
    std.mem.sort(Point, pts, {}, struct {
        fn f(_: void, a: Point, b: Point) bool {
            return if (a.x == b.x) a.y < b.y else a.x < b.x;
        }
    }.f);
    const out = try arena.alloc(Point, 2 * pts.len);
    var n: usize = 0;
    for ([_]bool{ false, true }) |back| {
        const first = n;
        for (0..pts.len) |i| {
            const p = pts[if (back) pts.len - 1 - i else i];
            while (n >= first + 2) : (n -= 1) {
                const a = out[n - 2];
                const b = out[n - 1];
                if ((b.x - a.x) * (p.y - a.y) - (b.y - a.y) * (p.x - a.x) > 1e-12) break;
            }
            out[n] = p;
            n += 1;
        }
        n -= 1; // the next half starts with it
    }
    if (n < 3) return &.{};
    if (n <= max_court) return out[0..n];
    var box: geom.Box = .{};
    for (pts) |p| box.include(p, 0);
    return arena.dupe(Point, &.{ .{ .x = box.x0, .y = box.y0 }, .{ .x = box.x1, .y = box.y0 }, .{ .x = box.x1, .y = box.y1 }, .{ .x = box.x0, .y = box.y1 } });
}

fn xy(n: Node) !Point {
    return .{ .x = try n.num(1), .y = try n.num(2) };
}
fn xyOf(n: Node, name: []const u8) !Point {
    return xy(n.child(name) orelse return error.MissingPoint);
}
fn joinOf(n: Node) !?PourJoin {
    const v = try n.childNum("zone_connect") orelse return null;
    return if (v == 0) .none else if (v == 2) .solid else .thermal;
}
/// Rectangle whose corners are rounded by `r`.
fn rect(arena: std.mem.Allocator, c: Point, size: Point, angle: f64, r: f64) !Shape {
    const x = size.x / 2 - r;
    const y = size.y / 2 - r;
    const pts = try arena.dupe(Point, &.{ .{ .x = -x, .y = -y }, .{ .x = x, .y = -y }, .{ .x = x, .y = y }, .{ .x = -x, .y = y } });
    for (pts) |*p| p.* = p.rotate(angle).add(c);
    return .{ .pts = pts, .r = r };
}
/// Oval: the ends of the longer side are half circles.
fn stadium(arena: std.mem.Allocator, c: Point, size: Point, angle: f64) !Shape {
    const r = @min(size.x, size.y) / 2;
    if (size.x == size.y) return .{ .pts = try arena.dupe(Point, &.{c}), .r = r };
    const h: Point = .{ .x = size.x / 2 - r, .y = size.y / 2 - r };
    const pts = try arena.dupe(Point, &.{ h.rotate(angle).add(c), (Point{ .x = -h.x, .y = -h.y }).rotate(angle).add(c) });
    return .{ .pts = pts, .r = r };
}
