//! The board on a grid: which net, if any, may put copper at each point. This part never
//! changes during routing, so all attempts share it.
const std = @import("std");
const geom = @import("geom.zig");
const Board = @import("Board.zig");
const Config = @import("Config.zig");
const Point = geom.Point;
const Shape = geom.Shape;
const Space = @This();

/// Owner of a point that no net may use.
pub const blocked = std.math.maxInt(u16);

/// One kind of copper: a track or via of some net class, or a pour. A grid point is
/// free for a kind if its copper, centred there, keeps every clearance.
pub const Kind = struct {
    what: enum { track, via, pour },
    /// Half the width of the copper.
    r: f64,
    clearance: f64,
    drill_r: f64 = 0,
};
/// The net's copper areas. `cells` and `terminal` are per node; `terminal` is the index
/// of the net's terminal there plus one, or 0.
pub const Pour = struct { net: u16, kind: usize, cells: []Cell, terminal: []u16 };
pub const Cell = enum(u8) { none, pour, pad };
/// Copper that is already in one piece, as grid nodes.
pub const Terminal = struct { nodes: []const u32 };
/// Joins a pad to the grid when no grid point lies inside it.
pub const Stub = struct { node: u32, to: Point };

board: *const Board,
config: *const Config,
grid: f64,
origin: Point,
w: u32,
h: u32,
/// Grid points per layer.
area: u32,
layer_cost: []const f32,
routable: []const bool,
kinds: []const Kind,
/// Nets that are not to be routed.
skip: []const bool,
/// Owner per kind: 0 is free, `blocked` is nobody's. Via kinds have one layer only.
own: []const []u16,
/// Indexed by net class.
track_kind: []const usize,
/// Track at 60% of full width, or the same as `track_kind` if that would be about as
/// narrow as `neck_kind`.
mid_kind: []const usize,
via_kind: []const usize,
/// Narrowed track. The same as `track_kind` for classes that are narrow already.
neck_kind: []const usize,
/// Smallest via. The same as `via_kind` if that is no bigger.
small_kind: []const usize,
pours: []const Pour,
terminals: []const []const Terminal,
stubs: std.AutoHashMapUnmanaged(u32, Point),

/// With `only`, all other nets are left as they are.
pub fn init(arena: std.mem.Allocator, board: *const Board, config: *const Config, only: ?[]const u16) !Space {
    const g = config.grid_mm;
    var box: geom.Box = .{};
    for (board.edges) |e| for (e.pts) |p| box.include(p, 0);
    const shift = finePitchShift(board.items, g);
    const origin: Point = .{ .x = (@floor(box.x0 / g) - 2) * g + shift.x, .y = (@floor(box.y0 / g) - 2) * g + shift.y };
    const w: u32 = @intFromFloat(@ceil((box.x1 - origin.x) / g) + 3);
    const h: u32 = @intFromFloat(@ceil((box.y1 - origin.y) / g) + 3);
    const layers = board.layers.len;
    if (@as(u64, w) * h * layers > 1 << 30) return error.GridTooFine;

    const layer_cost = try arena.alloc(f32, layers);
    const routable = try arena.alloc(bool, layers);
    for (board.layers, layer_cost, routable) |l, *cost, *route| {
        cost.* = 1;
        route.* = l.signal;
        for (config.layers) |c| if (std.mem.eql(u8, c.name, l.name)) {
            cost.* = c.cost;
            route.* = c.route;
        };
    }
    for (config.layers) |c| {
        for (board.layers) |l| {
            if (std.mem.eql(u8, c.name, l.name)) break;
        } else return error.UnknownLayer;
    }

    const skip = try arena.alloc(bool, board.nets.len);
    // Classes that no routed net uses need no grid of their own, which saves memory.
    const used = try arena.alloc(bool, board.rules.classes.len);
    @memset(used, false);
    for (skip, board.nets, 0..) |*sk, net, i| {
        sk.* = i == Board.no_net or (only != null and std.mem.indexOfScalar(u16, only.?, @intCast(i)) == null);
        for (config.skip_nets) |name| if (std.mem.eql(u8, name, net.name)) {
            sk.* = true;
        };
        if (!sk.*) used[net.class] = true;
    }

    var kinds: std.ArrayList(Kind) = .empty;
    const track_kind = try arena.alloc(usize, board.rules.classes.len);
    const via_kind = try arena.alloc(usize, board.rules.classes.len);
    const neck_kind = try arena.alloc(usize, board.rules.classes.len);
    const mid_kind = try arena.alloc(usize, board.rules.classes.len);
    const small_kind = try arena.alloc(usize, board.rules.classes.len);
    const neck = @max(board.rules.min_track, if (config.neck_mm > 0) config.neck_mm else board.rules.classes[0].track);
    for (board.rules.classes, used, track_kind, mid_kind, via_kind, neck_kind, small_kind) |c, u, *t, *mid, *v, *n, *m| {
        for ([_]*usize{ t, mid, v, n, m }) |k| k.* = 0;
        if (!u) continue;
        t.* = try kindIndex(arena, &kinds, .{ .what = .track, .r = c.track / 2, .clearance = c.clearance });
        v.* = try kindIndex(arena, &kinds, .{ .what = .via, .r = c.via / 2, .clearance = c.clearance, .drill_r = c.drill / 2 });
        n.* = try kindIndex(arena, &kinds, .{ .what = .track, .r = @min(neck, c.track) / 2, .clearance = c.clearance });
        mid.* = if (0.6 * c.track > 1.2 * neck) try kindIndex(arena, &kinds, .{ .what = .track, .r = 0.3 * c.track, .clearance = c.clearance }) else t.*;
        const small = config.small_vias and board.rules.min_via < c.via and board.rules.min_drill <= c.drill;
        m.* = if (small) try kindIndex(arena, &kinds, .{ .what = .via, .r = board.rules.min_via / 2, .clearance = c.clearance, .drill_r = board.rules.min_drill / 2 }) else v.*;
    }
    var pours: std.ArrayList(Pour) = .empty;
    for (1..board.nets.len) |net| {
        if (skip[net]) continue;
        var k: Kind = .{ .what = .pour, .r = 0, .clearance = 0 };
        for (board.zones) |z| if (z.net == net) {
            // KiCad draws round corners as short straight lines, which loses a little width.
            k.r = @max(k.r, z.min_thickness / 2 + 0.01);
            k.clearance = @max(k.clearance, z.clearance, board.classOf(z.net).clearance);
        };
        if (k.r == 0) continue;
        const cells = try arena.alloc(Cell, w * h * layers);
        @memset(cells, .none);
        const terminal = try arena.alloc(u16, cells.len);
        @memset(terminal, 0);
        try pours.append(arena, .{ .net = @intCast(net), .kind = try kindIndex(arena, &kinds, k), .cells = cells, .terminal = terminal });
    }

    const own = try arena.alloc([]u16, kinds.items.len);
    for (own, kinds.items) |*o, k| {
        o.* = try arena.alloc(u16, if (k.what == .via) w * h else w * h * layers);
        @memset(o.*, 0);
    }
    var s: Space = .{
        .board = board,
        .config = config,
        .grid = g,
        .origin = origin,
        .w = w,
        .h = h,
        .area = w * h,
        .layer_cost = layer_cost,
        .routable = routable,
        .kinds = kinds.items,
        .skip = skip,
        .own = own,
        .track_kind = track_kind,
        .via_kind = via_kind,
        .neck_kind = neck_kind,
        .mid_kind = mid_kind,
        .small_kind = small_kind,
        .pours = pours.items,
        .terminals = &.{},
        .stubs = .empty,
    };
    try s.markOutside(arena);
    s.markCopper();
    for (s.pours) |p| s.markPour(p);
    try s.findTerminals(arena);
    return s;
}

/// How far to move the grid so that its lines run through the middle of as many
/// fine-pitch pads as possible. Between such pads a few hundredths of a mm decide
/// whether a track or via fits.
fn finePitchShift(items: []const Board.Item, g: f64) Point {
    const steps = 20;
    var votes: [2][steps]u32 = @splat(@splat(0));
    for (items) |i| {
        if (i.kind != .pad or i.hole != null or @min(i.size.x, i.size.y) > 0.35) continue;
        // Only the position across the pad matters, and only if it isn't at an angle.
        const across: Point = if (i.size.x < i.size.y) .{ .x = 1, .y = 0 } else .{ .x = 0, .y = 1 };
        const dir = across.rotate(i.angle);
        const axis: usize = if (@abs(dir.x) > 0.999) 0 else if (@abs(dir.y) > 0.999) 1 else continue;
        const v = if (axis == 0) i.pos.x else i.pos.y;
        const part = @round((v / g - @floor(v / g)) * steps);
        votes[axis][@as(usize, @intFromFloat(part)) % steps] += 1;
    }
    var out: [2]f64 = undefined;
    for (votes, &out) |v, *o| o.* = @as(f64, @floatFromInt(std.mem.indexOfMax(u32, &v))) * g / steps;
    return .{ .x = out[0], .y = out[1] };
}

fn kindIndex(arena: std.mem.Allocator, kinds: *std.ArrayList(Kind), k: Kind) !usize {
    for (kinds.items, 0..) |o, i| if (std.meta.eql(o, k)) return i;
    try kinds.append(arena, k);
    return kinds.items.len - 1;
}

pub fn point(s: Space, node: u32) Point {
    const i = node % s.area;
    return s.at(i % s.w, i / s.w);
}
fn at(s: Space, x: u32, y: u32) Point {
    return .{ .x = s.origin.x + @as(f64, @floatFromInt(x)) * s.grid, .y = s.origin.y + @as(f64, @floatFromInt(y)) * s.grid };
}

/// How far copper is reduced from the net class's size. Vias are never `mid`.
pub const Size = enum(u8) { full, mid, narrow };

pub fn trackKind(s: Space, class: usize, size: Size) usize {
    return switch (size) {
        .full => s.track_kind[class],
        .mid => s.mid_kind[class],
        .narrow => s.neck_kind[class],
    };
}
pub fn width(s: Space, net: u16, size: Size) f64 {
    return 2 * s.kinds[s.trackKind(s.board.nets[net].class, size)].r;
}

pub fn viaKind(s: Space, net: u16, size: Size) Kind {
    const class = s.board.nets[net].class;
    return s.kinds[(if (size == .narrow) s.small_kind else s.via_kind)[class]];
}

/// Visits the grid points closer to `shape` than `reach`.
///
/// Copper runs in straight lines between grid points, and halfway along a diagonal it is
/// closer to a round object than at either end. Around corners, `reach` grows to allow for that.
pub fn near(s: Space, shape: Shape, reach: f64) Near {
    const half_step2 = s.grid * s.grid / 2;
    const b = shape.box();
    const r = @sqrt(reach * reach + half_step2);
    const x0 = clampIndex((b.x0 - r - s.origin.x) / s.grid, s.w);
    const y0 = clampIndex((b.y0 - r - s.origin.y) / s.grid, s.h);
    return .{
        .s = s,
        .shape = shape,
        .flat = reach - 1e-6,
        .round = r - 1e-6,
        .x0 = x0,
        .x1 = clampIndex((b.x1 + r - s.origin.x) / s.grid + 1, s.w),
        .y1 = clampIndex((b.y1 + r - s.origin.y) / s.grid + 1, s.h),
        .x = x0,
        .y = y0,
    };
}
fn clampIndex(v: f64, n: u32) u32 {
    return @intFromFloat(std.math.clamp(@floor(v), 0, @as(f64, @floatFromInt(n - 1))));
}
pub const Near = struct {
    s: Space,
    shape: Shape,
    flat: f64,
    round: f64,
    x0: u32,
    x1: u32,
    y1: u32,
    x: u32,
    y: u32,
    /// Part of row `y` still to visit ends here.
    row_end: u32 = 0,
    in_row: bool = false,

    /// Narrows a row to the part a slanted track can reach. Its box is mostly empty.
    fn startRow(n: *Near) void {
        n.in_row = true;
        n.x = n.x0;
        n.row_end = n.x1;
        if (n.shape.pts.len != 2) return;
        const a = n.shape.pts[0];
        const d = n.shape.pts[1].sub(a);
        if (@abs(d.y) < 1e-6) return;
        const mid = a.x + (n.s.at(0, n.y).y - a.y) * d.x / d.y;
        const half = (n.round + n.shape.r) * d.len() / @abs(d.y);
        n.x = @max(n.x0, clampIndex((mid - half - n.s.origin.x) / n.s.grid, n.s.w));
        n.row_end = @min(n.x1, clampIndex((mid + half - n.s.origin.x) / n.s.grid + 1, n.s.w));
    }

    pub fn next(n: *Near) ?u32 {
        while (n.y <= n.y1) {
            if (!n.in_row) n.startRow();
            if (n.x > n.row_end) {
                n.in_row = false;
                n.y += 1;
                continue;
            }
            const x = n.x;
            const y = n.y;
            n.x += 1;
            const d = n.shape.distance(n.s.at(x, y));
            if (d.d < if (d.round) n.round else n.flat) return y * n.s.w + x;
        }
        return null;
    }
};

/// Centre-to-edge distance that `kind` must keep from other copper of half-width `r`.
pub fn reachFrom(s: Space, kind: Kind, r: f64, clearance: f64, drill_r: f64) f64 {
    var reach = r + kind.r + @max(clearance, kind.clearance);
    if (drill_r > 0) reach = @max(reach, drill_r + s.board.rules.hole_clearance + kind.r);
    if (kind.drill_r > 0) reach = @max(reach, r + s.board.rules.hole_clearance + kind.drill_r);
    if (drill_r > 0 and kind.drill_r > 0) reach = @max(reach, drill_r + kind.drill_r + s.board.rules.hole_to_hole);
    return reach;
}

fn claim(s: Space, k: usize, layers: Board.LayerSet, shape: Shape, reach: f64, net: u16) void {
    if (reach <= 0) return;
    var it = s.near(shape, reach);
    while (it.next()) |i| {
        if (s.kinds[k].what == .via) {
            take(&s.own[k][i], net);
        } else {
            var l = layers.iterator(.{});
            while (l.next()) |layer| take(&s.own[k][layer * s.area + i], net);
        }
    }
}
fn take(c: *u16, net: u16) void {
    c.* = if (net != 0 and (c.* == 0 or c.* == net)) net else blocked;
}

fn allLayers(s: Space) Board.LayerSet {
    var set: Board.LayerSet = .empty;
    for (0..s.board.layers.len) |i| set.set(i);
    return set;
}

fn markOutside(s: Space, arena: std.mem.Allocator) !void {
    var cuts: std.ArrayList(f64) = .empty;
    for (0..s.h) |y| {
        const py = s.at(0, @intCast(y)).y + 1e-7;
        cuts.clearRetainingCapacity();
        for (s.board.edges) |e| {
            const a = e.pts[0];
            const b = e.pts[1];
            if ((a.y > py) != (b.y > py)) try cuts.append(arena, a.x + (b.x - a.x) * (py - a.y) / (b.y - a.y));
        }
        for (0..s.w) |x| {
            const px = s.at(@intCast(x), 0).x;
            var inside = false;
            for (cuts.items) |c| if (c > px) {
                inside = !inside;
            };
            if (inside) continue;
            const i = y * s.w + x;
            for (s.own, s.kinds) |o, k| {
                for (0..if (k.what == .via) 1 else s.board.layers.len) |l| o[l * s.area + i] = blocked;
            }
        }
    }
    for (s.kinds, 0..) |kind, k| for (s.board.edges) |e|
        s.claim(k, s.allLayers(), e, kind.r + s.board.rules.edge_clearance, blocked);
}

fn markCopper(s: Space) void {
    const rules = s.board.rules;
    for (s.kinds, 0..) |kind, k| {
        for (s.board.items) |item| {
            const clearance = @max(item.clearance, s.board.classOf(item.net).clearance);
            for (item.shapes) |shape| {
                s.claim(k, item.layers, shape, s.reachFrom(kind, 0, clearance, 0), item.net);
                // A via in a surface pad would let solder run down the hole.
                if (kind.what == .via and item.kind == .pad and item.hole == null) s.claim(k, item.layers, shape, kind.r, blocked);
            }
            if (item.hole) |hole| {
                s.claim(k, s.allLayers(), hole.shape, kind.r + rules.hole_clearance, if (hole.plated) item.net else blocked);
                if (kind.what == .via) s.claim(k, s.allLayers(), hole.shape, kind.drill_r + rules.hole_to_hole, blocked);
            }
        }
        for (s.board.keepouts) |z| {
            const applies = switch (kind.what) {
                .track => z.tracks,
                .via => z.vias,
                .pour => z.pour,
            };
            if (applies) s.claim(k, z.layers, .{ .pts = z.outline }, kind.r, blocked);
        }
    }
}

fn markPour(s: Space, pour: Pour) void {
    const kind = s.kinds[pour.kind];
    const b = s.board;
    for (b.zones) |z| if (z.net == pour.net) {
        // Fill the outline, less a border of half the minimum width.
        var it = s.near(.{ .pts = z.outline }, s.grid / 1000);
        while (it.next()) |i| {
            const p = s.point(i);
            var border = std.math.inf(f64);
            for (z.outline, 0..) |a, j|
                border = @min(border, (Shape{ .pts = &.{ a, z.outline[(j + 1) % z.outline.len] } }).distance(p).d);
            if (border < kind.r) continue;
            var l = z.layers.iterator(.{});
            while (l.next()) |layer| pour.cells[layer * s.area + i] = .pour;
        }
    };
    // Other pours with a higher priority push this one back.
    for (b.zones) |other| if (other.net != pour.net) {
        for (b.zones) |z| if (z.net == pour.net and z.priority < other.priority) {
            const both = z.layers.intersectWith(other.layers);
            if (both.count() > 0) s.paint(pour, both, .{ .pts = other.outline }, kind.r + @max(kind.clearance, other.clearance), .none, .none);
        };
    };
    // Pads joined by thermal spokes: clear a gap round each, then draw the spokes.
    for ([_]enum { gaps, spokes, pads }{ .gaps, .spokes, .pads }) |step| {
        for (b.items) |item| if (item.net == pour.net and item.kind == .pad) {
            var l = item.layers.iterator(.{});
            while (l.next()) |layer| {
                var only: Board.LayerSet = .empty;
                only.set(layer);
                const z = for (b.zones) |z| {
                    if (z.net == pour.net and z.layers.isSet(layer) and geom.insidePolygon(z.outline, item.pos)) break z;
                } else continue;
                const join: Board.PourJoin = item.join orelse switch (z.join) {
                    .none => .none,
                    .solid => .solid,
                    .thermal => .thermal,
                    .thermal_holes_only => if (item.hole != null) .thermal else .solid,
                };
                switch (step) {
                    .gaps => if (join != .solid) for (item.shapes) |shape| s.paint(pour, only, shape, z.thermal_gap + kind.r, .none, .none),
                    .spokes => if (join == .thermal) {
                        // Long enough for either side of the pad; the pour swallows the rest.
                        const n = @max(item.size.x, item.size.y) / 2 + z.thermal_gap + kind.r + s.grid;
                        for ([_]Point{ .{ .x = n, .y = 0 }, .{ .x = -n, .y = 0 }, .{ .x = 0, .y = n }, .{ .x = 0, .y = -n } }) |end|
                            s.paint(pour, only, .{ .pts = &.{ item.pos, item.pos.add(end.rotate(item.angle + item.spoke_angle)) } }, s.grid * 0.75, .pour, .pour);
                    },
                    .pads => for (item.shapes) |shape| s.paint(pour, only, shape, s.grid / 1000, .pad, .pad),
                }
            }
        };
    }
    // Other nets' pads, holes and the board edge never move, so take them out now.
    for (pour.cells, s.own[pour.kind]) |*c, o| if (c.* == .pour and o != 0 and o != pour.net) {
        c.* = .none;
    };
}
fn paint(s: Space, pour: Pour, layers: Board.LayerSet, shape: Shape, reach: f64, on_empty: Cell, on_pour: Cell) void {
    var it = s.near(shape, reach);
    while (it.next()) |i| {
        var l = layers.iterator(.{});
        while (l.next()) |layer| {
            const c = &pour.cells[layer * s.area + i];
            c.* = if (c.* == .none) on_empty else on_pour;
        }
    }
}

fn findTerminals(s: *Space, arena: std.mem.Allocator) !void {
    const b = s.board;
    const all = try arena.alloc([]const Terminal, b.nets.len);
    for (all, 0..) |*out, net| {
        out.* = &.{};
        if (net == Board.no_net) continue;
        var mine: std.ArrayList(Board.Item) = .empty;
        for (b.items) |i| if (i.net == net and i.shapes.len > 0) try mine.append(arena, i);
        // Group the items that already touch.
        const group = try arena.alloc(usize, mine.items.len);
        for (group, 0..) |*g, i| g.* = i;
        for (mine.items, 0..) |x, i| for (mine.items[0..i], 0..) |y, j| {
            if (group[i] == group[j] or x.layers.intersectWith(y.layers).count() == 0) continue;
            if (!touch(x, y) and !touch(y, x)) continue;
            const from = group[i];
            for (group) |*g| if (g.* == from) {
                g.* = group[j];
            };
        };
        var terms: std.ArrayList(Terminal) = .empty;
        for (0..mine.items.len) |g| {
            var nodes: std.ArrayList(u32) = .empty;
            for (mine.items, group) |item, ig| if (ig == g) try s.addNodes(arena, &nodes, item);
            if (nodes.items.len > 0) try terms.append(arena, .{ .nodes = nodes.items });
        }
        out.* = terms.items;
    }
    s.terminals = all;
    for (s.pours) |p| for (all[p.net], 1..) |t, i| for (t.nodes) |node| {
        p.terminal[node] = @intCast(i);
    };
}
/// Can a track of the net, narrowed if need be, start anywhere on this copper?
pub fn reachable(s: Space, net: u16, t: Terminal) bool {
    const own = s.own[s.neck_kind[s.board.nets[net].class]];
    for (t.nodes) |n| if (own[n] == 0 or own[n] == net) return true;
    return false;
}
fn touch(a: Board.Item, b: Board.Item) bool {
    for (a.shapes) |x| for (b.shapes) |y| for (x.pts) |p| {
        if (y.distance(p).d <= x.r + 1e-6) return true;
    };
    return false;
}
fn addNodes(s: *Space, arena: std.mem.Allocator, nodes: *std.ArrayList(u32), item: Board.Item) !void {
    const before = nodes.items.len;
    for (item.shapes) |shape| {
        var it = s.near(shape, s.grid / 1000);
        while (it.next()) |i| {
            if (!shape.contains(s.point(i))) continue;
            var l = item.layers.iterator(.{});
            while (l.next()) |layer| try nodes.append(arena, @intCast(layer * s.area + i));
        }
    }
    if (nodes.items.len > before) return;
    const p = item.shapes[0].pts[0];
    const x = clampIndex((p.x - s.origin.x) / s.grid + 0.5, s.w);
    const y = clampIndex((p.y - s.origin.y) / s.grid + 0.5, s.h);
    var l = item.layers.iterator(.{});
    while (l.next()) |layer| {
        const node: u32 = @intCast(layer * s.area + y * s.w + x);
        try nodes.append(arena, node);
        try s.stubs.put(arena, node, p);
    }
}
