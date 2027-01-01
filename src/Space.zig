//! The board on a grid: which net, if any, may put copper at each point. This part never
//! changes during routing, so all attempts share it.
const std = @import("std");
const geom = @import("geom.zig");
const Rules = @import("Rules.zig");
const Board = @import("Board.zig");
const Config = @import("Config.zig");
const pages = @import("pages.zig");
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
    /// Layers this copper can be on. Nothing is recorded for the others.
    layers: Board.LayerSet,
    /// Both tracks of a differential pair and the gap between them, as one wide track.
    pair: bool = false,
};
/// The net's copper areas. `cells` and `terminal` are per node; `terminal` is the index
/// of the net's terminal there plus one, or 0.
pub const Pour = struct {
    net: u16,
    kind: usize,
    cells: []Cell,
    terminal: []u16,
    /// In the order of their pads.
    spokes: []Spoke = &.{},
    /// Their numbers, in the order of their tips.
    by_tip: []const u32 = &.{},

    pub fn spokesOf(p: Pour, terminal: usize) []const Spoke {
        const range = std.sort.equalRange(Spoke, p.spokes, terminal, struct {
            fn f(x: usize, y: Spoke) std.math.Order {
                return std.math.order(x, y.terminal);
            }
        }.f);
        return p.spokes[range[0]..range[1]];
    }
    pub fn spokesAt(p: Pour, tip: u32) []const u32 {
        const Key = struct { spokes: []const Spoke, tip: u32 };
        const range = std.sort.equalRange(u32, p.by_tip, Key{ .spokes = p.spokes, .tip = tip }, struct {
            fn f(x: Key, y: u32) std.math.Order {
                return std.math.order(x.tip, x.spokes[y].tip);
            }
        }.f);
        return p.by_tip[range[0]..range[1]];
    }
};
/// Joins a pad to the pour across the gap round it. KiCad leaves it out if it doesn't end in the
/// pour, so it only counts while no track is in its way or at its tip.
pub const Spoke = struct { item: u32, terminal: usize = 0, tip: u32, way: []const u32 };
/// A `tip` is a part of the pour where a spoke ends.
pub const Cell = enum(u8) { none, pour, tip, pad };
/// Copper that is already in one piece, as grid nodes.
pub const Terminal = struct {
    nodes: []const u32,
    /// References of the parts whose pads these are.
    parts: []const []const u8 = &.{},
    /// The copper it is made of.
    items: []const Board.Item = &.{},
};
pub const Order = struct { stops: []const u32 = &.{}, stub_mm: f64 = 0 };
/// The layers a net's tracks have to stay on. Around pads that lie on none of them, they may run
/// on the pad's layers too.
pub const Limit = struct {
    layers: Board.LayerSet,
    stub_mm: f64,
    pads: []const Pad,

    const Pad = struct { box: geom.Box, layers: Board.LayerSet };
};
/// Joins a pad to the grid when no grid point lies inside it.
pub const Stub = struct { node: u32, to: Point };

board: *const Board,
config: *const Config,
grid: f64,
origin: Point,
/// How far the grid was moved to suit the pads.
shift: Point,
w: u32,
h: u32,
/// Grid points per layer.
area: u32,
layer_cost: []const f32,
/// What 1 mm of track counts per layer when nets are matched, and 1 mm of via: 1, or the time it
/// takes in units of `ps_per_mm`.
pace: []const f64,
via_pace: f64,
/// The average of the layers with tracks. 0 if nets are matched by length.
ps_per_mm: f64,
routable: []const bool,
/// Per net. Null if it may use all layers for tracks.
limits: []?Limit,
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
/// The other net of a differential pair, or 0.
mate: []const u16,
/// For classes with a pair: both tracks as one, and one of them.
pair_kind: []const usize,
lead_kind: []const usize,
/// How far from its pads a net may be narrowed, per net class.
narrow_within: []const f64,
pours: []Pour,
terminals: []const []const Terminal,
/// Per net: the terminals to visit in turn, if that was asked for.
orders: []const Order = &.{},
/// Boxes around each net's pads.
pads: []const []const geom.Box,
stubs: std.AutoHashMapUnmanaged(u32, Point),

/// With `only`, all other nets are left as they are, and the grid covers just the part of
/// the board around those nets.
pub fn init(arena: std.mem.Allocator, board: *const Board, config: *const Config, only: ?[]const u16) !Space {
    return build(arena, board, config, only, null, try bestShift(arena, board, config, only), false);
}
/// How far to move the grid so that the most pads can be reached.
pub fn bestShift(arena: std.mem.Allocator, board: *const Board, config: *const Config, only: ?[]const u16) !Point {
    const shifts = try gridShifts(arena, board.items, config.grid_mm);
    var best: struct { shift: Point, trapped: usize } = .{ .shift = shifts[0], .trapped = std.math.maxInt(usize) };
    if (shifts.len > 1) for (shifts) |shift| {
        var temp: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer temp.deinit();
        var s = try build(temp.allocator(), board, config, only, null, shift, true);
        defer s.deinit();
        const trapped = try s.countTrapped(temp.allocator());
        if (trapped < best.trapped) best = .{ .shift = shift, .trapped = trapped };
    };
    return best.shift;
}

/// With a shift that is known to suit the board.
pub fn initShifted(arena: std.mem.Allocator, board: *const Board, config: *const Config, shift: Point) !Space {
    return build(arena, board, config, null, null, shift, false);
}
/// Finds typing errors in the names of nets and pads. Only for whole boards, as a window lacks most.
pub fn checkNames(board: *const Board, config: *const Config) !void {
    for (config.match) |m| for (m.offsets) |o| {
        for (board.nets) |n| {
            if (std.mem.eql(u8, n.name, o.net)) break;
        } else return error.UnknownNet;
    };
    for (config.only_layers) |o| for (o.nets) |glob| {
        for (board.nets) |n| {
            if (Rules.globMatch(glob, n.name)) break;
        } else return error.UnknownNet;
    };
    for (config.pad_delays) |d| {
        for (board.items) |x| {
            if (x.isPad(d.pad)) break;
        } else return error.UnknownPad;
    }
}

/// Just a part of the board, for nets that lie within it. Grid points are where they would be
/// for the whole board.
pub fn initWindow(arena: std.mem.Allocator, board: *const Board, config: *const Config, only: []const u16, window: geom.Box, shift: Point) !Space {
    return build(arena, board, config, only, window, shift, false);
}

pub fn deinit(s: *Space) void {
    for (s.own) |o| pages.free(u16, o);
    for (s.pours) |p| {
        pages.free(Cell, p.cells);
        pages.free(u16, p.terminal);
    }
}

/// How far beyond its own pads a net in `only` may wander.
const margin_mm = 8;

/// A `trial` has only what `countTrapped` needs, and leaves out the nets with a pour.
fn build(arena: std.mem.Allocator, board: *const Board, config: *const Config, only: ?[]const u16, window: ?geom.Box, shift: Point, trial: bool) !Space {
    const g = config.grid_mm;
    var box: geom.Box = .{};
    for (board.edges) |e| for (e.pts) |p| box.include(p, 0);
    if (only) |nets| {
        var part: geom.Box = window orelse .{};
        if (window == null) for (board.items) |i| if (std.mem.indexOfScalar(u16, nets, i.net) != null) {
            for (i.shapes) |shape| for (shape.pts) |p| part.include(p, shape.r + margin_mm);
        };
        box = .{ .x0 = @max(box.x0, part.x0), .y0 = @max(box.y0, part.y0), .x1 = @min(box.x1, part.x1), .y1 = @min(box.y1, part.y1) };
    }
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
    const pace = try arena.alloc(f64, layers);
    @memset(pace, 1);
    var via_pace: f64 = 1;
    var average: f64 = 0;
    if (config.timed()) {
        var count: f64 = 0;
        for (board.layers, routable, pace) |l, route, *p| {
            p.* = 0;
            for (config.layers) |c| if (std.mem.eql(u8, c.name, l.name)) {
                p.* = c.ps_per_mm orelse 0;
            };
            if (!route) continue;
            if (p.* == 0) return error.LayerWithoutSpeed;
            average += p.*;
            count += 1;
        }
        average /= @max(1, count);
        for (pace) |*p| p.* = if (p.* == 0) 1 else p.* / average;
        if (config.via_ps_per_mm) |v| via_pace = v / average;
    }

    var all: Board.LayerSet = .empty;
    var tracks: Board.LayerSet = .empty;
    for (routable, 0..) |route, l| {
        all.set(l);
        if (route) tracks.set(l);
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
        if (trial) for (board.zones) |z| if (z.net == i) {
            sk.* = true;
        };
        if (!sk.*) used[net.class] = true;
    }

    const limits = try findLimits(arena, board, config, skip, routable);
    const mate = try arena.alloc(u16, board.nets.len);
    @memset(mate, 0);
    const paired = try arena.alloc(bool, board.rules.classes.len);
    @memset(paired, false);
    if (!trial) try findPairs(arena, board, config, skip, mate);
    for (mate, board.nets) |m, net| if (m != 0) {
        paired[net.class] = true;
    };
    const narrow_within = try arena.alloc(f64, board.rules.classes.len);
    @memset(narrow_within, std.math.inf(f64));
    for (config.classes) |c| {
        for (board.rules.classes, narrow_within) |k, *n| {
            if (!std.mem.eql(u8, k.name, c.name)) continue;
            n.* = c.narrow_within_mm;
            break;
        } else return error.UnknownNetClass;
    }

    var kinds: std.ArrayList(Kind) = .empty;
    const pair_kind = try arena.alloc(usize, board.rules.classes.len);
    const lead_kind = try arena.alloc(usize, board.rules.classes.len);
    const track_kind = try arena.alloc(usize, board.rules.classes.len);
    const via_kind = try arena.alloc(usize, board.rules.classes.len);
    const neck_kind = try arena.alloc(usize, board.rules.classes.len);
    const mid_kind = try arena.alloc(usize, board.rules.classes.len);
    const small_kind = try arena.alloc(usize, board.rules.classes.len);
    const neck = @max(board.rules.min_track, if (config.neck_mm > 0) config.neck_mm else board.rules.classes[0].track);
    for (board.rules.classes, used, track_kind, mid_kind, via_kind, neck_kind, small_kind) |c, u, *t, *mid, *v, *n, *m| {
        for ([_]*usize{ t, mid, v, n, m }) |k| k.* = 0;
        if (!u) continue;
        const small = config.small_vias and board.rules.min_via < c.via and board.rules.min_drill <= c.drill;
        // In a trial everything is as small as it gets.
        if (trial) {
            n.* = try kindIndex(arena, &kinds, .{ .what = .track, .layers = tracks, .r = @min(neck, c.track) / 2, .clearance = c.clearance });
            m.* = try kindIndex(arena, &kinds, .{ .what = .via, .layers = all, .r = (if (small) board.rules.min_via else c.via) / 2, .clearance = c.clearance, .drill_r = (if (small) board.rules.min_drill else c.drill) / 2 });
            continue;
        }
        t.* = try kindIndex(arena, &kinds, .{ .what = .track, .layers = tracks, .r = c.track / 2, .clearance = c.clearance });
        v.* = try kindIndex(arena, &kinds, .{ .what = .via, .layers = all, .r = c.via / 2, .clearance = c.clearance, .drill_r = c.drill / 2 });
        n.* = try kindIndex(arena, &kinds, .{ .what = .track, .layers = tracks, .r = @min(neck, c.track) / 2, .clearance = c.clearance });
        mid.* = if (0.6 * c.track > 1.2 * neck) try kindIndex(arena, &kinds, .{ .what = .track, .layers = tracks, .r = 0.3 * c.track, .clearance = c.clearance }) else t.*;
        m.* = if (small) try kindIndex(arena, &kinds, .{ .what = .via, .layers = all, .r = board.rules.min_via / 2, .clearance = c.clearance, .drill_r = board.rules.min_drill / 2 }) else v.*;
    }
    for (board.rules.classes, paired, pair_kind, lead_kind) |c, yes, *p, *l| {
        p.* = 0;
        l.* = 0;
        if (!yes) continue;
        // The outer track sticks out a little where the pair bends by 45 degrees.
        const half = (c.pair_width + c.pair_gap) / 2 / @cos(std.math.pi / 8.0) + c.pair_width / 2;
        p.* = try kindIndex(arena, &kinds, .{ .what = .track, .layers = tracks, .r = half, .clearance = c.clearance, .pair = true });
        l.* = try kindIndex(arena, &kinds, .{ .what = .track, .layers = tracks, .r = c.pair_width / 2, .clearance = c.clearance });
    }
    var pours: std.ArrayList(Pour) = .empty;
    for (1..board.nets.len) |net| {
        if (skip[net]) continue;
        var k: Kind = .{ .what = .pour, .layers = .empty, .r = 0, .clearance = 0 };
        for (board.zones) |z| if (z.net == net) {
            k.layers = k.layers.unionWith(z.layers);
            // KiCad draws round corners as short straight lines, which loses a little width.
            k.r = @max(k.r, z.min_thickness / 2 + 0.01);
            k.clearance = @max(k.clearance, z.clearance, board.classOf(z.net).clearance);
        };
        if (k.r == 0) continue;
        const cells = try pages.zeroed(Cell, w * h * layers);
        const terminal = try pages.zeroed(u16, cells.len);
        try pours.append(arena, .{ .net = @intCast(net), .kind = try kindIndex(arena, &kinds, k), .cells = cells, .terminal = terminal });
    }

    const own = try arena.alloc([]u16, kinds.items.len);
    for (own, kinds.items) |*o, k| o.* = try pages.zeroed(u16, if (k.what == .via) w * h else w * h * layers);
    var s: Space = .{
        .board = board,
        .config = config,
        .grid = g,
        .origin = origin,
        .shift = shift,
        .w = w,
        .h = h,
        .area = w * h,
        .layer_cost = layer_cost,
        .pace = pace,
        .via_pace = via_pace,
        .ps_per_mm = average,
        .routable = routable,
        .limits = limits,
        .kinds = kinds.items,
        .skip = skip,
        .own = own,
        .track_kind = track_kind,
        .via_kind = via_kind,
        .neck_kind = neck_kind,
        .mid_kind = mid_kind,
        .small_kind = small_kind,
        .mate = mate,
        .pair_kind = pair_kind,
        .lead_kind = lead_kind,
        .narrow_within = narrow_within,
        .pours = pours.items,
        .terminals = &.{},
        .pads = &.{},
        .stubs = .empty,
    };
    try s.markOutside(arena);
    s.markCopper();
    for (pours.items) |*p| p.spokes = try s.markPour(arena, p.*);
    try s.findTerminals(arena);
    return s;
}

/// Ways to move the grid that are worth a try. Two things need it in the right place:
/// - Fine-pitch pads want a grid line through their middle. Between such pads a few
///   hundredths of a mm decide whether a track or via fits.
/// - Ball grids want one halfway between the balls, the only place where a via fits.
fn gridShifts(arena: std.mem.Allocator, items: []const Board.Item, g: f64) ![]const Point {
    var pads: Votes = .{ .g = g };
    var gaps: Votes = .{ .g = g };
    for (items) |i| {
        if (i.kind != .pad or i.hole != null) continue;
        if (@abs(i.size.x - i.size.y) < 1e-6) {
            if (ballPitch(items, i)) |pitch| {
                gaps.add(0, i.pos.x + pitch / 2);
                gaps.add(1, i.pos.y + pitch / 2);
            }
        }
        if (@min(i.size.x, i.size.y) > 0.35) continue;
        // Only the position across the pad matters, and only if it isn't at an angle.
        const across: Point = if (i.size.x < i.size.y) .{ .x = 1, .y = 0 } else .{ .x = 0, .y = 1 };
        const dir = across.rotate(i.angle);
        if (@abs(dir.x) > 0.999) pads.add(0, i.pos.x) else if (@abs(dir.y) > 0.999) pads.add(1, i.pos.y);
    }
    var out: std.ArrayList(Point) = .empty;
    for ([_]Votes{ pads, gaps }) |x| for ([_]Votes{ pads, gaps }) |y| {
        const p: Point = .{ .x = x.winner(0), .y = y.winner(1) };
        for (out.items) |o| {
            if (o.sub(p).len() < 1e-6) break;
        } else try out.append(arena, p);
    };
    return out.items;
}
const Votes = struct {
    const steps = 20;
    g: f64,
    count: [2][steps]u32 = @splat(@splat(0)),

    fn add(v: *Votes, axis: usize, at_mm: f64) void {
        const part = @round((at_mm / v.g - @floor(at_mm / v.g)) * steps);
        v.count[axis][@as(usize, @intFromFloat(part)) % steps] += 1;
    }
    fn winner(v: Votes, axis: usize) f64 {
        const i = std.mem.indexOfMax(u32, &v.count[axis]);
        return @as(f64, @floatFromInt(i)) * v.g / steps;
    }
};
/// Distance to the next ball if this pad is part of a ball grid: one with the same pad
/// at the same distance in both directions.
fn ballPitch(items: []const Board.Item, ball: Board.Item) ?f64 {
    var next: [2]f64 = @splat(1.5);
    for (items) |o| {
        if (o.kind != .pad or o.hole != null or @abs(o.size.x - ball.size.x) > 1e-6 or @abs(o.size.y - ball.size.y) > 1e-6) continue;
        const d = o.pos.sub(ball.pos);
        if (@abs(d.y) < 1e-3 and @abs(d.x) > 1e-3) next[0] = @min(next[0], @abs(d.x));
        if (@abs(d.x) < 1e-3 and @abs(d.y) > 1e-3) next[1] = @min(next[1], @abs(d.y));
    }
    return if (next[0] < 1.5 and @abs(next[0] - next[1]) < 1e-3) next[0] else null;
}

/// How far a track must get from its pad to count as out in the open.
const escape_mm = 5;

/// Counts the pads that nothing can be connected to on this grid, even on an empty board.
fn countTrapped(s: Space, arena: std.mem.Allocator) !usize {
    var count: usize = 0;
    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    var todo: std.ArrayList(u32) = .empty;
    for (s.terminals, 0..) |terms, net| {
        if (terms.len < 2) continue;
        for (terms, 0..) |_, i| if (try s.isTrapped(arena, @intCast(net), i, &seen, &todo)) {
            count += 1;
        };
    }
    return count;
}
fn isTrapped(s: Space, arena: std.mem.Allocator, net: u16, term: usize, seen: *std.AutoHashMapUnmanaged(u32, void), todo: *std.ArrayList(u32)) !bool {
    const class = s.board.nets[net].class;
    const track = s.own[s.trackKind(net, .narrow)];
    const vias = s.own[s.small_kind[class]];
    const terms = s.terminals[net];
    const home = s.point(terms[term].nodes[0]);
    seen.clearRetainingCapacity();
    todo.clearRetainingCapacity();
    // Other pads of the net this close are as good as open space.
    var goals: std.ArrayList(u32) = .empty;
    for (terms, 0..) |t, i| if (i != term and s.point(t.nodes[0]).sub(home).len() < 2 * escape_mm) try goals.appendSlice(arena, t.nodes);
    for (terms[term].nodes) |n| if (s.routable[n / s.area] and (track[n] == 0 or track[n] == net)) try todo.append(arena, n);
    // The latest node goes first, so a pad in the open is done after a few steps.
    while (todo.pop()) |n| {
        if ((try seen.getOrPut(arena, n)).found_existing) continue;
        if (s.point(n).sub(home).len() > escape_mm or std.mem.indexOfScalar(u32, goals.items, n) != null) return false;
        const xy = n % s.area;
        if (vias[xy] == 0 or vias[xy] == net) for (s.routable, 0..) |ok, l| {
            const next: u32 = @intCast(l * s.area + xy);
            if (ok and (track[next] == 0 or track[next] == net)) try todo.append(arena, next);
        };
        const w: i64 = s.w;
        for ([_]i64{ 1, w + 1, w, w - 1, -1, -w - 1, -w, -w + 1 }) |d| {
            const next: u32 = @intCast(@as(i64, n) + d);
            if (track[next] == 0 or track[next] == net) try todo.append(arena, next);
        }
    }
    return true;
}

fn findPairs(arena: std.mem.Allocator, board: *const Board, config: *const Config, skip: []const bool, mate: []u16) !void {
    var ids: std.StringHashMapUnmanaged(u16) = .empty;
    for (board.nets, skip, 0..) |n, sk, i| if (!sk) try ids.put(arena, n.name, @intCast(i));
    for (config.pairs) |p| for (board.nets, skip, 0..) |n, sk, i| {
        if (sk or mate[i] != 0) continue;
        const at_p = std.mem.lastIndexOf(u8, n.name, p.p) orelse continue;
        const other = ids.get(try std.mem.concat(arena, u8, &.{ n.name[0..at_p], p.n, n.name[at_p + p.p.len ..] })) orelse continue;
        const has_pour = for (board.zones) |z| {
            if (z.net == i or z.net == other) break true;
        } else false;
        if (other == i or mate[other] != 0 or has_pour or board.nets[other].class != n.class) continue;
        mate[i] = other;
        mate[other] = @intCast(i);
    };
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

pub fn trackKind(s: Space, net: u16, size: Size) usize {
    const class = s.board.nets[net].class;
    // The nets of a pair have their own full width, also where they run apart.
    if (s.mate[net] != 0 and (size != .narrow or s.kinds[s.lead_kind[class]].r < s.kinds[s.neck_kind[class]].r)) return s.lead_kind[class];
    return switch (size) {
        .full => s.track_kind[class],
        .mid => s.mid_kind[class],
        .narrow => s.neck_kind[class],
    };
}
pub fn width(s: Space, net: u16, size: Size) f64 {
    return 2 * s.kinds[s.trackKind(net, size)].r;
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

/// All kinds of copper the net can have.
pub fn kindsOf(s: Space, net: u16) [6]usize {
    const c = s.board.nets[net].class;
    return .{ s.track_kind[c], s.mid_kind[c], s.neck_kind[c], s.lead_kind[c], s.via_kind[c], s.small_kind[c] };
}
/// Centre-to-edge distance that `kind` must keep from other copper of half-width `r`.
pub fn reachFrom(s: Space, kind: Kind, r: f64, clearance: f64, drill_r: f64) f64 {
    var reach = r + kind.r + @max(clearance, kind.clearance);
    if (drill_r > 0) reach = @max(reach, drill_r + s.board.rules.hole_clearance + kind.r);
    if (kind.drill_r > 0) reach = @max(reach, r + s.board.rules.hole_clearance + kind.drill_r);
    if (drill_r > 0 and kind.drill_r > 0) reach = @max(reach, drill_r + kind.drill_r + s.board.rules.hole_to_hole);
    return reach;
}

/// Which net a kind of copper sees as owner: a pair counts as one net where it is one track.
pub fn ownerOf(s: Space, k: usize, net: u16) u16 {
    if (!s.kinds[k].pair or net == blocked or s.mate[net] == 0) return net;
    return @min(net, s.mate[net]);
}

fn claim(s: Space, k: usize, layers: Board.LayerSet, shape: Shape, reach: f64, claimer: u16) void {
    const net = s.ownerOf(k, claimer);
    if (reach <= 0) return;
    var it = s.near(shape, reach);
    while (it.next()) |i| {
        if (s.kinds[k].what == .via) {
            take(&s.own[k][i], net);
        } else {
            var l = layers.intersectWith(s.kinds[k].layers).iterator(.{});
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
            // The border is blocked in any case, so that no search can leave the grid.
            if (inside and x > 0 and y > 0 and x + 1 < s.w and y + 1 < s.h) continue;
            const i = y * s.w + x;
            for (s.own, s.kinds) |o, k| {
                if (k.what == .via) {
                    o[i] = blocked;
                } else {
                    var l = k.layers.iterator(.{});
                    while (l.next()) |layer| o[layer * s.area + i] = blocked;
                }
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
                if (kind.what == .via and item.isSurfacePad()) if (s.config.via_pad_gap_mm) |gap| s.claim(k, item.layers, shape, kind.r + gap, blocked);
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

/// Vias that the board has already, and that are too close to a surface pad. They stay where they are.
pub fn viasInPads(arena: std.mem.Allocator, board: *const Board, config: *const Config) ![]const Board.Item {
    const gap = config.via_pad_gap_mm orelse return &.{};
    var out: std.ArrayList(Board.Item) = .empty;
    next: for (board.items) |v| if (v.kind == .via) {
        const middle = v.shapes[0].pts[0];
        for (board.items) |pad| if (pad.isSurfacePad()) for (pad.shapes) |shape| if (shape.gap(.{ middle, middle }) < v.shapes[0].r + gap - 1e-5) {
            try out.append(arena, v);
            continue :next;
        };
    };
    return out.items;
}

fn markPour(s: Space, arena: std.mem.Allocator, pour: Pour) ![]Spoke {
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
            if (both.count() > 0) s.paint(pour, both, .{ .pts = other.outline }, kind.r + @max(kind.clearance, other.clearance), .none);
        };
    };
    const Ray = struct { item: u32, layer: usize, from: Point, to: Point };
    var rays: std.ArrayList(Ray) = .empty;
    // Pads joined by thermal spokes get a gap round them.
    for ([_]enum { gaps, pads }{ .gaps, .pads }) |step| {
        for (b.items, 0..) |item, k| if (item.net == pour.net and item.kind == .pad) {
            var l = item.layers.iterator(.{});
            while (l.next()) |layer| {
                var only: Board.LayerSet = .empty;
                only.set(layer);
                const z = for (b.zones) |z| {
                    if (z.net == pour.net and z.layers.isSet(layer) and geom.insidePolygon(z.outline, item.pos)) break z;
                } else continue;
                if (step == .pads) {
                    // A track has to end on the copper, and `near` takes in a little more at round ends.
                    for (item.shapes) |shape| {
                        var it = s.near(shape, s.grid / 1000);
                        while (it.next()) |i| if (shape.contains(s.point(i))) {
                            pour.cells[layer * s.area + i] = .pad;
                        };
                    }
                    continue;
                }
                const join: Board.PourJoin = item.join orelse switch (z.join) {
                    .none => .none,
                    .solid => .solid,
                    .thermal => .thermal,
                    .thermal_holes_only => if (item.hole != null) .thermal else .solid,
                };
                if (join != .solid) for (item.shapes) |shape| s.paint(pour, only, shape, z.thermal_gap + kind.r, .none);
                if (join == .thermal) for (0..4) |side| {
                    const way = (Point{ .x = 1, .y = 0 }).rotate(item.angle + item.spoke_angle + 90 * @as(f64, @floatFromInt(side)));
                    // From the edge of the pad to where the pour begins.
                    var n = @max(item.size.x, item.size.y);
                    while (n > 0 and !for (item.shapes) |shape| {
                        if (shape.distance(item.pos.add(.{ .x = way.x * n, .y = way.y * n })).d < 1e-6) break true;
                    } else false) n -= s.grid / 4;
                    const from = @max(0, n);
                    const to = from + z.thermal_gap + kind.r + s.grid / 2;
                    try rays.append(arena, .{
                        .item = @intCast(k),
                        .layer = layer,
                        .from = item.pos.add(.{ .x = way.x * from, .y = way.y * from }),
                        .to = item.pos.add(.{ .x = way.x * to, .y = way.y * to }),
                    });
                };
            }
        };
    }
    // Other nets' pads, holes and the board edge never move, so take them out now.
    var l = kind.layers.iterator(.{});
    while (l.next()) |layer| {
        const from = layer * s.area;
        for (pour.cells[from..][0..s.area], s.own[pour.kind][from..][0..s.area]) |*c, o| if (c.* == .pour and o != 0 and o != pour.net) {
            c.* = .none;
        };
    }
    var spokes: std.ArrayList(Spoke) = .empty;
    next: for (rays.items) |ray| {
        var best: struct { d: f64 = std.math.inf(f64), node: u32 = 0 } = .{};
        var it = s.near(.{ .pts = &.{ray.to} }, s.grid * 0.75);
        while (it.next()) |i| {
            const node: u32 = @intCast(ray.layer * s.area + i);
            const d = s.point(i).sub(ray.to).len();
            if (d < best.d and (pour.cells[node] == .pour or pour.cells[node] == .tip)) best = .{ .d = d, .node = node };
        }
        if (best.d == std.math.inf(f64)) continue;
        var way: std.ArrayList(u32) = .empty;
        const along = ray.to.sub(ray.from);
        const steps: usize = @intFromFloat(@ceil(along.len() / s.grid * 2));
        for (0..steps + 1) |i| {
            const f = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(@max(1, steps)));
            const x = clampIndex((ray.from.x + along.x * f - s.origin.x) / s.grid + 0.5, s.w);
            const y = clampIndex((ray.from.y + along.y * f - s.origin.y) / s.grid + 0.5, s.h);
            const node: u32 = @intCast(ray.layer * s.area + y * s.w + x);
            const o = s.own[pour.kind][node];
            if (o != 0 and o != pour.net) continue :next;
            if (way.items.len == 0 or way.getLast() != node) try way.append(arena, node);
        }
        pour.cells[best.node] = .tip;
        try spokes.append(arena, .{ .item = ray.item, .tip = best.node, .way = way.items });
    }
    return spokes.items;
}
fn paint(s: Space, pour: Pour, layers: Board.LayerSet, shape: Shape, reach: f64, cell: Cell) void {
    var it = s.near(shape, reach);
    while (it.next()) |i| {
        var l = layers.iterator(.{});
        while (l.next()) |layer| {
            pour.cells[layer * s.area + i] = cell;
        }
    }
}

fn findTerminals(s: *Space, arena: std.mem.Allocator) !void {
    const b = s.board;
    const all = try arena.alloc([]const Terminal, b.nets.len);
    const pads = try arena.alloc([]const geom.Box, b.nets.len);
    @memset(pads, &.{});
    s.pads = pads;
    for (all, 0..) |*out, net| {
        out.* = &.{};
        if (s.skip[net]) continue;
        var mine: std.ArrayList(Board.Item) = .empty;
        for (b.items) |i| if (i.net == net and i.shapes.len > 0) try mine.append(arena, i);
        var boxes: std.ArrayList(geom.Box) = .empty;
        for (mine.items) |i| if (i.kind == .pad) for (i.shapes) |shape| try boxes.append(arena, shape.box());
        pads[net] = boxes.items;
        // Group the items that already touch.
        const group = try arena.alloc(usize, mine.items.len);
        for (group, 0..) |*g, i| g.* = i;
        for (mine.items, 0..) |x, i| for (mine.items[0..i], 0..) |y, j| {
            if (group[i] == group[j] or x.layers.intersectWith(y.layers).count() == 0) continue;
            if (!x.touches(y)) continue;
            const from = group[i];
            for (group) |*g| if (g.* == from) {
                g.* = group[j];
            };
        };
        var terms: std.ArrayList(Terminal) = .empty;
        for (0..mine.items.len) |g| {
            var nodes: std.ArrayList(u32) = .empty;
            var parts: std.ArrayList([]const u8) = .empty;
            var items: std.ArrayList(Board.Item) = .empty;
            for (mine.items, group) |item, ig| if (ig == g) {
                try s.addNodes(arena, &nodes, item);
                if (item.kind == .pad) try parts.append(arena, item.part);
                try items.append(arena, item);
            };
            if (nodes.items.len == 0) continue;
            try terms.append(arena, .{
                .nodes = nodes.items,
                .parts = parts.items,
                .items = items.items,
            });
        }
        out.* = terms.items;
    }
    s.terminals = all;
    s.orders = try s.findOrders(arena);
    for (s.pours) |p| for (all[p.net], 1..) |t, i| for (t.nodes) |node| {
        p.terminal[node] = @intCast(i);
    };
    for (s.pours) |*p| try s.sortSpokes(arena, p, all[p.net]);
}
fn sortSpokes(s: *const Space, arena: std.mem.Allocator, p: *Pour, terms: []const Terminal) !void {
    for (p.spokes) |*x| {
        const pad = s.board.items[x.item];
        x.terminal = for (terms, 1..) |t, i| {
            if (for (t.items) |y| {
                if (y.kind == .pad and y.shapes.ptr == pad.shapes.ptr) break true;
            } else false) break i;
        } else 0;
    }
    std.mem.sort(Spoke, p.spokes, {}, struct {
        fn f(_: void, x: Spoke, y: Spoke) bool {
            return x.terminal < y.terminal;
        }
    }.f);
    const by_tip = try arena.alloc(u32, p.spokes.len);
    for (by_tip, 0..) |*x, i| x.* = @intCast(i);
    std.mem.sort(u32, by_tip, @as([]const Spoke, p.spokes), struct {
        fn f(spokes: []const Spoke, x: u32, y: u32) bool {
            return spokes[x].tip < spokes[y].tip;
        }
    }.f);
    p.by_tip = by_tip;
}
fn findOrders(s: *const Space, arena: std.mem.Allocator) ![]const Order {
    const out = try arena.alloc(Order, s.terminals.len);
    @memset(out, .{});
    for (out, s.terminals, s.board.nets, s.mate) |*o, terms, net, mate| {
        if (terms.len < 3 or mate != 0) continue;
        const rule = for (s.config.order) |x| {
            if (matchesAny(x.nets, net.name)) break x;
        } else continue;
        var stops: std.ArrayList(u32) = .empty;
        for (rule.parts) |glob| {
            // Parts that are joined already count as one.
            const k = for (terms, 0..) |t, i| {
                if (for (t.parts) |p| {
                    if (Rules.globMatch(glob, p)) break true;
                } else false) break i;
            } else continue;
            if (std.mem.indexOfScalar(u32, stops.items, @intCast(k)) == null) try stops.append(arena, @intCast(k));
        }
        if (stops.items.len > 2) o.* = .{ .stops = stops.items, .stub_mm = rule.stub_mm };
    }
    return out;
}
fn findLimits(arena: std.mem.Allocator, board: *const Board, config: *const Config, skip: []const bool, routable: []const bool) ![]?Limit {
    const out = try arena.alloc(?Limit, board.nets.len);
    @memset(out, null);
    for (config.only_layers) |rule| {
        var layers: Board.LayerSet = .empty;
        for (rule.layers) |name| {
            const l = for (board.layers, 0..) |x, l| {
                if (std.mem.eql(u8, x.name, name)) break l;
            } else return error.UnknownLayer;
            if (!routable[l]) return error.LayerWithoutTracks;
            layers.set(l);
        }
        for (out, board.nets, skip, 0..) |*limit, net, sk, i| {
            if (sk or limit.* != null or !matchesAny(rule.nets, net.name)) continue;
            var pads: std.ArrayList(Limit.Pad) = .empty;
            for (board.items) |x| if (x.net == i and x.kind == .pad and x.layers.intersectWith(layers).count() == 0) {
                for (x.shapes) |shape| try pads.append(arena, .{ .box = shape.box(), .layers = x.layers });
            };
            limit.* = .{ .layers = layers, .stub_mm = rule.stub_mm, .pads = pads.items };
        }
    }
    return out;
}
/// May the net have a track here, as far as `only_layers` goes?
pub fn mayRun(s: *const Space, net: u16, node: u32) bool {
    if (s.limits[net] == null) return true;
    return s.mayRunAt(net, node / s.area, s.point(node), 0);
}
/// The same for any point, with `more` room round the pads.
pub fn mayRunAt(s: *const Space, net: u16, layer: usize, p: Point, more: f64) bool {
    const limit = &(s.limits[net] orelse return true);
    if (limit.layers.isSet(layer)) return true;
    const most = limit.stub_mm + more + 1e-6;
    for (limit.pads) |pad| if (pad.layers.isSet(layer)) {
        const x = @max(pad.box.x0 - p.x, p.x - pad.box.x1, 0);
        const y = @max(pad.box.y0 - p.y, p.y - pad.box.y1, 0);
        if (x * x + y * y <= most * most) return true;
    };
    return false;
}
/// Is this one of the layers the net's tracks belong on, not just next to pads?
pub fn belongsOn(s: *const Space, net: u16, layer: usize) bool {
    return s.routable[layer] and (if (s.limits[net]) |l| l.layers.isSet(layer) else true);
}
fn matchesAny(globs: []const []const u8, name: []const u8) bool {
    return for (globs) |g| {
        if (Rules.globMatch(g, name)) break true;
    } else false;
}
/// May the net's tracks be narrower than its class says here?
pub fn mayNarrow(s: Space, net: u16, node: u32) bool {
    const limit = s.narrow_within[s.board.nets[net].class];
    if (limit == std.math.inf(f64)) return true;
    const p = s.point(node);
    for (s.pads[net]) |b| {
        const x = @max(b.x0 - p.x, p.x - b.x1, 0);
        const y = @max(b.y0 - p.y, p.y - b.y1, 0);
        if (x * x + y * y < limit * limit) return true;
    }
    return false;
}
/// Can a track of the net, narrowed if need be, start anywhere on this copper?
pub fn reachable(s: Space, net: u16, t: Terminal) bool {
    const own = s.own[s.trackKind(net, .narrow)];
    for (t.nodes) |n| if (s.routable[n / s.area] and (own[n] == 0 or own[n] == net)) return true;
    return false;
}
fn addNodes(s: *Space, arena: std.mem.Allocator, nodes: *std.ArrayList(u32), item: Board.Item) !void {
    const before = nodes.items.len;
    for (item.shapes) |shape| {
        var it = s.near(shape, s.grid / 1000);
        while (it.next()) |i| {
            // A track that starts at the very edge of another isn't joined to it.
            if (!(geom.Shape{ .pts = shape.pts, .r = if (item.kind == .pad) shape.r else 0.95 * shape.r }).contains(s.point(i))) continue;
            var l = item.layers.iterator(.{});
            while (l.next()) |layer| try nodes.append(arena, @intCast(layer * s.area + i));
        }
    }
    if (nodes.items.len > before) return;
    // The grid may be only for a part of the board, so take a point that is on it.
    const far = s.at(s.w - 1, s.h - 1);
    const p = for (item.shapes[0].pts) |p| {
        if (p.x > s.origin.x and p.y > s.origin.y and p.x < far.x and p.y < far.y) break p;
    } else return;
    const x = clampIndex((p.x - s.origin.x) / s.grid + 0.5, s.w);
    const y = clampIndex((p.y - s.origin.y) / s.grid + 0.5, s.h);
    var l = item.layers.iterator(.{});
    while (l.next()) |layer| {
        const node: u32 = @intCast(layer * s.area + y * s.w + x);
        try nodes.append(arena, node);
        try s.stubs.put(arena, node, p);
    }
}
