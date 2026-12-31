//! What signals look like when they arrive: every wire of a group is driven with random bits at once.
//!
//! Tracks and vias become lines that carry one wave each way (the method of Bergeron). Where lines, drivers and loads
//! meet, the voltage follows from the waves that arrive. Neighbours pass a share of their waves on to each other.
const std = @import("std");
const Board = @import("Board.zig");
const Rules = @import("Rules.zig");
const Line = @import("Line.zig");
const geom = @import("geom.zig");
const Point = geom.Point;
const Allocator = std.mem.Allocator;
const Sim = @This();

/// Loaded from a ZON file.
pub const Config = struct {
    groups: []const Group,
    /// How long each step is. Shorter pieces of track are added to the next one.
    step_ps: f64 = 1,
    /// Bits of the fastest group. The slower ones get as much time.
    bits: u32 = 400,
    seed: u64 = 1,
    /// Tracks are cut into pieces of this length, and compared with neighbours up to `reach_mm` away.
    piece_mm: f64 = 1,
    reach_mm: f64 = 1,
    /// Impedance of the barrel of a via.
    via_ohm: f64 = 40,
    /// Used where the stackup has no values.
    er: f64 = 4.3,
    loss_tangent: f64 = 0.02,
    /// Wires inside the packages, from pad to chip. The first one that matches counts. Without one, the chip sits on the pad.
    packages: []const Package = &.{},

    /// `pad` is a name such as "U1.A5" or "U4.*".
    pub const Package = struct { pad: []const u8, ps: f64, ohm: f64 };
    pub const Group = struct {
        name: []const u8,
        /// Names may contain `*` and `?`.
        nets: []const []const u8,
        /// Bits per second and wire, in millions.
        mbps: f64,
        driver: Driver,
        loads: []const Load,
        /// Voltage that separates 0 and 1. Without it, the middle of the eye of each wire.
        vref: ?f64 = null,
        /// The eye has to stay open by this much around the middle.
        mask_v: f64 = 0,
        /// Share of a bit that the mask is wide.
        mask_ui: f64 = 0,
        /// Share of a bit that this group switches later than the others, such as 0.5 for strobes.
        late_ui: f64 = 0,
        /// 0101.. instead of random bits, as on a strobe or clock.
        toggle: []const []const u8 = &.{},
        /// Nets that carry the opposite of their pair. Its name is the same with `p` for `n`.
        pairs: []const Pair = &.{},
    };
    pub const Pair = struct { p: []const u8, n: []const u8 };
    pub const Driver = struct {
        /// Reference of the part that sends.
        part: []const u8,
        ohm: f64,
        low: f64 = 0,
        high: f64,
        rise_ps: f64 = 60,
        pf: f64 = 0,
    };
    pub const Load = struct {
        /// References, such as "U4" or "RN*".
        part: []const u8,
        pf: f64 = 0,
        /// Resistance to the voltage `v`, if there is one.
        ohm: ?f64 = null,
        v: f64 = 0,
        /// Is the signal read here?
        read: bool = true,
    };

    pub fn parse(arena: Allocator, source: [:0]const u8, diag: *std.zon.parse.Diagnostics) !Config {
        return std.zon.parse.fromSlice(Config, .{ .gpa = arena, .arena = arena, .source = source, .diagnostics = diag });
    }
    pub fn check(c: Config) !void {
        if (c.groups.len == 0 or !(c.step_ps > 0) or c.bits < 32 or !(c.piece_mm > 0) or !(c.reach_mm >= 0) or !(c.via_ohm > 0) or !(c.er >= 1) or !(c.loss_tangent >= 0)) return error.BadConfig;
        for (c.packages) |p| if (!(p.ps >= 0) or !(p.ohm > 0)) return error.BadConfig;
        for (c.groups) |g| {
            if (g.nets.len == 0 or g.loads.len == 0 or !(g.mbps > 0) or !(g.driver.ohm > 0) or !(g.driver.high > g.driver.low) or !(g.driver.rise_ps > 0) or !(g.driver.pf >= 0)) return error.BadConfig;
            if (!(g.mask_v >= 0 and g.mask_ui >= 0 and g.mask_ui < 1 and g.late_ui >= 0 and g.late_ui < 1)) return error.BadConfig;
            for (g.loads) |l| if (!(l.pf >= 0) or (l.ohm != null and !(l.ohm.? > 0))) return error.BadConfig;
            for (g.pairs) |p| if (p.p.len == 0 or p.n.len == 0) return error.BadConfig;
        }
    }
};

/// How well one wire arrives at one part.
pub const Eye = struct {
    net: u16,
    part: []const u8,
    group: usize,
    /// Below or above the reference in the middle of a bit, whichever is less.
    margin_v: f64,
    height_v: f64,
    /// Where the eye is as open as the mask asks for.
    width_ui: f64,
    vref: f64,
    low: f64,
    high: f64,
    ok: bool,
    samples: []const f32,
    /// Steps per bit, and the middle of the first bit.
    ui: f64,
    middle: f64,
};
pub const Result = struct {
    eyes: []const Eye,
    /// The same without neighbours, in the same order.
    quiet: []const Eye,
    /// Wires whose driver or load is missing or not connected.
    missing: []const []const u8,
    lines: usize,
    couplings: usize,
    /// Range of impedances of the tracks.
    ohm_low: f64,
    ohm_high: f64,
    /// Length of track without any plane next to it, in mm.
    without_plane: f64,
};

const Segment = struct {
    net: u32,
    /// Nodes at both ends.
    a: u32,
    b: u32,
    ohm: f64,
    siemens: f64,
    steps: u32,
    gain: f32,
    /// For tracks only.
    place: ?u32 = null,
    p: Point = .{ .x = 0, .y = 0 },
    q: Point = .{ .x = 0, .y = 0 },
    layer: usize = 0,
    width: f64 = 0,
};
const Couple = struct { from: u32, reverse: bool, back: f32, ahead: f32, steps: u32 };
const Tie = struct { node: u32, ohm: f64, pf: f64, v: f64, source: ?u32 = null };
const Reader = struct { node: u32, net: u16, group: usize, part: []const u8 };
const Wire = struct { net: u16, group: usize, toggle: bool, inverse: bool, seed: u64 };

arena: Allocator,
board: *const Board,
config: *const Config,
stack: Stack,
segments: std.ArrayList(Segment) = .empty,
places: std.ArrayList(Line.Place) = .empty,
ties: std.ArrayList(Tie) = .empty,
readers: std.ArrayList(Reader) = .empty,
wires: std.ArrayList(Wire) = .empty,
missing: std.ArrayList([]const u8) = .empty,
nodes: u32 = 0,
ohm_low: f64 = std.math.inf(f64),
ohm_high: f64 = 0,
without_plane: f64 = 0,

pub fn run(arena: Allocator, board: *const Board, config: *const Config) !Result {
    try config.check();
    var s: Sim = .{ .arena = arena, .board = board, .config = config, .stack = try .init(arena, board, config) };
    for (board.nets, 0..) |n, net| {
        const name = n.name[if (std.mem.lastIndexOfScalar(u8, n.name, '/')) |i| i + 1 else 0..];
        const group = for (config.groups, 0..) |g, i| {
            if (any(g.nets, name) or any(g.nets, n.name)) break i;
        } else continue;
        if (!try s.addNet(@intCast(net), group, name)) try s.missing.append(arena, n.name);
    }
    if (s.readers.items.len == 0) return error.NothingToSimulate;
    const couples = try s.findCouples();
    var count: usize = 0;
    for (couples) |c| count += c.len;
    const eyes = try s.play(couples);
    return .{
        .eyes = eyes[0],
        .quiet = eyes[1],
        .missing = s.missing.items,
        .lines = s.segments.items.len,
        .couplings = count,
        .ohm_low = s.ohm_low,
        .ohm_high = s.ohm_high,
        .without_plane = s.without_plane,
    };
}

fn any(globs: []const []const u8, name: []const u8) bool {
    return for (globs) |g| {
        if (Rules.globMatch(g, name)) break true;
    } else false;
}

const Stack = struct {
    er: []f64,
    loss: []f64,
    thickness: []f64,

    /// Values of the material next to each copper layer.
    fn init(arena: Allocator, board: *const Board, config: *const Config) !Stack {
        const n = board.layers.len;
        const s: Stack = .{ .er = try arena.alloc(f64, n), .loss = try arena.alloc(f64, n), .thickness = try arena.alloc(f64, n) };
        @memset(s.er, config.er);
        @memset(s.loss, config.loss_tangent);
        @memset(s.thickness, 0.03);
        const stackup = (board.root.child("setup") orelse return s).child("stackup") orelse return s;
        var last: ?usize = null;
        for (stackup.items) |l| if (l.is("layer")) {
            const copper = for (board.layers, 0..) |b, i| {
                if (std.mem.eql(u8, b.name, l.str(1) orelse "")) break i;
            } else null;
            if (copper) |i| {
                s.thickness[i] = try l.childNum("thickness") orelse 0.03;
                // Until the material below is known, the one above counts.
                if (last) |j| {
                    s.er[i] = s.er[j];
                    s.loss[i] = s.loss[j];
                }
                last = i;
            } else if (last) |i| {
                const er = try l.childNum("epsilon_r") orelse continue;
                if (i + 1 == n) continue; // mask
                s.er[i] = er;
                s.loss[i] = try l.childNum("loss_tangent") orelse config.loss_tangent;
            }
        };
        return s;
    }
};

/// Finds the planes above and below a point on a layer.
fn placeAt(s: *Sim, layer: usize, p: Point) ?u32 {
    const b = s.board;
    var above: ?f64 = null;
    var below: ?f64 = null;
    for (0..b.layers.len) |l| if (l != layer) {
        const pour = for (b.zones) |z| {
            if (z.layers.isSet(l) and z.net != Board.no_net and geom.insidePolygon(z.outline, p)) break true;
        } else false;
        if (!pour) continue;
        // To the face of the plane, from the middle of the track.
        const d = @abs(b.depths[l] - b.depths[layer]) - s.stack.thickness[l] / 2;
        if (l < layer) above = @min(d, above orelse d) else below = @min(d, below orelse d);
    };
    const outer = layer == 0 or layer + 1 == b.layers.len;
    const first = @min(above orelse std.math.inf(f64), below orelse std.math.inf(f64));
    if (std.math.isInf(first)) return null;
    // On the surface, the strip lies on the material.
    const h = if (outer) first - s.stack.thickness[layer] / 2 else first;
    const other: ?f64 = if (outer or above == null or below == null) null else @max(above.?, below.?);
    const place: Line.Place = .{ .surface = outer, .er = s.stack.er[layer], .thickness = s.stack.thickness[layer], .h = @max(0.01, h), .h2 = other };
    for (s.places.items, 0..) |q, i| if (std.meta.eql(q, place)) return @intCast(i);
    s.places.append(s.arena, place) catch return null;
    return @intCast(s.places.items.len - 1);
}

/// Points of one net that are one place in the circuit.
const Union = struct {
    up: std.ArrayList(u32) = .empty,
    fn add(u: *Union, arena: Allocator) !u32 {
        const i: u32 = @intCast(u.up.items.len);
        try u.up.append(arena, i);
        return i;
    }
    fn find(u: *Union, x: u32) u32 {
        var i = x;
        while (u.up.items[i] != i) {
            u.up.items[i] = u.up.items[u.up.items[i]];
            i = u.up.items[i];
        }
        return i;
    }
    fn join(u: *Union, a: u32, b: u32) void {
        u.up.items[u.find(a)] = u.find(b);
    }
};

const Raw = struct { a: u32, b: u32, mm: f64, kind: union(enum) { track: struct { p: Point, q: Point, layer: usize, width: f64 }, via } };

/// Turns the copper of a net into lines. Returns false if nothing gets from its driver to a load.
fn addNet(s: *Sim, net: u16, group: usize, name: []const u8) !bool {
    const arena = s.arena;
    const g = s.config.groups[group];
    var u: Union = .{};
    var raw: std.ArrayList(Raw) = .empty;

    const Track = struct { p: Point, q: Point, r: f64, layer: usize };
    const Spot = struct { at: Point, layer: usize, node: u32, reach: f64, item: usize };
    var tracks: std.ArrayList(Track) = .empty;
    // Vias and pads, once per layer.
    var spots: std.ArrayList(Spot) = .empty;
    const items = s.board.items;
    for (items, 0..) |it, i| if (it.net == net) switch (it.kind) {
        .track => for (it.shapes) |sh| try tracks.append(arena, .{ .p = sh.pts[0], .q = sh.pts[1], .r = sh.r, .layer = it.layers.findFirstSet().? }),
        .via, .pad => {
            var one: ?u32 = null;
            for (0..s.board.layers.len) |l| if (it.layers.isSet(l)) {
                const node = if (it.kind == .via or one == null) try u.add(arena) else one.?;
                one = node;
                const at = if (it.kind == .via) it.shapes[0].pts[0] else it.pos;
                try spots.append(arena, .{ .at = at, .layer = l, .node = node, .reach = if (it.kind == .via) it.shapes[0].r else 0, .item = i });
            };
        },
    };
    // Tracks are cut where something else begins on them.
    const Cut = struct { t: f64, node: u32 };
    const Ends = struct { p: u32, q: u32 };
    const ends = try arena.alloc(Ends, tracks.items.len);
    for (ends) |*e| e.* = .{ .p = try u.add(arena), .q = try u.add(arena) };
    for (tracks.items, ends, 0..) |t, e, i| {
        const line: geom.Shape = .{ .pts = &.{ t.p, t.q } };
        const len = t.q.sub(t.p).len();
        var cuts: std.ArrayList(Cut) = .empty;
        try cuts.appendSlice(arena, &.{ .{ .t = 0, .node = e.p }, .{ .t = 1, .node = e.q } });
        for (tracks.items, ends, 0..) |o, oe, j| if (j != i and o.layer == t.layer) {
            for ([_]Point{ o.p, o.q }, [_]u32{ oe.p, oe.q }) |c, node| if (line.distance(c).d < t.r - 1e-6)
                try cuts.append(arena, .{ .t = along(t.p, t.q, c), .node = node });
        };
        for (spots.items) |sp| if (sp.layer == t.layer) {
            // A track that ends on the pad or via, or passes over its middle.
            for ([_]Point{ t.p, t.q }, [_]f64{ 0, 1 }) |c, at| {
                const on = if (sp.reach > 0) c.sub(sp.at).len() < sp.reach else for (items[sp.item].shapes) |sh| {
                    if (sh.distance(c).d < 1e-5) break true;
                } else false;
                if (on) try cuts.append(arena, .{ .t = at, .node = sp.node });
            }
            if (line.distance(sp.at).d < t.r) try cuts.append(arena, .{ .t = along(t.p, t.q, sp.at), .node = sp.node });
        };
        std.mem.sort(Cut, cuts.items, {}, struct {
            fn f(_: void, a: Cut, b: Cut) bool {
                return a.t < b.t;
            }
        }.f);
        for (cuts.items[0 .. cuts.items.len - 1], cuts.items[1..]) |a, b| {
            const mm = (b.t - a.t) * len;
            if (mm < 1e-4) {
                u.join(a.node, b.node);
                continue;
            }
            const n: usize = @intFromFloat(@max(1, @ceil(mm / s.config.piece_mm)));
            var from = a.node;
            for (0..n) |k| {
                const to = if (k + 1 == n) b.node else try u.add(arena);
                const t0 = a.t + (b.t - a.t) * @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
                const t1 = a.t + (b.t - a.t) * @as(f64, @floatFromInt(k + 1)) / @as(f64, @floatFromInt(n));
                try raw.append(arena, .{ .a = from, .b = to, .mm = mm / @as(f64, @floatFromInt(n)), .kind = .{ .track = .{ .p = between(t.p, t.q, t0), .q = between(t.p, t.q, t1), .layer = t.layer, .width = 2 * t.r } } });
                from = to;
            }
        }
    }
    // Vias and through-hole pads: pads on the same spot, and a barrel from layer to layer.
    for (spots.items, 0..) |a, i| for (spots.items[0..i]) |b| {
        if (a.layer == b.layer and a.item != b.item and items[a.item].touches(items[b.item])) u.join(a.node, b.node);
    };
    for (items, 0..) |it, i| if (it.net == net and it.kind == .via) {
        var last: ?Spot = null;
        for (spots.items) |sp| if (sp.item == i) {
            const used = sp.layer == 0 or sp.layer + 1 == s.board.layers.len or for (raw.items) |r| {
                if (u.find(r.a) == u.find(sp.node) or u.find(r.b) == u.find(sp.node)) break true;
            } else false;
            if (!used) continue;
            if (last) |l| try raw.append(arena, .{ .a = l.node, .b = sp.node, .mm = s.board.depths[sp.layer] - s.board.depths[l.layer], .kind = .via });
            last = sp;
        };
    };

    // Whole steps. What is left over goes to the next piece, so that long ways keep their time.
    const Timed = struct { r: Raw, ohm: f64, steps: u32, gain: f64, place: ?u32 };
    var timed: std.ArrayList(Timed) = .empty;
    const nyquist = g.mbps * 1e6 / 2;
    var carry: f64 = 0;
    for (raw.items) |r| {
        var ohm = s.config.via_ohm;
        var pace = @sqrt(s.config.er) / 0.299792458;
        var neper: f64 = 0;
        var place: ?u32 = null;
        switch (r.kind) {
            .via => {},
            .track => |t| {
                place = s.placeAt(t.layer, between(t.p, t.q, 0.5));
                if (place) |pl| {
                    const res = Line.alone(s.places.items[pl], t.width);
                    ohm = res.ohm;
                    pace = 1 / res.speed;
                    s.ohm_low = @min(s.ohm_low, ohm);
                    s.ohm_high = @max(s.ohm_high, ohm);
                } else {
                    ohm = 100;
                    s.without_plane += r.mm;
                }
                const skin = @sqrt(std.math.pi * nyquist * 4e-7 * std.math.pi * 1.72e-8) / (t.width * 1e-3);
                neper = (skin / (2 * ohm) + std.math.pi * nyquist * s.stack.loss[t.layer] * pace * 1e-9) * r.mm * 1e-3;
            },
        }
        const exact = r.mm * pace / s.config.step_ps + carry;
        const steps: u32 = @intFromFloat(@max(0, @round(exact)));
        carry = exact - @as(f64, @floatFromInt(steps));
        if (steps == 0) u.join(r.a, r.b) else try timed.append(arena, .{ .r = r, .ohm = ohm, .steps = steps, .gain = @exp(-neper), .place = place });
    }

    // Only what hangs on the driver matters.
    var driver: ?u32 = null;
    var source: usize = 0;
    for (spots.items) |sp| if (items[sp.item].kind == .pad and Rules.globMatch(g.driver.part, items[sp.item].part)) {
        driver = u.find(sp.node);
        source = sp.item;
    };
    const start = driver orelse return false;
    const reached = try arena.alloc(bool, u.up.items.len);
    @memset(reached, false);
    reached[start] = true;
    var more = true;
    while (more) {
        more = false;
        for (timed.items) |t| {
            const a = u.find(t.r.a);
            const b = u.find(t.r.b);
            if (reached[a] != reached[b]) {
                reached[a] = true;
                reached[b] = true;
                more = true;
            }
        }
    }
    const ids = try arena.alloc(?u32, u.up.items.len);
    @memset(ids, null);
    const id = struct {
        fn f(sim: *Sim, list: []?u32, i: u32) u32 {
            if (list[i] == null) {
                list[i] = sim.nodes;
                sim.nodes += 1;
            }
            return list[i].?;
        }
    }.f;
    var loads: std.ArrayList(struct { node: u32, load: Config.Load, item: usize }) = .empty;
    var reads = false;
    var all = true;
    for (spots.items, 0..) |sp, i| {
        const it = items[sp.item];
        if (it.kind != .pad) continue;
        // A through-hole pad is there once per layer.
        const again = for (spots.items[0..i]) |o| {
            if (o.item == sp.item) break true;
        } else false;
        if (again) continue;
        for (g.loads) |l| if (Rules.globMatch(l.part, it.part)) {
            const n = u.find(sp.node);
            if (!reached[n]) {
                all = false;
                continue;
            }
            reads = reads or l.read;
            try loads.append(arena, .{ .node = n, .load = l, .item = sp.item });
            break;
        };
    }
    if (!reads) return false;

    const wire: u32 = @intCast(s.wires.items.len);
    // Both nets of a pair get the same bits.
    var seed = std.hash.Wyhash.hash(s.config.seed, name);
    var inverse = false;
    for (g.pairs) |p| if (std.mem.find(u8, name, p.n)) |at| {
        const other = try std.mem.concat(arena, u8, &.{ name[0..at], p.p, name[at + p.n.len ..] });
        seed = std.hash.Wyhash.hash(s.config.seed, other);
        inverse = true;
        break;
    };
    try s.wires.append(arena, .{ .net = net, .group = group, .toggle = any(g.toggle, name), .inverse = inverse, .seed = seed });
    try s.ties.append(arena, .{ .node = try s.inPackage(items[source], wire, id(s, ids, start)), .ohm = g.driver.ohm, .pf = g.driver.pf, .v = 0, .source = wire });
    for (loads.items) |l| {
        const node = try s.inPackage(items[l.item], wire, id(s, ids, l.node));
        try s.ties.append(arena, .{ .node = node, .ohm = l.load.ohm orelse std.math.inf(f64), .pf = l.load.pf, .v = l.load.v });
        if (l.load.read) try s.readers.append(arena, .{ .node = node, .net = net, .group = group, .part = items[l.item].part });
    }
    for (timed.items) |t| {
        const a = u.find(t.r.a);
        const b = u.find(t.r.b);
        if (!reached[a] or a == b) continue;
        var seg: Segment = .{ .net = wire, .a = id(s, ids, a), .b = id(s, ids, b), .ohm = t.ohm, .siemens = 1 / t.ohm, .steps = t.steps, .gain = @floatCast(t.gain) };
        switch (t.r.kind) {
            .via => {},
            .track => |k| {
                seg.place = t.place;
                seg.p = k.p;
                seg.q = k.q;
                seg.layer = k.layer;
                seg.width = k.width;
            },
        }
        try s.segments.append(arena, seg);
    }
    return all;
}

/// The node of the chip behind a pad.
fn inPackage(s: *Sim, pad: Board.Item, wire: u32, ball: u32) !u32 {
    const name = try std.mem.concat(s.arena, u8, &.{ pad.part, ".", pad.pin });
    const p = for (s.config.packages) |p| {
        if (Rules.globMatch(p.pad, name)) break p;
    } else return ball;
    const steps: u32 = @intFromFloat(@round(p.ps / s.config.step_ps));
    if (steps == 0) return ball;
    const chip = s.nodes;
    s.nodes += 1;
    try s.segments.append(s.arena, .{ .net = wire, .a = ball, .b = chip, .ohm = p.ohm, .siemens = 1 / p.ohm, .steps = steps, .gain = 1 });
    return chip;
}

fn along(a: Point, b: Point, p: Point) f64 {
    const d = b.sub(a);
    const l2 = d.x * d.x + d.y * d.y;
    return if (l2 == 0) 0 else std.math.clamp(((p.x - a.x) * d.x + (p.y - a.y) * d.y) / l2, 0, 1);
}
fn between(a: Point, b: Point, t: f64) Point {
    return .{ .x = a.x + (b.x - a.x) * t, .y = a.y + (b.y - a.y) * t };
}

/// For each line, the neighbours that it gets something from.
fn findCouples(s: *Sim) ![]const []const Couple {
    const arena = s.arena;
    const segs = s.segments.items;
    const out = try arena.alloc(std.ArrayList(Couple), segs.len);
    @memset(out, .empty);
    const Key = struct { place: u32, w1: u32, w2: u32, apart: u32 };
    var known: std.AutoHashMapUnmanaged(Key, Line.Coupling) = .empty;
    const um = struct {
        fn f(mm: f64) u32 {
            return @intFromFloat(@round(mm * 200));
        }
    }.f;
    for (segs, 0..) |a, i| {
        const pa = a.place orelse continue;
        const d = a.q.sub(a.p);
        const la = d.len();
        for (segs[i + 1 ..], i + 1..) |b, j| {
            const pb = b.place orelse continue;
            if (a.layer != b.layer or a.net == b.net or pa != pb) continue;
            if (@abs(a.p.x - b.p.x) + @abs(a.p.y - b.p.y) > 4 * s.config.piece_mm + 2 * s.config.reach_mm) continue;
            const e = b.q.sub(b.p);
            const lb = e.len();
            const cos = (d.x * e.x + d.y * e.y) / (la * lb);
            if (@abs(cos) < 0.95) continue;
            // Where b lies along a, and how far to the side.
            const t0 = ((b.p.x - a.p.x) * d.x + (b.p.y - a.p.y) * d.y) / la;
            const t1 = ((b.q.x - a.p.x) * d.x + (b.q.y - a.p.y) * d.y) / la;
            const together = @min(la, @max(t0, t1)) - @max(0, @min(t0, t1));
            if (together < 0.05) continue;
            const mid = between(b.p, b.q, 0.5);
            const apart = @abs((mid.x - a.p.x) * d.y - (mid.y - a.p.y) * d.x) / la;
            if (apart < (a.width + b.width) / 2 or apart - (a.width + b.width) / 2 > s.config.reach_mm) continue;
            const got = try known.getOrPut(arena, .{ .place = pa, .w1 = um(a.width), .w2 = um(b.width), .apart = um(apart) });
            if (!got.found_existing) got.value_ptr.* = Line.coupling(s.places.items[pa], a.width, b.width, apart);
            const c = got.value_ptr.*;
            const share = together / la;
            const steps: u32 = @intFromFloat(@max(1, @round(@as(f64, @floatFromInt(a.steps)) * share)));
            const one: Couple = .{ .from = 0, .reverse = cos < 0, .back = @floatCast(c.back), .ahead = @floatCast(c.ahead * together / s.config.step_ps), .steps = steps };
            var x = one;
            x.from = @intCast(j);
            try out[i].append(arena, x);
            x.from = @intCast(i);
            try out[j].append(arena, x);
        }
    }
    const lists = try arena.alloc([]const Couple, segs.len);
    for (lists, out) |*l, o| l.* = o.items;
    return lists;
}

/// Waves on their way, in rings, and the voltages that follow from them.
const Waves = struct {
    ring: usize,
    fore: []f32, // starts at a
    hind: []f32, // starts at b
    at_a: []f32, // arrives at a
    at_b: []f32,
    memory: []f64, // of the capacitors
    current: []f64,
    volt: []f64,

    fn init(s: *const Sim, ring: usize) !Waves {
        const n = s.segments.items.len;
        const w: Waves = .{
            .ring = ring,
            .fore = try s.arena.alloc(f32, n * ring),
            .hind = try s.arena.alloc(f32, n * ring),
            .at_a = try s.arena.alloc(f32, n),
            .at_b = try s.arena.alloc(f32, n),
            .memory = try s.arena.alloc(f64, s.ties.items.len),
            .current = try s.arena.alloc(f64, s.nodes),
            .volt = try s.arena.alloc(f64, s.nodes),
        };
        @memset(w.fore, 0);
        @memset(w.hind, 0);
        @memset(w.memory, 0);
        return w;
    }
    /// What comes out of the lines at step `t`.
    fn arrive(w: Waves, s: *const Sim, t: usize) void {
        const mask = w.ring - 1;
        const segs = s.segments.items;
        for (segs, w.at_a, w.at_b, 0..) |g, *a, *b, i| {
            const at = ((t + w.ring - g.steps) & mask) * segs.len + i;
            a.* = g.gain * w.hind[at];
            b.* = g.gain * w.fore[at];
        }
        @memset(w.current, 0);
    }
    /// Voltages from the waves and `current`, and the waves that leave.
    fn leave(w: Waves, s: *const Sim, t: usize, per_load: []const f64, caps: []const f64) void {
        const segs = s.segments.items;
        for (segs, w.at_a, w.at_b) |g, a, b| {
            w.current[g.a] += 2 * a * g.siemens;
            w.current[g.b] += 2 * b * g.siemens;
        }
        for (s.ties.items, w.memory) |tie, m| w.current[tie.node] += m;
        for (w.volt, w.current, per_load) |*v, c, l| v.* = c * l;
        for (s.ties.items, w.memory, caps) |tie, *m, c| m.* = 2 * c * w.volt[tie.node] - m.*;
        const now = (t & (w.ring - 1)) * segs.len;
        for (segs, w.at_a, w.at_b, w.fore[now..][0..segs.len], w.hind[now..][0..segs.len]) |g, a, b, *f, *h| {
            f.* = @floatCast(w.volt[g.a] - a);
            h.* = @floatCast(w.volt[g.b] - b);
        }
    }
};

/// Runs all wires at once and measures what arrives, with and without the neighbours. What neighbours add is taken from
/// the clean signals and not from what they get themselves, which is right as long as it is small.
fn play(s: *Sim, couples: []const []const Couple) ![2][]Eye {
    const arena = s.arena;
    const segs = s.segments.items;
    const dt = s.config.step_ps;
    var fastest: f64 = 0;
    for (s.config.groups) |g| fastest = @max(fastest, g.mbps);
    const total: usize = @intFromFloat(@as(f64, @floatFromInt(s.config.bits)) * 1e6 / fastest / dt);

    // Neighbours look back twice the length of a piece.
    var longest: usize = 1;
    for (segs) |g| longest = @max(longest, g.steps);
    const ring = std.math.ceilPowerOfTwoAssert(usize, 2 * longest + 4);
    const mask = ring - 1;
    const clean: Waves = try .init(s, ring);
    const noise: Waves = try .init(s, ring);

    const load = try arena.alloc(f64, s.nodes); // siemens
    @memset(load, 0);
    for (segs) |g| {
        load[g.a] += 1 / g.ohm;
        load[g.b] += 1 / g.ohm;
    }
    // A capacitor is a resistor and a current that remembers (trapezoidal rule).
    const caps = try arena.alloc(f64, s.ties.items.len);
    for (s.ties.items, caps) |t, *c| {
        c.* = 2 * t.pf / dt;
        load[t.node] += c.* + 1 / t.ohm;
    }
    for (load) |*l| l.* = 1 / l.*;
    const drivers = try arena.alloc(Bits, s.wires.items.len);
    for (drivers, s.wires.items) |*d, w| d.* = .init(s.config.groups[w.group], w, dt);
    var samples: [2][][]f32 = undefined;
    for (&samples) |*set| {
        set.* = try arena.alloc([]f32, s.readers.items.len);
        for (set.*) |*x| x.* = try arena.alloc(f32, total);
    }

    for (0..total) |t| {
        clean.arrive(s, t);
        for (s.ties.items) |tie| clean.current[tie.node] += (if (tie.source) |w| drivers[w].at(t) else tie.v) / tie.ohm;
        clean.leave(s, t, load, caps);

        noise.arrive(s, t);
        const row = (t & mask) * segs.len;
        for (couples, noise.at_a, noise.at_b) |list, *a, *b| for (list) |c| {
            const now = row + c.from;
            const same = if (c.reverse) clean.hind else clean.fore;
            const against = if (c.reverse) clean.fore else clean.hind;
            const twice = ((t + ring - 2 * c.steps) & mask) * segs.len + c.from;
            const once = ((t + ring - c.steps) & mask) * segs.len + c.from;
            const before = ((t + ring - c.steps - 1) & mask) * segs.len + c.from;
            a.* += c.back * (same[now] - same[twice]) + c.ahead * (against[once] - against[before]);
            b.* += c.back * (against[now] - against[twice]) + c.ahead * (same[once] - same[before]);
        };
        noise.leave(s, t, load, caps);
        for (s.readers.items, samples[0], samples[1]) |r, both, quiet| {
            quiet[t] = @floatCast(clean.volt[r.node]);
            both[t] = @floatCast(clean.volt[r.node] + noise.volt[r.node]);
        }
    }

    var out: [2][]Eye = undefined;
    for (&out, samples) |*eyes, set| {
        eyes.* = try arena.alloc(Eye, set.len);
        for (eyes.*, set, s.readers.items) |*e, x, r| {
            for (x) |v| if (!std.math.isFinite(v)) return error.DidNotSettle;
            const g = s.config.groups[r.group];
            e.* = measure(x, 1e6 / g.mbps / dt, g);
            e.net = r.net;
            e.part = r.part;
            e.group = r.group;
        }
    }
    return out;
}

/// The voltage of a driver over time.
const Bits = struct {
    ui: f64,
    late: f64,
    rise: f64,
    low: f64,
    high: f64,
    toggle: bool,
    inverse: bool,
    seed: u64,

    fn init(g: Config.Group, w: Wire, dt: f64) Bits {
        return .{ .ui = 1e6 / g.mbps / dt, .late = g.late_ui, .rise = g.driver.rise_ps / dt, .low = g.driver.low, .high = g.driver.high, .toggle = w.toggle, .inverse = w.inverse, .seed = w.seed };
    }
    fn bit(b: Bits, n: u64) bool {
        const one = if (b.toggle) n & 1 == 1 else std.hash.int(n ^ b.seed) & 1 == 1;
        return one != b.inverse;
    }
    fn at(b: Bits, step: usize) f64 {
        const t = @as(f64, @floatFromInt(step)) / b.ui + 1 - b.late;
        const n: u64 = @intFromFloat(t);
        const to: f64 = if (b.bit(n)) 1 else 0;
        const from: f64 = if (n == 0) 0 else if (b.bit(n - 1)) 1 else 0;
        const x = @min(1, (t - @floor(t)) * b.ui / b.rise);
        // A smooth edge: real ones have no corners.
        return b.low + (b.high - b.low) * (from + (to - from) * x * x * (3 - 2 * x));
    }
};

/// Lays all bits over each other.
fn measure(x: []const f32, ui: f64, g: Config.Group) Eye {
    const first: usize = @intFromFloat(ui * 12); // until everything has settled
    var lo: f32 = std.math.inf(f32);
    var hi: f32 = -std.math.inf(f32);
    for (x[first..]) |v| {
        lo = @min(lo, v);
        hi = @max(hi, v);
    }
    var vref: f64 = g.vref orelse (lo + hi) / 2;
    var middle: f64 = 0;
    for (0..3) |_| {
        // Where the signal crosses, on average on a circle of one bit.
        var sx: f64 = 0;
        var sy: f64 = 0;
        for (x[first .. x.len - 1], x[first + 1 ..], first..) |a, b, i| if ((a < vref) != (b < vref)) {
            const at = @as(f64, @floatFromInt(i)) + (vref - a) / (b - a);
            const w = std.math.tau * at / ui;
            sx += @cos(w);
            sy += @sin(w);
        };
        middle = @mod(std.math.atan2(sy, sx) / std.math.tau + 0.5, 1) * ui;
        if (g.vref != null) break;
        // The middle between the lowest 1 and the highest 0.
        var one: f64 = std.math.inf(f64);
        var zero: f64 = -std.math.inf(f64);
        var t = middle + @ceil(@as(f64, @floatFromInt(first)) / ui) * ui;
        while (t < @as(f64, @floatFromInt(x.len - 1))) : (t += ui) {
            const v = x[@intFromFloat(t)];
            if (v > vref) one = @min(one, v) else zero = @max(zero, v);
        }
        if (std.math.isInf(one) or std.math.isInf(zero)) break;
        vref = (one + zero) / 2;
    }

    const slots = 200;
    var above: [slots]f64 = @splat(std.math.inf(f64));
    var under: [slots]f64 = @splat(std.math.inf(f64));
    var t = middle + @ceil(@as(f64, @floatFromInt(first)) / ui) * ui;
    while (t + ui < @as(f64, @floatFromInt(x.len))) : (t += ui) {
        const one = x[@intFromFloat(t)] > vref;
        for (0..slots) |k| {
            const v = x[@intFromFloat(t + ((@as(f64, @floatFromInt(k)) + 0.5) / slots - 0.5) * ui)];
            if (one) above[k] = @min(above[k], v - vref) else under[k] = @min(under[k], vref - v);
        }
    }
    // The window of the mask, at least the very middle.
    const half: usize = @intFromFloat(@max(1, g.mask_ui / 2 * slots));
    var up: f64 = std.math.inf(f64);
    var down: f64 = std.math.inf(f64);
    for (slots / 2 - half..slots / 2 + half) |k| {
        up = @min(up, above[k]);
        down = @min(down, under[k]);
    }
    const need = g.mask_v / 2;
    var left: usize = slots / 2;
    while (left > 0 and above[left - 1] > need and under[left - 1] > need) left -= 1;
    var right: usize = slots / 2;
    while (right < slots and above[right] > need and under[right] > need) right += 1;
    const margin = @min(up, down);
    return .{
        .net = 0,
        .part = "",
        .group = 0,
        .margin_v = margin,
        .height_v = up + down,
        .width_ui = @as(f64, @floatFromInt(right - left)) / slots,
        .vref = vref,
        .low = lo,
        .high = hi,
        .ok = margin >= need,
        .samples = x,
        .ui = ui,
        .middle = middle,
    };
}

/// Draws eyes as one SVG picture, `across` in a row.
pub fn draw(w: *std.Io.Writer, board: *const Board, config: *const Config, eyes: []const Eye) !void {
    const across = 4;
    const bw = 300;
    const bh = 210;
    const rows = (eyes.len + across - 1) / across;
    try w.print("<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {d} {d}\" font-family=\"sans-serif\" font-size=\"12\"><rect width=\"100%\" height=\"100%\" fill=\"#fff\"/>\n", .{ across * bw, rows * bh });
    for (eyes, 0..) |e, i| {
        const g = config.groups[e.group];
        const x0: f64 = @floatFromInt(i % across * bw + 10);
        const y0: f64 = @floatFromInt(i / across * bh + 26);
        const pw = bw - 20;
        const ph = bh - 40;
        const span = @max(0.1, e.high - e.low);
        const y = struct {
            fn f(eye: Eye, top: f64, s: f64, v: f64) f64 {
                return top + (eye.high - v) / s * ph;
            }
        }.f;
        const name = board.nets[e.net].name;
        try w.print("<text x=\"{d}\" y=\"{d}\">{s} at {s}: {d:.0} mV</text>\n", .{ x0, y0 - 8, name[if (std.mem.findScalarLast(u8, name, '/')) |k| k + 1 else 0..], e.part, 1000 * e.margin_v });
        try w.print("<g fill=\"none\" stroke=\"#1b6ca8\" stroke-opacity=\"0.13\">\n", .{});
        // One and a half bits, around the middle.
        var t = e.middle + 13 * e.ui;
        var n: usize = 0;
        while (t + e.ui < @as(f64, @floatFromInt(e.samples.len)) and n < 250) : (t += e.ui) {
            n += 1;
            try w.print("<polyline points=\"", .{});
            for (0..61) |k| {
                const q = @as(f64, @floatFromInt(k)) / 60;
                try w.print("{d:.1},{d:.1} ", .{ x0 + q * pw, y(e, y0, span, e.samples[@intFromFloat(t + (q - 0.5) * 1.5 * e.ui)]) });
            }
            try w.print("\"/>\n", .{});
        }
        try w.print("</g>\n", .{});
        if (g.mask_v > 0 and g.mask_ui > 0) {
            const mw = g.mask_ui / 1.5 * pw;
            try w.print("<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" fill=\"{s}\" fill-opacity=\"0.45\"/>\n", .{ x0 + (pw - mw) / 2, y(e, y0, span, e.vref + g.mask_v / 2), mw, g.mask_v / span * ph, if (e.ok) "#7a7a7a" else "#d03030" });
        }
    }
    try w.print("</svg>\n", .{});
}
