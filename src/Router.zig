//! Connects the nets by negotiated congestion (the PathFinder algorithm). Nets may
//! overlap at first. Each round the price of overlapping rises, until every net has found
//! a path of its own. A net with a copper pour only needs links between the islands that
//! the other nets' tracks cut the pour into, so it takes part in every round.
const std = @import("std");
const Space = @import("Space.zig");
const Board = @import("Board.zig");
const Size = Space.Size;
const Shape = @import("geom.zig").Shape;
const geom = @import("geom.zig");
const Point = geom.Point;
const pages = @import("pages.zig");
const pair = @import("pair.zig");
const Wire = pair.Wire;
const Tuner = @import("Tuner.zig");
const Resume = @import("Resume.zig");
const Nearby = @import("Nearby.zig");
const Router = @This();

/// Grid nodes from one piece of copper to another. A change of layer is a via.
pub const Link = struct {
    nodes: []const u32,
    /// Size of the track or via that arrives at this node.
    size: []const Size,

    /// Index of the last node of the straight track that starts at `i`.
    pub fn runEnd(l: Link, i: usize, area: u32) usize {
        const n = l.nodes;
        const step = @as(i64, n[i + 1]) - n[i];
        var j = i + 1;
        while (j + 1 < n.len and @as(i64, n[j + 1]) - n[j] == step and n[j + 1] % area != n[j] % area and
            l.size[j + 1] == l.size[j]) j += 1;
        return j;
    }
};
pub const Apart = struct { net: u16, mate: u16, by: f64 };
pub const LongWay = struct { net: u16, length: f64, straight: f64 };
pub const Result = struct {
    links: []const []const Link,
    /// Per net: its half of each stretch where a differential pair runs side by side.
    wires: []const []const Wire,
    /// Per net: all its tracks and vias, if they are not all on the grid because some were made
    /// longer, or come from an earlier result. Replaces the others.
    tuned: []const ?[]const Stroke,
    /// How many of the nets that were complete in an earlier result were rerouted.
    moved: u32 = 0,
    lengths: Tuner.Report = .{},
    /// Connections that could not be made.
    missing: usize,
    /// Per net: a node on each piece of copper that is still cut off.
    gaps: []const []const u32,
    cost: f64,
    vias: u32,
    length_mm: f64,
    /// Differential pairs, how many of them run side by side, and for what share of their length.
    pairs: u32 = 0,
    coupled: u32 = 0,
    coupled_share: f64 = 0,
    /// Finished pairs with track lengths that differ by more than `pair_apart_mm`.
    apart: []const Apart = &.{},
    rounds: u32,

    pub fn betterThan(a: Result, b: Result) bool {
        return if (a.missing != b.missing) a.missing < b.missing else a.cost < b.cost - 1e-6;
    }
};

/// Tells a run to finish early with what it has.
pub const Stop = struct {
    io: std.Io,
    /// No more negotiation after this.
    negotiate_until: ?std.Io.Timestamp = null,
    /// No more clean-up after this.
    until: ?std.Io.Timestamp = null,
    asked: ?*const std.atomic.Value(bool) = null,
    /// Route nets anew that don't get the right length otherwise, and until when.
    fit: bool = true,
    fit_until: ?std.Io.Timestamp = null,

    fn past(s: Stop, time: ?std.Io.Timestamp) bool {
        if (s.asked) |a| if (a.load(.monotonic)) return true;
        return if (time) |t| std.Io.Clock.awake.now(s.io).nanoseconds >= t.nanoseconds else false;
    }
    pub fn negotiation(s: Stop) bool {
        return s.past(s.negotiate_until);
    }
    pub fn fitting(s: Stop) bool {
        return !s.fit or s.past(s.fit_until);
    }
    pub fn cleanup(s: Stop) bool {
        return s.past(s.until);
    }
};

/// A row of grid points.
const Spot = struct { index: u32, len: u16, kind: u16 };
pub const Net = struct {
    links: std.ArrayList(Link) = .empty,
    /// Where this net's tracks and vias keep other nets away.
    spots: std.ArrayList(Spot) = .empty,
    /// Grid points of its new vias. Only kept up to date while the net is being routed.
    vias: std.ArrayList(u32) = .empty,
    gaps: std.ArrayList(u32) = .empty,
    wires: []const Wire = &.{},
    /// See `Result.tuned`.
    tuned: ?[]const Stroke = null,
    /// The nets that are routed together with this one, itself first. Empty for the second
    /// net of a pair, which goes with the first.
    unit: []const u16 = &.{},
    active: bool = false,
    /// Routed since it was last ripped up, even if with gaps.
    routed: bool = false,
    pour: ?usize = null,
    /// Known to have no pad that is walled in by copper that can't move.
    reachable: bool = false,
    /// Around its pads.
    box: Bounds = undefined,
};
/// A place the search can go on from. Costs are never below 0, so the bits of the floats sort
/// like the floats themselves, and both fit in one number to compare.
const Open = extern struct {
    /// Inverted: on a tie, go on from the path that is further along.
    cost_bits: u32,
    f_bits: u32,
    node: u32,

    /// `total` is the cost so far plus the estimate to go.
    fn init(total: f32, so_far: f32, node: u32) Open {
        return .{ .cost_bits = ~@as(u32, @bitCast(so_far)), .f_bits = @bitCast(total), .node = node };
    }
    fn f(o: Open) f32 {
        return @bitCast(o.f_bits);
    }
    fn cost(o: Open) f32 {
        return @bitCast(~o.cost_bits);
    }
    fn key(o: *const Open) u64 {
        return @as(u64, o.f_bits) << 32 | o.cost_bits;
    }
};
/// Binary heap, smallest key first. Most of a search is spent in here, and which child is
/// smaller is a coin toss, so `pop` picks it without a branch.
const Queue = struct {
    items: std.ArrayList(Open) = .empty,

    const empty: Queue = .{};
    fn deinit(q: *Queue, gpa: std.mem.Allocator) void {
        q.items.deinit(gpa);
    }
    fn clearRetainingCapacity(q: *Queue) void {
        q.items.clearRetainingCapacity();
    }
    fn push(q: *Queue, gpa: std.mem.Allocator, new: Open) !void {
        try q.items.append(gpa, new);
        q.rise(q.items.items.len - 1, new);
    }
    fn pop(q: *Queue) ?Open {
        const last = q.items.pop() orelse return null;
        const items = q.items.items;
        if (items.len == 0) return last;
        const first = items[0];
        // The last one nearly always belongs far down, so move the hole all the way first.
        var hole: usize = 0;
        while (2 * hole + 2 < items.len) {
            const left = 2 * hole + 1;
            const child = left + @intFromBool(items[left + 1].key() < items[left].key());
            items[hole] = items[child];
            hole = child;
        }
        if (2 * hole + 1 < items.len) {
            items[hole] = items[2 * hole + 1];
            hole = 2 * hole + 1;
        }
        q.rise(hole, last);
        return first;
    }
    /// Puts `new` in the free place `from` or above it.
    fn rise(q: *Queue, from: usize, new: Open) void {
        const items = q.items.items;
        var hole = from;
        while (hole > 0) {
            const parent = (hole - 1) / 2;
            if (new.key() >= items[parent].key()) break;
            items[hole] = items[parent];
            hole = parent;
        }
        items[hole] = new;
    }
};
/// There is one of these for each grid point and thread, so keep it small.
const State = struct {
    cost: f32,
    seen: u16,
    from: u8,
    size: Size = .full,

    comptime {
        std.debug.assert(@sizeOf(State) == 8);
    }
};
const Label = struct { of: u16, piece: u16 };
pub const Bounds = struct {
    x0: i32,
    y0: i32,
    x1: i32,
    y1: i32,
    layers: u32,

    fn with(a: Bounds, b: Bounds) Bounds {
        return .{ .x0 = @min(a.x0, b.x0), .y0 = @min(a.y0, b.y0), .x1 = @max(a.x1, b.x1), .y1 = @max(a.y1, b.y1), .layers = a.layers | b.layers };
    }
    pub fn overlaps(a: Bounds, b: Bounds) bool {
        return a.x0 <= b.x1 and b.x0 <= a.x1 and a.y0 <= b.y1 and b.y0 <= a.y1;
    }
};

/// `from` values: 0-7 a step in that direction, `start`, or `via` + the layer left.
const start = 254;
const via = 100;
const dx = [8]i32{ 1, 1, 0, -1, -1, -1, 0, 1 };
const dy = [8]i32{ 0, 1, 1, 1, 0, -1, -1, -1 };

gpa: std.mem.Allocator,
/// Holds the results.
arena: std.mem.Allocator,
s: *const Space,
rng: std.Random.DefaultPrng,
nets: []Net,
/// Per kind and node: how many nets keep it from being used.
users: [][]u8,
/// Per kind and node: how often nets clashed there.
history: [][]u16,
clash_cost: f32,
/// Clashes are forbidden, not just expensive.
strict: bool = false,
/// Search fast rather than for the very best path, and give up long searches for a free one.
quick: bool = false,
/// Give up on a path that takes long to find.
hasty: bool = false,
/// Mend what the negotiation left open.
repair_after: bool = false,
show_progress: bool = false,
/// Earlier tracks to start from.
resumed: ?*const Resume = null,
/// Nets that are missing connections already and are not worth another try now.
given_up: []const u16 = &.{},
/// Only kept when there are such tracks.
nearby: ?Nearby = null,
stop: ?Stop = null,

workers: []Worker,
/// Holds the links of finished rounds. The workers' arenas hold those of the current one.
kept: std.heap.ArenaAllocator,
/// Nodes the current net already keeps away, for one kind at a time. All zero in between.
marks: []bool,
strokes: std.ArrayList(Stroke) = .empty,
points: std.ArrayList(u32) = .empty,

/// One straight track, or a via if `layer` is null.
pub const Stroke = struct {
    pts: [2]Point,
    half: f64,
    drill_r: f64 = 0,
    layer: ?u32,

    fn shape(t: *const Stroke) Shape {
        return .{ .pts = t.pts[0..if (t.layer == null) 1 else 2] };
    }
    /// Where it keeps copper of some kind away.
    fn layersFor(t: *const Stroke, kind: Space.Kind) @TypeOf(kind.layers) {
        const l = t.layer orelse return kind.layers;
        if (kind.what == .via) return kind.layers;
        var out: @TypeOf(kind.layers) = .empty;
        if (kind.layers.isSet(l)) out.set(l);
        return out;
    }
};

/// What a thread needs to route a net while others do the same.
/// Terminals of a net, and a place between them.
pub const Detour = struct { from: u32, to: u32, past: u32 };
pub const Worker = struct {
    r: *Router,
    arena: std.heap.ArenaAllocator,
    /// Search state per node, valid if `seen` matches `search`.
    at: []State,
    search: u16 = 0,
    queue: Queue = .empty,
    /// Boxes round the pieces the current search may end at.
    targets: std.ArrayList(Bounds) = .empty,
    /// Which piece of the current net's copper a node belongs to, if `of` matches `labels`.
    label: []Label,
    labels: u16 = 0,
    /// Per kind: where the other net of the pair keeps the current one away.
    avoid: [][]bool,
    avoided: std.ArrayList(Spot) = .empty,
    /// The way between two terminals has to lead past this node.
    detour: ?Detour = null,
    /// Gives up on a pair that has no room to run side by side, instead of routing it one by one.
    together: bool = false,
    strokes: std.ArrayList(Stroke) = .empty,
    todo: std.ArrayList(u32) = .empty,

    /// Routes a net, or both nets of a pair.
    pub fn routeUnit(w: *Worker, net: u16) !void {
        const r = w.r;
        const unit = r.nets[net].unit;
        if (unit.len < 2) return w.route(net);
        // If a net can't get to its end of the pair, there may be more room further from the pads.
        var temp: std.heap.ArenaAllocator = .init(r.gpa);
        defer temp.deinit();
        const all = try w.legs(temp.allocator(), unit);
        // If that is too much, only the longest leg.
        for ([_]usize{ all.len, 1 }, 0..) |count, i| {
            if (all.len < count or (i == 1 and all.len == 1)) break;
            for ([_]usize{ 0, 8, 16 }) |off| {
                const wires = try w.wiresFor(unit, all[0..count], off);
                if (wires[0].len == 0) break;
                if (try w.routeBoth(unit, wires)) return;
                for (unit) |m| r.ripUpOne(m);
            }
        }
        if (!w.together) _ = try w.routeBoth(unit, @splat(&.{}));
    }

    /// Side by side tracks for as many of the legs as have room, clear of each other.
    fn wiresFor(w: *Worker, unit: []const u16, some: []const Leg, off: usize) ![2][]const Wire {
        const r = w.r;
        const s = r.s;
        const keep = w.arena.allocator();
        var out: [2]std.ArrayList(Wire) = @splat(.empty);
        defer w.forget();
        const c = s.board.nets[unit[0]].class;
        for (some, 1..) |leg, n| {
            // Under a chip the pair may only have room some way from its pads.
            const found = for ([_]f64{ 1, 2, 4 }) |times| {
                if (try w.findWires(unit, leg, times * s.config.pair_fan_mm, off)) |x| break x;
            } else continue;
            for (&out, found) |*list, x| try list.append(keep, x);
            if (n == some.len) break;
            w.forget();
            for (unit, out) |m, list| {
                r.nets[m].wires = list.items;
                defer r.nets[m].wires = &.{};
                try w.keepAway(m, &.{ s.pair_kind[c], s.lead_kind[c] });
            }
        }
        return .{ out[0].items, out[1].items };
    }

    /// Routes the rest of a pair. Returns false if something is still missing.
    fn routeBoth(w: *Worker, unit: []const u16, wires: [2][]const Wire) !bool {
        const r = w.r;
        // The first net keeps clear of the other's wire, the second of all of the first. If the
        // first gets in the way of the second, they swap.
        const orders = [_][2]usize{ .{ 0, 1 }, .{ 1, 0 } };
        var walled_in = true;
        for (orders) |order| {
            w.startPair(unit, wires);
            for (order) |i| {
                try w.keepClearOf(unit[1 - i]);
                defer w.forget();
                try w.route(unit[i]);
            }
            if (r.missingIn(unit[0]) == 0) return true;
            walled_in = walled_in and r.nets[unit[order[0]]].gaps.items.len == 0;
        }
        // Each has a way, but takes it across the other's pads. So the first leaves the second's
        // way out of its pads free.
        if (!walled_in) return false;
        var way_out: std.ArrayList(Stroke) = .empty;
        defer way_out.deinit(r.gpa);
        for (orders) |order| {
            const first = unit[order[0]];
            const second = unit[order[1]];
            w.startPair(unit, wires);
            {
                try w.keepClearOf(first);
                defer w.forget();
                try w.route(second);
            }
            try w.wayOut(second, &way_out);
            w.startPair(unit, wires);
            {
                try w.keepClearOf(second);
                defer w.forget();
                try w.avoidStrokes(second, &r.s.kindsOf(second), way_out.items);
                try w.route(first);
            }
            try w.keepClearOf(first);
            defer w.forget();
            try w.route(second);
            if (r.missingIn(unit[0]) == 0) return true;
        }
        return false;
    }
    fn startPair(w: *Worker, unit: []const u16, wires: [2][]const Wire) void {
        for (unit, wires) |m, x| {
            w.r.ripUpOne(m);
            w.r.nets[m].wires = x;
        }
    }
    /// The net's tracks and vias close to its pads.
    fn wayOut(w: *Worker, net: u16, out: *std.ArrayList(Stroke)) !void {
        const r = w.r;
        const reach_mm = 2;
        try r.strokesOf(net, &w.strokes);
        out.clearRetainingCapacity();
        for (r.s.terminals[net]) |t| {
            const hub = r.middle(t.nodes);
            for (w.strokes.items) |stroke| {
                const pts = stroke.pts;
                const i: usize = if (pts[0].sub(hub).len() <= reach_mm) 0 else if (pts[1].sub(hub).len() <= reach_mm) 1 else continue;
                const way = pts[1 - i].sub(pts[i]);
                var part = stroke;
                const share = @min(1, reach_mm / @max(way.len(), 1e-9));
                part.pts = .{ pts[i], .{ .x = pts[i].x + share * way.x, .y = pts[i].y + share * way.y } };
                try out.append(r.gpa, part);
            }
        }
    }

    pub fn keepClearOf(w: *Worker, other: u16) !void {
        try w.keepAway(other, &w.r.s.kindsOf(other));
    }
    fn keepAway(w: *Worker, other: u16, kinds: []const usize) !void {
        try w.r.strokesOf(other, &w.strokes);
        try w.avoidStrokes(other, kinds, w.strokes.items);
    }
    fn avoidStrokes(w: *Worker, other: u16, kinds: []const usize, strokes: []const Stroke) !void {
        const s = w.r.s;
        const class = s.board.classOf(other);
        for (kinds, 0..) |k, i| {
            if (std.mem.indexOfScalar(usize, kinds[0..i], k) != null) continue;
            const kind = s.kinds[k];
            for (strokes) |*stroke| try w.avoidCopper(k, stroke.shape(), s.reachFrom(kind, stroke.half, class.clearance, stroke.drill_r), stroke.layersFor(kind));
        }
    }
    fn avoidCopper(w: *Worker, k: usize, shape: geom.Shape, reach_mm: f64, layers: Board.LayerSet) !void {
        const s = w.r.s;
        const is_via = s.kinds[k].what == .via;
        var it = s.near(shape, reach_mm);
        while (it.next()) |xy| {
            var l = layers.iterator(.{});
            while (l.next()) |layer| {
                const index: u32 = if (is_via) xy else @intCast(layer * s.area + xy);
                if (!w.avoid[k][index]) {
                    w.avoid[k][index] = true;
                    try w.avoided.append(w.r.gpa, .{ .index = index, .len = 1, .kind = @intCast(k) });
                }
                if (is_via) break;
            }
        }
    }
    /// Without a link, there was no way.
    const Hop = struct { from: u32, to: u32, link: ?Link };
    /// Joins the net's terminals in the order asked for. Each leg keeps clear of the ones
    /// before and of the pads whose turn it isn't. Legs without a way stay open, as another way
    /// round would break the order.
    fn routeInOrder(w: *Worker, a: std.mem.Allocator, net: u16) ![]const Hop {
        const r = w.r;
        const s = r.s;
        const n = &r.nets[net];
        const terms = s.terminals[net];
        const order = s.orders[net];
        const c = s.board.nets[net].class;
        const kinds = [_]usize{ s.track_kind[c], s.mid_kind[c], s.neck_kind[c], s.via_kind[c], s.small_kind[c] };
        var out: std.ArrayList(Hop) = .empty;
        defer w.forget();
        for (order.stops[0 .. order.stops.len - 1], order.stops[1..]) |from, to| {
            const hub = r.middle(terms[from].nodes);
            var start_nodes: std.ArrayList(u32) = .empty;
            try start_nodes.appendSlice(a, terms[from].nodes);
            // The way out of a chip may be shared.
            for (out.items) |h| if (h.to == from) if (h.link) |link| for (link.nodes) |node| {
                if (s.point(node).sub(hub).len() <= order.stub_mm) try start_nodes.append(a, node);
            };
            w.forget();
            try w.keepAway(net, &kinds);
            // Leaving is only possible where the leg before is ignored.
            for (w.avoided.items) |x| if (s.point(x.index).sub(hub).len() <= order.stub_mm) {
                w.avoid[x.kind][x.index] = false;
            };
            for (order.stops) |other| if (other != from and other != to) for (terms[other].items) |item| for (item.shapes) |shape| for (kinds, 0..) |k, i| {
                if (std.mem.indexOfScalar(usize, kinds[0..i], k) == null) try w.avoidCopper(k, shape, s.kinds[k].r + s.board.classOf(net).clearance, item.layers);
            };
            w.newLabels();
            var two: [2]Piece = .{ .{ .nodes = start_nodes, .box = r.bounds(start_nodes.items) }, .{ .nodes = .empty, .box = r.bounds(terms[to].nodes) } };
            try two[1].nodes.appendSlice(a, terms[to].nodes);
            for (two, 0..) |p, i| for (p.nodes.items) |node| w.setLabel(node, @intCast(i));
            const link = w.findPath(net, &two, 0, if (r.strict) 1_000_000 else std.math.maxInt(usize)) catch |e| switch (e) {
                error.LongSearch => null,
                else => return e,
            };
            if (link) |l| try w.addLink(n, l) else try n.gaps.append(w.arena.allocator(), terms[to].nodes[0]);
            try out.append(a, .{ .from = from, .to = to, .link = link });
        }
        return out.items;
    }
    /// Joins two terminals by way of a place in between. Returns nothing if that doesn't work.
    fn routePast(w: *Worker, a: std.mem.Allocator, net: u16, d: Detour) ![]const Hop {
        const r = w.r;
        const s = r.s;
        const n = &r.nets[net];
        const terms = s.terminals[net];
        const c = s.board.nets[net].class;
        const kinds = [_]usize{ s.track_kind[c], s.mid_kind[c], s.neck_kind[c], s.via_kind[c], s.small_kind[c] };
        const past = [1]u32{d.past};
        const stops = [3][]const u32{ terms[d.from].nodes, &past, terms[d.to].nodes };
        const vias = n.vias.items.len;
        defer {
            w.forget();
            n.links.clearRetainingCapacity();
            n.vias.items.len = vias;
        }
        var parts: [2]Link = undefined;
        for (&parts, stops[0..2], stops[1..]) |*part, from, to| {
            w.forget();
            // Neither the other pads nor the first half may offer a shorter way.
            for (terms, 0..) |t, i| if (i != d.from and i != d.to) for (t.items) |item| for (item.shapes) |shape| for (kinds, 0..) |k, j| {
                if (std.mem.indexOfScalar(usize, kinds[0..j], k) == null) try w.avoidCopper(k, shape, s.kinds[k].r + s.board.classOf(net).clearance, item.layers);
            };
            if (n.links.items.len > 0) {
                try w.keepAway(net, &kinds);
                const hub = s.point(d.past);
                const near = 1.5 * (s.width(net, .full) + s.board.classOf(net).clearance);
                for (w.avoided.items) |x| if (s.point(x.index).sub(hub).len() <= near) {
                    w.avoid[x.kind][x.index] = false;
                };
            }
            w.newLabels();
            var two: [2]Piece = .{ .{ .nodes = .empty, .box = r.bounds(from) }, .{ .nodes = .empty, .box = r.bounds(to) } };
            for (&two, [2][]const u32{ from, to }, 0..) |*p, nodes, i| {
                try p.nodes.appendSlice(a, nodes);
                for (nodes) |node| w.setLabel(node, @intCast(i));
            }
            part.* = w.findPath(net, &two, 0, 50_000) catch |e| switch (e) {
                error.LongSearch => null,
                else => return e,
            } orelse return &.{};
            try w.addLink(n, part.*);
        }
        const keep = w.arena.allocator();
        const out = try a.alloc(Hop, 1);
        out[0] = .{ .from = d.from, .to = d.to, .link = .{
            .nodes = try std.mem.concat(keep, u32, &.{ parts[0].nodes, parts[1].nodes[1..] }),
            .size = try std.mem.concat(keep, Size, &.{ parts[0].size, parts[1].size[1..] }),
        } };
        return out;
    }
    fn addLink(w: *Worker, n: *Net, link: Link) !void {
        const area = w.r.s.area;
        try n.links.append(w.arena.allocator(), link);
        for (link.nodes[0 .. link.nodes.len - 1], link.nodes[1..]) |b, c| {
            if (b % area == c % area) try n.vias.append(w.arena.allocator(), b % area);
        }
    }
    fn newLabels(w: *Worker) void {
        if (w.labels == std.math.maxInt(u16)) {
            @memset(w.label, .{ .of = 0, .piece = 0 });
            w.labels = 0;
        }
        w.labels += 1;
    }
    /// Makes one piece of two and the link between them. Returns which one is left.
    fn merge(w: *Worker, a: std.mem.Allocator, pieces: []Piece, one: usize, two: usize, link: ?Link) !usize {
        const keep = if (pieces[two].nodes.items.len > pieces[one].nodes.items.len) two else one;
        const gone = if (keep == two) one else two;
        const into = &pieces[keep];
        const way: []const u32 = if (link) |l| l.nodes else &.{};
        for ([_][]const u32{ way, pieces[gone].nodes.items }) |nodes| for (nodes) |node| {
            if (w.labelOf(node) == @as(u16, @intCast(keep))) continue;
            w.setLabel(node, @intCast(keep));
            try into.nodes.append(a, node);
        };
        into.box = into.box.with(pieces[gone].box).with(w.r.bounds(way));
        pieces[gone].nodes = .empty;
        return keep;
    }
    pub fn forget(w: *Worker) void {
        for (w.avoided.items) |p| w.avoid[p.kind][p.index] = false;
        w.avoided.clearRetainingCapacity();
    }

    const Station = struct { at: Point, pads: [2]Point, layers: u32, terms: [2]usize };

    /// From one place where the two nets have pads next to each other to another.
    const Leg = [2]Station;

    /// The tree that joins these places, longest leg first. Short ones are left out.
    pub fn legs(w: *Worker, a: std.mem.Allocator, unit: []const u16) ![]const Leg {
        const r = w.r;
        const s = r.s;
        const most_apart = 8;
        // Not worth it for less.
        const most_short = 2;
        var list: std.ArrayList(Station) = .empty;
        var used: [2][]bool = undefined;
        for (unit, &used) |m, *u| {
            u.* = try a.alloc(bool, s.terminals[m].len);
            @memset(u.*, false);
        }
        while (true) {
            var best: struct { d: f64 = most_apart, i: usize = 0, j: usize = 0 } = .{};
            for (s.terminals[unit[0]], 0..) |p, i| for (s.terminals[unit[1]], 0..) |n, j| {
                if (used[0][i] or used[1][j]) continue;
                const d = r.middle(p.nodes).sub(r.middle(n.nodes)).len();
                if (d < best.d) best = .{ .d = d, .i = i, .j = j };
            };
            if (best.d == most_apart) break;
            used[0][best.i] = true;
            used[1][best.j] = true;
            const nodes = [2][]const u32{ s.terminals[unit[0]][best.i].nodes, s.terminals[unit[1]][best.j].nodes };
            const p = r.middle(nodes[0]);
            const n = r.middle(nodes[1]);
            try list.append(a, .{ .at = .{ .x = (p.x + n.x) / 2, .y = (p.y + n.y) / 2 }, .pads = .{ p, n }, .layers = r.bounds(nodes[0]).layers & r.bounds(nodes[1]).layers, .terms = .{ best.i, best.j } });
        }
        var out: std.ArrayList(Leg) = .empty;
        var joined: usize = 1;
        while (joined < list.items.len) : (joined += 1) {
            var next: struct { d: f64 = std.math.inf(f64), from: usize = 0, to: usize = 0 } = .{};
            for (list.items[0..joined], 0..) |x, i| for (list.items[joined..], joined..) |y, j| {
                const d = x.at.sub(y.at).len();
                if (d < next.d) next = .{ .d = d, .from = i, .to = j };
            };
            if (next.d > most_short) try out.append(a, .{ list.items[next.from], list.items[next.to] });
            std.mem.swap(Station, &list.items[joined], &list.items[next.to]);
        }
        std.mem.sort(Leg, out.items, {}, struct {
            fn f(_: void, x: Leg, y: Leg) bool {
                return x[0].at.sub(x[1].at).len() > y[0].at.sub(y[1].at).len();
            }
        }.f);
        return out.items;
    }

    /// Finds a way for both nets of a pair side by side, on one layer, from near one pair of
    /// pads to near another.
    fn findWires(w: *Worker, unit: []const u16, ends: Leg, fan: f64, least_off: usize) !?[2]Wire {
        const r = w.r;
        const s = r.s;
        var temp: std.heap.ArenaAllocator = .init(r.gpa);
        defer temp.deinit();
        const a = temp.allocator();
        const net = unit[0];
        const class = s.board.nets[net].class;
        const k = s.pair_kind[class];
        const owner = s.ownerOf(k, net);
        const apart: f64 = 2 * s.config.pair_split_cost;
        const history_cost = s.config.history_cost;
        w.newSearch();
        w.queue.clearRetainingCapacity();
        const atLeast = struct {
            fn f(p: Point, to: Point, radius: f64) f32 {
                return @floatCast(2 * @max(0, p.sub(to).len() - radius) * (1 - 1e-6));
            }
        }.f;
        var it = s.near(.{ .pts = &.{ends[0].at} }, fan);
        while (it.next()) |xy| for (s.routable, 0..) |ok, l| {
            const node: u32 = @intCast(l * s.area + xy);
            // Side by side it only runs where both nets belong. The steps don't change layers.
            if (!ok or !s.belongsOn(net, l) or !s.belongsOn(unit[1], l)) continue;
            if ((s.own[k][node] != 0 and s.own[k][node] != owner) or (r.strict and r.users[k][node] > 0) or w.avoid[k][node]) continue;
            const p = s.point(xy);
            const cost: f32 = @floatCast(apart * p.sub(ends[0].at).len() + w.viasTo(ends[0], l));
            w.at[node] = .{ .cost = cost, .seen = w.search, .from = start };
            try w.queue.push(r.gpa, .init(cost + r.pull() * atLeast(p, ends[1].at, fan), cost, node));
        };
        var best: struct { cost: f64 = std.math.inf(f64), node: u32 = 0 } = .{};
        var steps: usize = 0;
        while (w.queue.pop()) |open| {
            if (open.f() >= best.cost) break;
            steps += 1;
            if (r.quick and steps > 500_000) break;
            if (r.hasty and steps > 50_000) break;
            const node = open.node;
            const base = w.at[node].cost;
            if (open.cost() > base) continue;
            const layer = node / s.area;
            const here = s.point(node);
            const left = here.sub(ends[1].at).len();
            if (left < fan) {
                const total = base + apart * left + w.viasTo(ends[1], layer);
                if (total < best.cost) best = .{ .cost = total, .node = node };
            }
            const from = w.at[node].from;
            for (0..8) |d| {
                const next: u32 = @intCast(@as(i64, node) + dy[d] * @as(i64, s.w) + dx[d]);
                if ((s.own[k][next] != 0 and s.own[k][next] != owner) or w.avoid[k][next]) continue;
                const users = r.users[k][next];
                if (r.strict and users > 0) continue;
                const len: f32 = @floatCast(if (d % 2 == 0) s.grid else s.grid * std.math.sqrt2);
                var cost = base + 2 * len * (s.layer_cost[layer] + history_cost * @as(f32, @floatFromInt(r.history[k][next])) + r.clash_cost * @as(f32, @floatFromInt(users)));
                if (from < 8) {
                    const turn = @abs(@as(i32, @intCast(d)) - from);
                    if (@min(turn, 8 - turn) > 1) continue;
                    if (turn != 0) cost += 2 * s.config.bend_cost;
                }
                if (w.known(next, cost)) continue;
                w.at[next] = .{ .cost = cost, .seen = w.search, .from = @intCast(d) };
                try w.queue.push(r.gpa, .init(cost + r.pull() * atLeast(s.point(next), ends[1].at, fan), cost, next));
            }
        }
        if (best.cost == std.math.inf(f64)) return null;
        const path = (try w.trace(best.node)).nodes;
        // Take a little off the ends until both have room to get onto the grid.
        const most_off = least_off + 20;
        for (least_off..most_off) |off_a| {
            const from = @min(off_a, path.len);
            for (least_off..most_off) |off_b| {
                if (path.len < from + off_b + 5) break;
                switch (try w.makeWires(a, unit, ends, path[from .. path.len - off_b])) {
                    .wires => |x| return x,
                    .bad_start => break,
                    .bad_end => continue,
                }
            }
        }
        return null;
    }
    fn viasTo(w: *Worker, station: Station, layer: usize) f64 {
        return if (station.layers & layerBit(@intCast(layer)) != 0) 0 else 2 * w.r.s.config.via_cost;
    }

    /// Makes two tracks out of the path of a pair.
    fn makeWires(w: *Worker, a: std.mem.Allocator, unit: []const u16, ends: [2]Station, path: []const u32) !union(enum) { wires: [2]Wire, bad_start, bad_end } {
        const r = w.r;
        const s = r.s;
        const class = s.board.classOf(unit[0]);
        const c = s.board.nets[unit[0]].class;
        var middle_line: std.ArrayList(Point) = .empty;
        const line: Link = .{ .nodes = path, .size = blk: {
            const size = try a.alloc(Size, path.len);
            @memset(size, .full);
            break :blk size;
        } };
        var i: usize = 0;
        try middle_line.append(a, s.point(path[0]));
        while (i + 1 < path.len) {
            i = line.runEnd(i, s.area);
            try middle_line.append(a, s.point(path[i]));
        }
        const apart = class.pair_width + class.pair_gap;
        var sides: [2][]Point = .{ try pair.beside(a, middle_line.items, apart / 2), try pair.beside(a, middle_line.items, -apart / 2) };
        // Give each net the side its pads are on.
        var sum: [2]f64 = .{ 0, 0 };
        for (ends, [_]bool{ true, false }) |e, first| for (0..2) |m| for (0..2) |side| {
            const t = sides[side];
            sum[m ^ side] += e.pads[m].sub(if (first) t[0] else t[t.len - 1]).len();
        };
        if (sum[1] < sum[0]) std.mem.swap([]Point, &sides[0], &sides[1]);

        // The search took the pads of both nets for its own, but each track has to keep clear
        // of the other net's.
        for (unit, sides) |m, side| for (s.board.items) |item| {
            if (item.net != s.mate[m] or (item.hole == null and !item.layers.isSet(path[0] / s.area))) continue;
            const clear = class.pair_width / 2 + @max(class.clearance, item.clearance);
            const hole_clear = class.pair_width / 2 + s.board.rules.hole_clearance;
            for (side[0 .. side.len - 1], side[1..]) |p, q| {
                const steps: usize = @intFromFloat(@ceil(p.sub(q).len() / 0.05));
                for (0..steps + 1) |j| {
                    const t = @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(@max(1, steps)));
                    const at: Point = .{ .x = p.x + (q.x - p.x) * t, .y = p.y + (q.y - p.y) * t };
                    const near_hole = if (item.hole) |h| h.shape.distance(at).d < hole_clear else false;
                    const near_pad = for (item.shapes) |shape| {
                        if (item.layers.isSet(path[0] / s.area) and shape.distance(at).d < clear) break true;
                    } else false;
                    if (near_hole or near_pad)
                        return if (at.sub(ends[0].at).len() < at.sub(ends[1].at).len()) .bad_start else .bad_end;
                }
            }
        };

        // Lead each end to a grid node.
        const lead = s.lead_kind[c];
        const need = class.pair_width + class.clearance;
        const need_round = @sqrt(need * need + s.grid * s.grid / 2);
        var nodes: [2][2]u32 = undefined; // per net and end
        for (0..2) |end| {
            var tips: [2][2]Point = undefined;
            for (sides, &tips) |t, *tip| tip.* = if (end == 0) .{ t[0], t[1] } else .{ t[t.len - 1], t[t.len - 2] };
            var best: struct { d: f64 = std.math.inf(f64), n: [2]u32 = undefined } = .{};
            var options: [2]std.ArrayList(u32) = @splat(.empty);
            for (unit, tips, 0..) |m, tip, j| {
                var it = s.near(.{ .pts = &.{tip[0]} }, 2.5 * s.grid);
                while (it.next()) |xy| {
                    const node: u32 = path[0] / s.area * s.area + xy;
                    const p = s.point(xy);
                    const other = tips[1 - j];
                    if ((geom.Shape{ .pts = &other }).distance(p).d < need_round) continue;
                    if (try w.hasRoom(m, lead, tip[0], node)) try options[j].append(a, node);
                }
            }
            for (options[0].items) |x| for (options[1].items) |y| {
                const px = s.point(x);
                const py = s.point(y);
                const d = px.sub(tips[0][0]).len() + py.sub(tips[1][0]).len();
                if (d >= best.d or px.sub(py).len() < need_round) continue;
                const sx = [2]Point{ tips[0][0], px };
                const sy = [2]Point{ tips[1][0], py };
                if (@min(pair.gap(sx, sy), pair.gap(sx, tips[1]), pair.gap(tips[0], sy)) < class.pair_width + class.clearance - 1e-6) continue;
                if ((geom.Shape{ .pts = &sy }).distance(px).d < need_round or (geom.Shape{ .pts = &sx }).distance(py).d < need_round) continue;
                best = .{ .d = d, .n = .{ x, y } };
            };
            if (best.d == std.math.inf(f64)) return if (end == 0) .bad_start else .bad_end;
            nodes[0][end] = best.n[0];
            nodes[1][end] = best.n[1];
        }
        const keep = w.arena.allocator();
        const centre = try keep.dupe(u32, path);
        var out: [2]Wire = undefined;
        for (&out, sides, nodes) |*wire, side, n| {
            const pts = try keep.alloc(Point, side.len + 2);
            pts[0] = s.point(n[0]);
            @memcpy(pts[1..][0..side.len], side);
            pts[pts.len - 1] = s.point(n[1]);
            wire.* = .{ .pts = pts, .layer = path[0] / s.area, .width = class.pair_width, .ends = n, .centre = centre };
        }
        return .{ .wires = out };
    }
    /// Is there room for a short track from a point off the grid to `node`? If all four grid
    /// points around every place on the way are free, there is.
    fn hasRoom(w: *Worker, net: u16, lead: usize, from: Point, node: u32) !bool {
        const r = w.r;
        const s = r.s;
        const to = s.point(node);
        const steps: usize = 1 + @as(usize, @intFromFloat(@ceil(to.sub(from).len() / s.grid * 8)));
        for (0..steps + 1) |i| {
            const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(steps));
            const gx = (from.x + (to.x - from.x) * t - s.origin.x) / s.grid;
            const gy = (from.y + (to.y - from.y) * t - s.origin.y) / s.grid;
            for ([_]f64{ @floor(gx + 1e-6), @ceil(gx - 1e-6) }) |x| for ([_]f64{ @floor(gy + 1e-6), @ceil(gy - 1e-6) }) |y| {
                const n = node / s.area * s.area + @as(u32, @intFromFloat(y)) * s.w + @as(u32, @intFromFloat(x));
                if (!r.isOpen(lead, net, n) or w.avoid[lead][n]) return false;
            };
        }
        return true;
    }

    /// Joins all copper of one net. The net must have been ripped up.
    pub fn route(w: *Worker, net: u16) !void {
        const r = w.r;
        var temp: std.heap.ArenaAllocator = .init(r.gpa);
        defer temp.deinit();
        const a = temp.allocator();
        const n = &r.nets[net];

        const hops = if (w.detour) |d| try w.routePast(a, net, d) else if (r.s.orders[net].stops.len > 0 and n.pour == null and n.wires.len == 0) try w.routeInOrder(a, net) else &.{};
        var pieces: std.ArrayList(Piece) = .empty;
        w.newLabels();
        for (r.s.terminals[net]) |t| {
            if (n.pour) |p| {
                if (w.labelOf(t.nodes[0]) != null) continue; // the pour already joins it to another
                try pieces.append(a, try w.flood(a, r.s.pours[p], t.nodes, @intCast(pieces.items.len)));
            } else {
                var piece: Piece = .{ .nodes = .empty, .box = undefined };
                try piece.nodes.appendSlice(a, t.nodes);
                for (t.nodes) |node| w.setLabel(node, @intCast(pieces.items.len));
                piece.box = r.bounds(t.nodes);
                try pieces.append(a, piece);
            }
        }

        for (n.wires) |wire| {
            var piece: Piece = .{ .nodes = .empty, .box = r.bounds(&wire.ends) };
            for (wire.ends) |node| {
                w.setLabel(node, @intCast(pieces.items.len));
                try piece.nodes.append(a, node);
            }
            try pieces.append(a, piece);
        }

        var left = pieces.items.len;
        var current: usize = 0;
        if (w.detour != null) for (hops) |h| try w.addLink(n, h.link.?);
        for (hops) |h| {
            const one = w.labelOf(r.s.terminals[net][h.from].nodes[0]).?;
            const two = w.labelOf(r.s.terminals[net][h.to].nodes[0]).?;
            if (one == two) continue;
            current = try w.merge(a, pieces.items, one, two, h.link);
            left -= 1;
        }
        while (left > 1) {
            // Link small islands to big ones; grow other nets outward from one pad.
            if (n.pour != null or pieces.items[current].nodes.items.len == 0) {
                var least: usize = std.math.maxInt(usize);
                for (pieces.items, 0..) |p, i| if (p.nodes.items.len > 0 and p.nodes.items.len < least) {
                    least = p.nodes.items.len;
                    current = i;
                };
            }
            left -= 1;
            const found = w.findPath(net, pieces.items, @intCast(current), if (r.hasty and r.quick) 50_000 else if ((r.strict and n.pour == null) or r.hasty or w.avoided.items.len > 0) 200_000 else if (n.pour == null and !n.reachable) 1_000_000 else std.math.maxInt(usize)) catch |e| switch (e) {
                error.LongSearch => if (n.wires.len > 0 or r.hasty or (r.quick and r.strict)) null else if (try w.shutIn(a, net, pieces.items, 3_000_000)) |p| {
                    try n.gaps.append(w.arena.allocator(), pieces.items[p].nodes.items[0]);
                    for (pieces.items[p].nodes.items) |node| w.label[node].of = 0;
                    pieces.items[p].nodes = .empty;
                    continue;
                } else long: {
                    if (!r.strict and w.avoided.items.len == 0) n.reachable = true;
                    break :long try w.findPath(net, pieces.items, @intCast(current), std.math.maxInt(usize));
                },
                else => return e,
            };
            const link = found orelse {
                try n.gaps.append(w.arena.allocator(), pieces.items[current].nodes.items[0]);
                for (pieces.items[current].nodes.items) |node| w.label[node].of = 0;
                pieces.items[current].nodes = .empty;
                continue;
            };
            try w.addLink(n, link);
            const hit = w.labelOf(link.nodes[link.nodes.len - 1]).?;
            current = try w.merge(a, pieces.items, current, hit, link);
        }
        n.routed = true;
    }

    fn labelOf(w: *Worker, node: u32) ?u16 {
        const l = w.label[node];
        return if (l.of == w.labels) l.piece else null;
    }
    fn setLabel(w: *Worker, node: u32, l: u16) void {
        w.label[node] = .{ .of = w.labels, .piece = l };
    }
    /// Everything the pour joins to `seeds`, with the other nets' tracks where they are now.
    fn flood(w: *Worker, a: std.mem.Allocator, pour: Space.Pour, seeds: []const u32, l: u16) !Piece {
        const r = w.r;
        const s = r.s;
        // Only the distance estimate uses the box, and pours search without one.
        var piece: Piece = .{ .nodes = .empty, .box = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0, .layers = 0 } };
        for (seeds) |node| if (w.labelOf(node) == null) {
            w.setLabel(node, l);
            try piece.nodes.append(a, node);
        };
        const opened = try a.alloc(bool, s.terminals[pour.net].len);
        @memset(opened, false);
        var i: usize = 0;
        while (i < piece.nodes.items.len) : (i += 1) {
            const node = piece.nodes.items[i];
            for ([_]i64{ 1, -1, s.w, -@as(i64, s.w) }) |d| {
                const next: u32 = @intCast(std.math.clamp(@as(i64, node) + d, 0, @as(i64, @intCast(pour.cells.len - 1))));
                if (w.labelOf(next) != null) continue;
                switch (pour.cells[next]) {
                    .none => continue,
                    .pad => {},
                    .pour, .tip => if (r.users[pour.kind][next] > 0) continue,
                }
                w.setLabel(next, l);
                try piece.nodes.append(a, next);
            }
            if (pour.cells[node] == .tip) for (pour.spokesAt(node)) |k| {
                const spoke = pour.spokes[k];
                if (spoke.terminal == 0 or opened[spoke.terminal - 1] or !r.spokeHolds(pour, spoke)) continue;
                for (s.terminals[pour.net][spoke.terminal - 1].nodes) |other| if (w.labelOf(other) == null) {
                    w.setLabel(other, l);
                    try piece.nodes.append(a, other);
                };
            };
            // Reaching a plated hole gives access to the other layers.
            const t = pour.terminal[node];
            if (t == 0 or opened[t - 1]) continue;
            opened[t - 1] = true;
            for (pour.spokesOf(t)) |spoke| if (w.labelOf(spoke.tip) == null and r.spokeHolds(pour, spoke)) {
                w.setLabel(spoke.tip, l);
                try piece.nodes.append(a, spoke.tip);
            };
            for (s.terminals[pour.net][t - 1].nodes) |other| if (w.labelOf(other) == null) {
                w.setLabel(other, l);
                try piece.nodes.append(a, other);
            };
        }
        return piece;
    }

    /// Finds a piece that nothing can get to, if there is one. Such a piece usually sits in
    /// a small pocket, while `findPath` would search the rest of the board before it gave up.
    /// Looks round all pieces in turns, so that the smallest pocket decides how long it takes.
    /// Gives up after `most` places.
    fn shutIn(w: *Worker, a: std.mem.Allocator, net: u16, pieces: []const Piece, most: usize) !?usize {
        const Flood = struct {
            todo: std.ArrayList(u32) = .empty,
            at: usize = 0,
            /// Pieces that met have the same one.
            group: usize,
        };
        const r = w.r;
        const s = r.s;
        const class = s.board.nets[net].class;
        const holes = [_]usize{ s.via_kind[class], s.small_kind[class] };
        const floods = try a.alloc(Flood, pieces.len);
        const sizes = try a.alloc(usize, pieces.len);
        const busy = try a.alloc(bool, pieces.len);
        w.newSearch();
        for (pieces, floods, 0..) |p, *f, i| {
            f.* = .{ .group = i };
            for (p.nodes.items) |n| if (w.at[n].seen != w.search) {
                w.at[n] = .{ .cost = @floatFromInt(i), .seen = w.search, .from = start };
                try f.todo.append(a, n);
            };
        }
        var steps: usize = 0;
        while (true) {
            for (floods, 0..) |*f, i| for (0..64) |_| {
                if (f.at == f.todo.items.len) break;
                steps += 1;
                if (steps > most) return null;
                const n = f.todo.items[f.at];
                f.at += 1;
                const xy = n % s.area;
                var nexts: [8 + 32]u32 = undefined;
                var count: usize = 0;
                // Tracks only run on layers for them, also from copper that is on others too.
                if (s.routable[n / s.area] and w.hasTrackRoom(net, n)) for (0..8) |d| {
                    const next: u32 = @intCast(@as(i64, n) + dy[d] * @as(i64, s.w) + dx[d]);
                    if (!w.hasTrackRoom(net, next)) continue;
                    nexts[count] = next;
                    count += 1;
                };
                if (w.isFree(holes[0], net, xy) or w.isFree(holes[1], net, xy)) for (s.routable, 0..) |ok, l| {
                    const next: u32 = @intCast(l * s.area + xy);
                    // Copper that only a via can get to may lie on a layer without tracks.
                    if (w.labelOf(next) == null and !(ok and w.hasTrackRoom(net, next))) continue;
                    nexts[count] = next;
                    count += 1;
                };
                for (nexts[0..count]) |next| {
                    if (w.at[next].seen == w.search) {
                        const other = floods[@intFromFloat(w.at[next].cost)].group;
                        const own = f.group;
                        if (other != own) for (floods) |*x| if (x.group == own) {
                            x.group = other;
                        };
                        continue;
                    }
                    w.at[next] = .{ .cost = @floatFromInt(i), .seen = w.search, .from = start };
                    try f.todo.append(a, next);
                }
            };
            @memset(sizes, 0);
            @memset(busy, false);
            for (pieces, floods) |p, f| if (p.nodes.items.len > 0) {
                sizes[f.group] += 1;
                busy[f.group] = busy[f.group] or f.at < f.todo.items.len;
            };
            var groups: usize = 0;
            var going: usize = 0;
            for (sizes, busy) |size, on| {
                groups += @intFromBool(size > 0);
                going += @intFromBool(on);
            }
            if (groups < 2) return null;
            // Alone, and with nowhere left to go. Or the only one that still has, as the others
            // would have met it. Pieces that are shut in together can still be joined.
            for (pieces, floods, 0..) |p, f, i| {
                if (p.nodes.items.len > 0 and sizes[f.group] == 1 and (!busy[f.group] or going == 1)) return i;
            }
            if (going < 2) return null;
        }
    }
    /// Does any track the net may have here fit?
    fn hasTrackRoom(w: *Worker, net: u16, node: u32) bool {
        const s = w.r.s;
        if (!s.mayRun(net, node)) return false;
        const narrow = s.trackKind(net, .narrow);
        const full = s.trackKind(net, .full);
        // Looking up how close the pads are takes longest, so leave it for last.
        if (!w.isFree(narrow, net, node)) return false;
        return narrow == full or w.isFree(full, net, node) or s.mayNarrow(net, node);
    }
    /// May the net put this kind of copper here? Never where the other net of a pair is.
    fn isFree(w: *Worker, kind: usize, net: u16, i: u32) bool {
        return w.r.isOpen(kind, net, i) and !w.avoid[kind][i];
    }
    fn visit(w: *Worker, a: std.mem.Allocator, todo: *std.ArrayList(u32), node: u32) !void {
        if (w.at[node].seen == w.search) return;
        w.at[node].seen = w.search;
        try todo.append(a, node);
    }
    fn newSearch(w: *Worker) void {
        if (w.search == std.math.maxInt(u16)) {
            @memset(w.at, .{ .cost = 0, .seen = 0, .from = start });
            w.search = 0;
        }
        w.search += 1;
    }

    /// Are the ends of a search in a small pocket that `source` lies outside of? Then there is no
    /// way, and a look round there says so much sooner than a search from the other side. Only
    /// for searches that keep clear of everything.
    fn closedIn(w: *Worker, net: u16, pieces: []const Piece, source: u16) !bool {
        const most = 4000;
        const r = w.r;
        const s = r.s;
        const class = s.board.nets[net].class;
        const holes = [_]usize{ s.via_kind[class], s.small_kind[class] };
        const neck = s.trackKind(net, .narrow);
        w.newSearch();
        w.todo.clearRetainingCapacity();
        for (pieces, 0..) |p, i| if (i != source) for (p.nodes.items) |n| try w.visit(r.gpa, &w.todo, n);
        var at: usize = 0;
        while (at < w.todo.items.len) : (at += 1) {
            if (at >= most) return false;
            const n = w.todo.items[at];
            if (w.labelOf(n)) |l| if (l == source) return false;
            const xy = n % s.area;
            // This may be more than the search can use, but never less.
            if (s.routable[n / s.area] and w.isFree(neck, net, n)) for (0..8) |d| {
                const next: u32 = @intCast(@as(i64, n) + dy[d] * @as(i64, s.w) + dx[d]);
                if (w.isFree(neck, net, next)) try w.visit(r.gpa, &w.todo, next);
            };
            if (w.isFree(holes[0], net, xy) or w.isFree(holes[1], net, xy)) for (0..s.board.layers.len) |l| {
                const next: u32 = @intCast(l * s.area + xy);
                if (w.isFree(neck, net, next) or w.labelOf(next) != null) try w.visit(r.gpa, &w.todo, next);
            };
        }
        return true;
    }

    /// Cheapest path from piece `source` to any other piece (A*). Fails after `most` steps.
    fn findPath(w: *Worker, net: u16, pieces: []const Piece, source: u16, most: usize) !?Link {
        const n = &w.r.nets[net];
        // Elsewhere it matters which end is shut in.
        const hopeless = w.r.strict and n.pour == null and (w.r.hasty or w.r.quick or n.wires.len > 0) and try w.closedIn(net, pieces, source);
        if (hopeless) return null;
        const special = w.avoided.items.len > 0 or w.r.s.limits[net] != null or w.r.s.narrow_within[w.r.s.board.nets[net].class] < std.math.inf(f64);
        return if (special) w.searchPath(true, net, pieces, source, most) else w.searchPath(false, net, pieces, source, most);
    }
    /// `special` nets have a pair's other net to keep clear of, or may not be narrowed
    /// or have tracks everywhere. The rest go without those checks, which saves time.
    fn searchPath(w: *Worker, comptime special: bool, net: u16, pieces: []const Piece, source: u16, most: usize) !?Link {
        const r = w.r;
        const s = r.s;
        const class = s.board.nets[net].class;
        // The widths to choose from, without repeats.
        var widths: [3]Width = undefined;
        var count: usize = 0;
        for (std.enums.values(Size)) |size| {
            const k = s.trackKind(net, size);
            for (widths[0..count]) |o| {
                if (o.kind == k) break;
            } else {
                widths[count] = .{ .kind = k, .size = size, .own = s.own[k], .users = r.users[k], .history = r.history[k], .factor = r.factor(size) };
                count += 1;
            }
        }
        const vk = s.via_kind[class];
        const nk = s.trackKind(net, .narrow);
        const own_neck = s.own[nk];
        const sk = s.small_kind[class];
        const own_via = s.own[vk];
        const own_small = s.own[sk];
        const g: f32 = @floatCast(s.grid);
        const history_cost = s.config.history_cost;
        // Pours search without an estimate.
        const weight: f32 = if (r.nets[net].pour == null) r.pull() else 0;
        var least_factor = std.math.inf(f32);
        for (widths[0..count]) |x| least_factor = @min(least_factor, x.factor);
        const width: i64 = s.w;
        w.newSearch();
        w.queue.clearRetainingCapacity();
        w.targets.clearRetainingCapacity();
        for (pieces, 0..) |p, k| if (k != source and p.nodes.items.len > 0) try w.targets.append(r.gpa, p.box);
        for (pieces[source].nodes.items) |node| {
            if (!s.routable[node / s.area] and r.nets[net].pour == null) continue;
            if (own_neck[node] != 0 and own_neck[node] != net) continue;
            if (r.strict and r.users[nk][node] > 0) continue;
            if (special and w.avoid[nk][node]) continue;
            if (w.at[node].seen == w.search) continue;
            w.at[node] = .{ .cost = 0, .seen = w.search, .from = start };
            try w.queue.push(r.gpa, .init(if (weight > 0) weight * w.toGo(@intCast(node % s.area % s.w), @intCast(node % s.area / s.w), node / s.area) else 0, 0, node));
        }
        var steps: usize = 0;
        while (w.queue.pop()) |open| {
            steps += 1;
            if (steps > most) return error.LongSearch;
            const node = open.node;
            const base = w.at[node].cost;
            // A cheaper way here was found since, or it is done.
            if (open.cost() > base) continue;
            if (w.labelOf(node)) |l| if (l != source) return try w.trace(node);
            // The estimate is too high then, so cheaper ways to places that are done turn up all the
            // time. Going on from there again takes forever and gains little. A cost below 0 can't be
            // improved.
            if (r.quick) w.at[node].cost = -base;

            const layer = node / s.area;
            const xy: u32 = @intCast(node - layer * s.area);
            const row: i32 = @intCast(xy / s.w);
            const col: i32 = @intCast(xy % s.w);
            const from = w.at[node].from;
            // A step needs room for its width at both ends.
            var fits: [3]bool = undefined;
            for (widths[0..count], fits[0..count]) |x, *f| f.* = (x.own[node] == 0 or x.own[node] == net) and !(r.strict and x.users[node] > 0);
            if (special) {
                const narrow = count == 1 or s.mayNarrow(net, node);
                for (widths[0..count], fits[0..count]) |x, *f| f.* = f.* and !w.avoid[x.kind][node] and (narrow or x.size == .full);
            }
            if (s.routable[layer]) for (0..8) |d| {
                // The border is always blocked, so a step never leaves the grid.
                const next: u32 = @intCast(@as(i64, node) + dy[d] * width + dx[d]);
                const len: f32 = if (d % 2 == 0) g else g * std.math.sqrt2;
                // Most places around are done already. Seeing that first saves looking up the rest.
                if (w.known(next, base + len * (s.layer_cost[layer] * least_factor))) continue;
                const o = own_neck[next];
                if (o != 0 and o != net) continue; // not even a narrow track fits
                if (special and !s.mayRun(net, next)) continue;
                var step = std.math.inf(f32);
                var size: Size = .full;
                for (widths[0..count], fits[0..count]) |x, fit| {
                    if (!fit or (x.own[next] != 0 and x.own[next] != net)) continue;
                    if (special and w.avoid[x.kind][next]) continue;
                    const users = x.users[next];
                    if (r.strict and users > 0) continue;
                    const c = len * (s.layer_cost[layer] * x.factor + history_cost * @as(f32, @floatFromInt(x.history[next])) + r.clash_cost * @as(f32, @floatFromInt(users)));
                    if (c < step) {
                        step = c;
                        size = x.size;
                    }
                }
                if (step == std.math.inf(f32)) continue;
                var cost = base + step;
                if (from < 8) {
                    const turn = @abs(@as(i32, @intCast(d)) - from);
                    const eighths = @min(turn, 8 - turn);
                    if (eighths > 2) continue;
                    cost += s.config.bend_cost * @as(f32, if (eighths == 2) 4 else @floatFromInt(eighths));
                }
                try w.reach(next, col + dx[d], row + dy[d], layer, cost, @intCast(d), size, weight);
            };
            if (from >= via and from != start) continue;
            var hop = std.math.inf(f32);
            var via_size: Size = .full;
            for ([_]usize{ vk, sk }, [_][]const u16{ own_via, own_small }, [_]f32{ 1, s.config.neck_cost }) |k, o, price| {
                if (o[xy] != 0 and o[xy] != net) continue;
                if (special and w.avoid[k][xy]) continue;
                const users = r.users[k][xy];
                if (r.strict and users > 0) continue;
                const c = s.config.via_cost * price + history_cost * @as(f32, @floatFromInt(r.history[k][xy])) + 10 * r.clash_cost * @as(f32, @floatFromInt(users));
                if (c < hop) {
                    hop = c;
                    via_size = if (k == vk) .full else .narrow;
                }
                if (sk == vk) break;
            }
            if (hop == std.math.inf(f32)) continue;
            const cost = base + hop;
            for (0..s.board.layers.len) |l| {
                const next: u32 = @intCast(l * s.area + xy);
                if (l == layer or w.known(next, cost)) continue;
                if (w.nearOwnVia(net, xy)) break;
                if ((s.routable[l] and (!special or s.mayRun(net, next))) or w.labelOf(next) != null) try w.reach(next, col, row, l, cost, @intCast(via + layer), via_size, weight);
            }
        }
        return null;
    }

    /// Has the search already found a way to this node that is as cheap?
    fn known(w: *Worker, node: u32, cost: f32) bool {
        const a = w.at[node];
        return a.seen == w.search and cost >= a.cost - 1e-5;
    }

    /// `x` and `y` are those of `node`, on `layer`.
    fn reach(w: *Worker, node: u32, x: i32, y: i32, layer: usize, cost: f32, from: u8, size: Size, weight: f32) !void {
        if (w.known(node, cost)) return;
        w.at[node] = .{ .cost = cost, .seen = w.search, .from = from, .size = size };
        try w.queue.push(w.r.gpa, .init(cost + if (weight > 0) weight * w.toGo(x, y, layer) else 0, cost, node));
    }

    /// Lower bound on the cost from a place to the nearest of `targets`.
    fn toGo(w: *Worker, x: i32, y: i32, layer: usize) f32 {
        const s = w.r.s;
        const here = layerBit(@intCast(layer));
        const g: f32 = @floatCast(s.grid);
        var best: f32 = std.math.inf(f32);
        for (w.targets.items) |box| {
            const a: f32 = @floatFromInt(@max(box.x0 - x, x - box.x1, 0));
            const b: f32 = @floatFromInt(@max(box.y0 - y, y - box.y1, 0));
            // A piece that has nothing on this layer costs at least one via.
            const vias: f32 = if (box.layers & here == 0) s.config.via_cost else 0;
            best = @min(best, (@max(a, b) + (std.math.sqrt2 - 1) * @min(a, b)) * g + vias);
        }
        return best;
    }

    /// Two drill holes of one net still need a gap between them.
    fn nearOwnVia(w: *Worker, net: u16, xy: u32) bool {
        const r = w.r;
        const gap = r.s.board.classOf(net).drill + r.s.board.rules.hole_to_hole;
        const p = r.s.point(xy);
        for (r.nets[net].vias.items) |v| if (r.s.point(v).sub(p).len() < gap) return true;
        return false;
    }

    fn trace(w: *Worker, end: u32) !Link {
        const r = w.r;
        var nodes: std.ArrayList(u32) = .empty;
        var sizes: std.ArrayList(Size) = .empty;
        var node = end;
        while (true) {
            try nodes.append(w.arena.allocator(), node);
            try sizes.append(w.arena.allocator(), w.at[node].size);
            const from = w.at[node].from;
            if (from == start) break;
            node = if (from >= via)
                (from - via) * r.s.area + node % r.s.area
            else
                @intCast(@as(i64, node) - dy[from] * @as(i64, r.s.w) - dx[from]);
        }
        std.mem.reverse(u32, nodes.items);
        std.mem.reverse(Size, sizes.items);
        return .{ .nodes = nodes.items, .size = sizes.items };
    }
};

/// `threads` only changes the speed, never the result.
pub fn init(gpa: std.mem.Allocator, arena: std.mem.Allocator, s: *const Space, seed: u64, threads: usize) !*Router {
    const nodes = s.area * s.board.layers.len;
    const r = try arena.create(Router);
    r.* = .{
        .gpa = gpa,
        .arena = arena,
        .s = s,
        .rng = .init(seed),
        .nets = try arena.alloc(Net, s.board.nets.len),
        .users = try arena.alloc([]u8, s.kinds.len),
        .history = try arena.alloc([]u16, s.kinds.len),
        .clash_cost = s.config.clash_cost,
        .workers = try arena.alloc(Worker, @max(1, threads)),
        .kept = .init(gpa),
        .marks = try pages.zeroed(bool, nodes),
    };
    for (r.users, r.history, s.own) |*u, *h, o| {
        u.* = try pages.zeroed(u8, o.len);
        h.* = try pages.zeroed(u16, o.len);
    }
    for (r.workers) |*w| w.* = .{
        .r = r,
        .arena = .init(gpa),
        .at = try pages.zeroed(State, nodes),
        .label = try pages.zeroed(Label, nodes),
        .avoid = try arena.alloc([]bool, s.kinds.len),
    };
    for (r.workers) |*w| for (w.avoid, s.own) |*x, o| {
        x.* = try pages.zeroed(bool, o.len);
    };
    for (r.nets, s.skip, s.terminals) |*n, skip, terms| {
        n.* = .{ .active = terms.len > 1 and !skip };
        for (terms, 0..) |t, i| {
            const b = r.bounds(t.nodes);
            n.box = if (i == 0) b else n.box.with(b);
        }
    }
    for (s.pours, 0..) |p, i| r.nets[p.net].pour = i;
    for (r.nets, s.mate, 0..) |*n, mate, i| {
        const both = n.active and mate != 0 and r.nets[mate].active;
        if (both and mate < i) continue;
        n.unit = try arena.dupe(u16, if (both) &.{ @intCast(i), mate } else &.{@intCast(i)});
        if (both) n.box = n.box.with(r.nets[mate].box);
    }
    return r;
}

pub fn deinit(r: *Router) void {
    for (r.workers) |*w| {
        w.queue.deinit(r.gpa);
        w.targets.deinit(r.gpa);
        w.arena.deinit();
        pages.free(State, w.at);
        pages.free(Label, w.label);
        for (w.avoid) |x| pages.free(bool, x);
        w.avoided.deinit(r.gpa);
        w.strokes.deinit(r.gpa);
        w.todo.deinit(r.gpa);
    }
    for (r.users, r.history) |u, h| {
        pages.free(u8, u);
        pages.free(u16, h);
    }
    pages.free(bool, r.marks);
    if (r.nearby) |*n| n.deinit();
    for (r.nets) |*n| n.spots.deinit(r.gpa);
    r.strokes.deinit(r.gpa);
    r.points.deinit(r.gpa);
    r.kept.deinit();
}

/// Routes ripped-up nets on all threads. None of them sees the others' new paths.
fn routeAll(r: *Router, nets: []const u16, alone: bool) !void {
    var job: Job = .{ .r = r, .nets = nets, .alone = alone };
    var threads: [64]std.Thread = undefined;
    var n: usize = 0;
    while (n + 1 < @min(r.workers.len, nets.len, threads.len + 1)) : (n += 1)
        threads[n] = std.Thread.spawn(.{}, Job.work, .{ &job, &r.workers[n + 1] }) catch break;
    job.work(&r.workers[0]);
    for (threads[0..n]) |t| t.join();
    if (job.failed.load(.monotonic)) return error.OutOfMemory;
}
const Job = struct {
    r: *Router,
    nets: []const u16,
    /// Route the nets of a pair one by one.
    alone: bool,
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn work(j: *Job, w: *Worker) void {
        while (true) {
            const i = j.next.fetchAdd(1, .monotonic);
            if (i >= j.nets.len) return;
            // Running out of memory is all that can go wrong.
            (if (j.alone) w.route(j.nets[i]) else w.routeUnit(j.nets[i])) catch j.failed.store(true, .monotonic);
        }
    }
};

/// Takes the next nets to route side by side from the front of `todo`, preferably some
/// that are far apart, as they can't see each other's new paths.
fn takeBatch(r: *Router, todo: *std.ArrayList(u16), size: usize, only_clashing: bool, out: *std.ArrayList(u16)) !void {
    out.clearRetainingCapacity();
    for ([_]bool{ true, false }) |apart| {
        var i: usize = 0;
        while (i < @min(todo.items.len, 8 * size) and out.items.len < size) {
            const net = todo.items[i];
            const n = &r.nets[net];
            if (only_clashing and n.routed and (n.pour == null or r.strict) and !r.clashes(net, false)) {
                _ = todo.orderedRemove(i);
                continue;
            }
            for (out.items) |o| {
                if (apart and r.nets[o].box.overlaps(n.box)) break;
            } else {
                try out.append(r.gpa, todo.orderedRemove(i));
                continue;
            }
            i += 1;
        }
    }
}

/// Reroutes nets a batch at a time. Stops early when `stop` says so.
fn reroute(r: *Router, nets: []const u16, only_clashing: bool, size: usize, stop: ?*const fn (Stop) bool) !void {
    var todo: std.ArrayList(u16) = .empty;
    defer todo.deinit(r.gpa);
    try todo.appendSlice(r.gpa, nets);
    var batch: std.ArrayList(u16) = .empty;
    defer batch.deinit(r.gpa);
    while (true) {
        if (stop) |f| if (r.stop) |s| if (f(s)) return;
        try r.takeBatch(&todo, size, only_clashing, &batch);
        if (batch.items.len == 0) return;
        for (batch.items) |net| r.ripUp(net);
        try r.routeAll(batch.items, false);
        for (batch.items) |net| {
            try r.occupy(net);
            // Two nets of the batch may have taken the same place.
            if (!r.strict or !r.clashes(net, false)) continue;
            r.ripUp(net);
            try todo.insert(r.gpa, 0, net);
        }
    }
}

/// How many nets to route side by side out of `count`. When few are left they are mostly
/// in each other's way, so they need to see where the others went.
fn batchSize(r: *Router, count: usize) usize {
    return std.math.clamp(count / 8, 1, r.s.config.batch);
}

/// Copies the links in use to one place and frees all others.
pub fn tidy(r: *Router) !void {
    var arena: std.heap.ArenaAllocator = .init(r.gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    for (r.nets) |*n| {
        n.links = .fromOwnedSlice(try copyLinks(a, n.links.items));
        n.gaps = .fromOwnedSlice(try a.dupe(u32, n.gaps.items));
        n.vias = .empty;
        n.wires = try copyWires(a, n.wires);
    }
    r.kept.deinit();
    r.kept = arena;
    for (r.workers) |*w| _ = w.arena.reset(.free_all);
}
pub fn copyLinks(a: std.mem.Allocator, links: []const Link) ![]Link {
    const out = try a.dupe(Link, links);
    for (out) |*l| l.* = .{ .nodes = try a.dupe(u32, l.nodes), .size = try a.dupe(Size, l.size) };
    return out;
}

pub fn copyWires(a: std.mem.Allocator, wires: []const Wire) ![]const Wire {
    const out = try a.dupe(Wire, wires);
    for (out) |*x| {
        x.pts = try a.dupe(Point, x.pts);
        x.centre = try a.dupe(u32, x.centre);
    }
    return out;
}

/// Makes the places round a piece of copper dearer, as if other nets were there.
pub fn crowd(r: *Router, x: Board.Item, times: u8) void {
    const s = r.s;
    const clearance = s.board.classOf(x.net).clearance;
    for (s.kinds, r.users) |kind, users| for (x.shapes) |shape| {
        var it = s.near(.{ .pts = shape.pts }, s.reachFrom(kind, shape.r, clearance, if (x.hole) |h| h.shape.r else 0));
        while (it.next()) |xy| {
            if (kind.what == .via) {
                users[xy] +|= times;
                continue;
            }
            var l = x.layers.intersectWith(kind.layers).iterator(.{});
            while (l.next()) |layer| users[layer * s.area + xy] +|= times;
        }
    };
}
/// Routes one net and keeps its tracks.
pub fn routeOne(r: *Router, net: u16) !void {
    try r.workers[0].route(net);
}
/// Goes back to the tracks a net has in a result.
pub fn show(r: *Router, from: Result, net: u16) !void {
    const n = &r.nets[net];
    n.links = .fromOwnedSlice(try copyLinks(r.arena, from.links[net]));
    n.wires = from.wires[net];
    n.tuned = from.tuned[net];
}
/// The grid points where the net's paths start and end.
pub fn endsOf(r: *Router, net: u16) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (r.nets[net].links.items) |link| try out.appendSlice(r.arena, &.{ link.nodes[0], link.nodes[link.nodes.len - 1] });
    return out.items;
}

/// The tracks that a net would get with no other net's new tracks around.
pub fn wayOf(r: *Router, a: std.mem.Allocator, net: u16) ![]const Stroke {
    try r.workers[0].route(net);
    try r.strokesOf(net, &r.strokes);
    r.ripUpOne(net);
    return a.dupe(Stroke, r.strokes.items);
}

/// Is no other net's track in the way of a spoke, or where it ends?
fn spokeHolds(r: *const Router, pour: Space.Pour, spoke: Space.Spoke) bool {
    const users = r.users[pour.kind];
    if (users[spoke.tip] > 0) return false;
    return for (spoke.way) |node| {
        if (users[node] > 0) break false;
    } else true;
}

/// Nets that can't be connected even while no other net is in the way.
pub fn unroutable(r: *Router) ![]const u16 {
    var nets: std.ArrayList(u16) = .empty;
    for (r.nets, 0..) |n, i| if (n.active and n.pour == null) try nets.append(r.arena, @intCast(i));
    try r.routeAll(nets.items, true);
    var count: usize = 0;
    for (nets.items) |net| {
        if (r.nets[net].gaps.items.len > 0) {
            nets.items[count] = net;
            count += 1;
        }
        r.ripUpOne(net);
    }
    return nets.items[0..count];
}

pub fn run(r: *Router) !Result {
    var order: std.ArrayList(u16) = .empty;
    var pours: std.ArrayList(u16) = .empty;
    for (r.nets, 0..) |n, i| if (n.active and n.unit.len > 0) {
        try order.append(r.arena, @intCast(i));
        if (n.pour != null) try pours.append(r.arena, @intCast(i));
    };
    const random = r.rng.random();

    var round: u32 = 0;
    var left = order.items.len;
    const before: ?Result = if (r.resumed) |x| try r.takeOver(x, pours.items) else null;
    if (before) |b| {
        // Everything that is finished stays unless it is in the way.
        r.strict = true;
        if (b.missing > 0) {
            var open: std.ArrayList(u16) = .empty;
            for (order.items) |net| if (!r.nets[net].routed and !r.gaveUp(net)) try open.append(r.arena, net);
            random.shuffle(u16, open.items);
            for (open.items) |net| {
                const was = r.old(net);
                r.ripUp(net);
                try r.workers[0].routeUnit(net);
                if (r.missingIn(net) > was.missing or r.tooFarApart(net, was.apart)) try r.restore(net, was) else try r.occupy(net);
            }
            try r.reroute(pours.items, false, 1, null);
            try r.tidy();
            if (r.show_progress) std.debug.print("  room left for some: {d} connections missing\n", .{(try r.result(0)).missing});
            try r.repair(order.items, pours.items);
        }
        const now = try r.result(0);
        return r.finish(if (b.missing <= now.missing) b else now, pours.items);
    }
    while (round < r.s.config.max_rounds) {
        random.shuffle(u16, order.items);
        try r.reroute(order.items, round > 0, r.batchSize(left), Stop.negotiation);
        try r.tidy();
        round += 1;
        var clashing: u32 = 0;
        for (order.items) |net| if (r.clashes(net, true)) {
            clashing += 1;
            if (r.show_progress and round % 10 == 0) std.debug.print("  {s}", .{r.s.board.nets[net].name});
        };
        if (r.show_progress) {
            var missing: usize = 0;
            for (r.nets) |n| missing += n.gaps.items.len;
            std.debug.print("  round {d}: {d} nets clash, {d} connections missing\n", .{ round, clashing, missing });
            if (round % 10 == 0) for (r.nets, r.s.board.nets) |n, info| for (n.gaps.items) |node| {
                const p = r.s.point(node);
                std.debug.print("    no way to {s} at {d:.2}, {d:.2}\n", .{ info.name, p.x, p.y });
            };
        }
        if (r.stop) |s| if (s.negotiation()) break;
        if (clashing == 0) break;
        left = clashing;
        r.clash_cost = @min(1000, r.clash_cost * r.s.config.clash_growth);
    }

    // From here on nothing may clash. Nets that still do get one last try.
    r.strict = true;
    try r.reroute(order.items, true, r.batchSize(left), null);
    // The other nets' tracks cut the pours up, and one pour's links may cut another.
    try r.reroute(pours.items, false, 1, null);

    // Reroute each net with the others in place, as long as that helps.
    var best = try r.result(round);
    if (r.show_progress) std.debug.print("  no clashes left: {d} connections missing\n", .{best.missing});
    var last = best;
    for (0..r.s.config.cleanup_passes) |_| {
        if (r.stop) |s| if (s.cleanup()) break;
        random.shuffle(u16, order.items);
        try r.cleanUp(order.items);
        try r.reroute(pours.items, false, 1, null);
        try r.tidy();
        const now = try r.result(round);
        if (r.show_progress) std.debug.print("  clean-up: {d} connections missing, cost {d:.1}\n", .{ now.missing, now.cost });
        if (now.betterThan(best)) best = now;
        if (!now.betterThan(last)) break;
        last = now;
    }
    if (best.missing > 0 and r.repair_after) {
        const was_quick = r.quick;
        try r.repair(order.items, pours.items);
        r.quick = was_quick;
        const now = try r.result(round);
        if (now.missing < best.missing) best = now;
    }
    return r.finish(best, pours.items);
}
fn finish(r: *Router, found: Result, pours: []const u16) !Result {
    r.strict = true;
    var best = found;
    if (r.resumed) |x| for (x.routes, best.tuned) |route, now| {
        best.moved += @intFromBool(route.state == .kept and now == null);
    };
    const moved = best.moved;
    if (r.s.config.match.len > 0 or ((r.s.config.pair_skew_ps orelse r.s.config.pair_skew_mm) > 0 and best.pairs > 0)) try r.tune(&best, pours);
    best.moved = moved;
    return best;
}

/// Puts the tracks of an earlier result in place. Returns what that makes, with only the
/// pours linked up.
fn takeOver(r: *Router, from: *const Resume, pours: []const u16) !Result {
    r.nearby = try .init(r.gpa, r.s);
    for (r.nets, from.routes, 0..) |*n, route, i| {
        if (!n.active or n.pour != null) continue;
        if (route.strokes.len > 0) n.tuned = route.strokes;
        n.gaps = .fromOwnedSlice(try r.arena.dupe(u32, route.gaps));
        try r.occupyOne(@intCast(i));
    }
    for (r.nets) |n| if (n.unit.len > 0 and n.pour == null) {
        var whole = true;
        for (n.unit) |m| whole = whole and from.routes[m].state == .kept;
        for (n.unit) |m| r.nets[m].routed = whole;
    };
    r.strict = true;
    try r.reroute(pours, false, 1, null);
    r.strict = false;
    return r.result(0);
}

/// Evens out the lengths of nets that belong together, starting from the best result.
fn tune(r: *Router, best: *Result, pours: []const u16) !void {
    for (r.nets, 0..) |_, i| r.ripUpOne(@intCast(i));
    for (r.nets, best.links, best.gaps, best.wires, best.tuned, 0..) |*n, links, gaps, wires, tuned, i| {
        if (!n.active) continue;
        n.tuned = tuned;
        n.links = .fromOwnedSlice(try r.arena.dupe(Link, links));
        n.gaps = .fromOwnedSlice(try r.arena.dupe(u32, gaps));
        n.wires = wires;
        n.routed = true;
        try r.occupyOne(@intCast(i));
    }
    const quick = r.quick;
    const report = try Tuner.run(r, r.arena);
    r.quick = quick;
    r.hasty = false;
    // The bumps may have cut the pours up in new places.
    try r.reroute(pours, false, 1, null);
    const rounds = best.rounds;
    const missing = best.missing;
    const now = try r.result(rounds);
    if (now.missing > missing) return;
    best.* = now;
    best.lengths = report;
}

/// Can the net have copper there at all, and now if clashes are forbidden?
pub fn isOpen(r: *Router, kind: usize, net: u16, i: u32) bool {
    const o = r.s.own[kind][i];
    return (o == 0 or o == net) and !(r.strict and r.users[kind][i] > 0);
}

/// The paths of a net or pair from before it was rerouted.
const Old = struct {
    links: [2][]const Link = @splat(&.{}),
    gaps: [2][]const u32 = @splat(&.{}),
    wires: [2][]const Wire = @splat(&.{}),
    tuned: [2]?[]const Stroke = @splat(null),
    missing: usize = 0,
    cost: f64 = 0,
    /// See `apartOf`.
    apart: f64 = 0,
};
/// By how much the track lengths of a finished pair differ. 0 for anything else.
pub fn apartOf(r: *Router, net: u16) f64 {
    const unit = r.nets[net].unit;
    if (unit.len != 2 or r.missingIn(net) > 0) return 0;
    var length: [2]f64 = undefined;
    for (unit, &length) |m, *l| {
        const n = r.nets[m];
        l.* = r.netCost(m, n.links.items, n.wires, n.tuned).length;
    }
    return @abs(length[0] - length[1]);
}
/// A pair that isn't usable like this, and wasn't as bad before.
fn tooFarApart(r: *Router, net: u16, before: f64) bool {
    const limit = r.s.config.pair_apart_mm;
    const now = r.apartOf(net);
    return limit > 0 and now > limit and now > before + 0.1;
}
fn old(r: *Router, net: u16) Old {
    var out: Old = .{ .apart = r.apartOf(net) };
    for (r.nets[net].unit, 0..) |m, i| {
        const n = r.nets[m];
        out.links[i] = n.links.items;
        out.gaps[i] = n.gaps.items;
        out.wires[i] = n.wires;
        out.tuned[i] = n.tuned;
        out.missing += n.gaps.items.len;
        out.cost += r.netCost(m, n.links.items, n.wires, n.tuned).cost;
    }
    return out;
}

/// Goes on from a result with gaps: takes the missing connections one at a time and makes
/// room for each by rerouting just the nets in its way, and those in the way of these. Only
/// keeps changes that leave fewer gaps, so that things never get worse.
fn repair(r: *Router, nets: []const u16, pours: []const u16) !void {
    const random = r.rng.random();
    if (r.nearby == null) {
        r.nearby = try .init(r.gpa, r.s);
        for (r.nets, 0..) |n, i| if (n.active) {
            try r.strokesOf(@intCast(i), &r.strokes);
            try r.nearby.?.add(@intCast(i), r.strokes.items);
        };
    }
    var todo: std.ArrayList(u16) = .empty;
    defer todo.deinit(r.gpa);
    var idle: u32 = 0;
    // Long chains of nets pushing each other take time and seldom end well. Leave them for later.
    var effort: Effort = .{ .steps = 10, .price = 40 };
    while (idle < r.s.config.repair_passes) {
        todo.clearRetainingCapacity();
        for (nets) |net| if (r.nets[net].pour == null and r.missingIn(net) > 0 and !r.gaveUp(net)) try todo.append(r.gpa, net);
        if (todo.items.len == 0) return;
        random.shuffle(u16, todo.items);
        idle += 1;
        defer if (idle > 0) {
            effort.steps = @min(80, 2 * effort.steps);
            effort.price = if (effort.price == 40) 15 else 40;
        };
        for (todo.items) |net| {
            if (r.stop) |s| if (s.cleanup()) return;
            if (r.missingIn(net) > 0 and try r.makeRoom(net, pours, effort)) {
                idle = 0;
                if (r.show_progress) std.debug.print("  closed {s}: {d} connections missing\n", .{ r.s.board.nets[net].name, r.missingAll() });
            }
            try r.tidy();
        }
        if (r.show_progress) {
            std.debug.print("  repair: {d} connections missing\n", .{r.missingAll()});
        }
    }
}
fn gaveUp(r: *Router, net: u16) bool {
    for (r.nets[net].unit) |m| if (std.mem.indexOfScalar(u16, r.given_up, m) != null) return true;
    return false;
}
fn missingAll(r: *Router) usize {
    var n: usize = 0;
    for (r.nets) |x| n += x.gaps.items.len;
    return n;
}
pub fn missingIn(r: *Router, net: u16) usize {
    var n: usize = 0;
    for (r.nets[net].unit) |m| n += r.nets[m].gaps.items.len;
    return n;
}

/// How long a chain of nets may get, and the price of going through one. A high price moves few
/// nets, a low one finds more ways.
const Effort = struct { steps: u32, price: f32 };

/// One step of `repair`. Returns false, with everything as it was, if it didn't help.
fn makeRoom(r: *Router, first: u16, pours: []const u16, effort: Effort) !bool {
    var olds: std.AutoArrayHashMapUnmanaged(u16, Old) = .empty;
    defer olds.deinit(r.gpa);
    var queue: std.ArrayList(u16) = .empty;
    defer queue.deinit(r.gpa);
    var hit: std.AutoArrayHashMapUnmanaged(u16, void) = .empty;
    defer hit.deinit(r.gpa);
    r.quick = true;
    defer {
        r.quick = false;
        r.strict = true;
    }

    try queue.append(r.gpa, first);
    r.clash_cost = effort.price;
    var steps: u32 = 0;
    var next: usize = 0;
    try olds.put(r.gpa, first, r.old(first));
    r.ripUp(first);
    var batch: std.ArrayList(u16) = .empty;
    defer batch.deinit(r.gpa);
    const done = while (next < queue.items.len) {
        // Those that still find a free path. Side by side, so two may want the same place.
        r.strict = true;
        batch.clearRetainingCapacity();
        try batch.appendSlice(r.gpa, queue.items[next..]);
        queue.shrinkRetainingCapacity(next);
        try r.routeAll(batch.items, false);
        for (batch.items) |net| {
            if (r.missingIn(net) == 0) {
                try r.occupy(net);
                if (!r.clashes(net, false)) continue;
            }
            r.ripUp(net);
            try queue.append(r.gpa, net);
        }
        if (next == queue.items.len) break true;
        steps += 1;
        if (steps > effort.steps or olds.count() > 2 * effort.steps) break false;
        if (r.stop) |s| if (s.cleanup()) break false;
        // No room for the next, so go through others, and reroute those.
        const net = queue.items[next];
        next += 1;
        r.strict = false;
        try r.workers[0].routeUnit(net);
        r.strict = true;
        try r.occupy(net);
        // Make these places a lot dearer, or two nets push each other to and fro.
        for (0..5) |_| _ = r.clashes(net, true);
        r.clash_cost = @min(1000, r.clash_cost * 1.2);
        hit.clearRetainingCapacity();
        for (r.nets[net].unit) |m| {
            try r.strokesOf(m, &r.strokes);
            try r.nearby.?.clashing(r.gpa, m, r.s.mate[m], r.strokes.items, &hit);
        }
        for (hit.keys()) |x| {
            const other = if (r.nets[x].unit.len > 0) x else r.s.mate[x];
            const old_one = try olds.getOrPut(r.gpa, other);
            if (!old_one.found_existing) old_one.value_ptr.* = r.old(other);
            if (std.mem.indexOfScalar(u16, queue.items[next..], other) == null) try queue.append(r.gpa, other);
            r.ripUp(other);
        }
    } else true;
    // The pours have to get by with what is left.
    if (done) for (pours) |net| {
        const seen = try olds.getOrPut(r.gpa, net);
        if (!seen.found_existing) seen.value_ptr.* = r.old(net);
        r.ripUp(net);
        try r.workers[0].routeUnit(net);
        try r.occupy(net);
    };
    var before: usize = 0;
    var now: usize = 0;
    for (olds.keys(), olds.values()) |net, x| {
        before += x.missing;
        now += r.missingIn(net);
    }
    const apart = for (olds.keys(), olds.values()) |net, x| {
        if (r.tooFarApart(net, x.apart)) break true;
    } else false;
    if (done and now < before and !apart) return true;
    for (olds.keys()) |net| r.ripUp(net);
    for (olds.keys(), olds.values()) |net, x| try r.restore(net, x);
    return false;
}

/// Reroutes every net without a pour and keeps the new path if it is no worse.
fn cleanUp(r: *Router, nets: []const u16) !void {
    var todo: std.ArrayList(u16) = .empty;
    defer todo.deinit(r.gpa);
    for (nets) |net| if (r.nets[net].pour == null) try todo.append(r.gpa, net);
    var batch: std.ArrayList(u16) = .empty;
    defer batch.deinit(r.gpa);
    var olds: std.ArrayList(Old) = .empty;
    defer olds.deinit(r.gpa);
    const size = r.batchSize(todo.items.len);
    while (true) {
        if (r.stop) |s| if (s.cleanup()) return;
        try r.takeBatch(&todo, size, false, &batch);
        if (batch.items.len == 0) return;
        olds.clearRetainingCapacity();
        for (batch.items) |net| {
            try olds.append(r.gpa, r.old(net));
            r.ripUp(net);
        }
        try r.routeAll(batch.items, false);
        for (batch.items, olds.items) |net, before| {
            if (r.worse(net, before)) try r.restore(net, before) else try r.occupy(net);
        }
        for (batch.items) |net| {
            if (batch.items.len == 1 or !r.clashes(net, false)) continue;
            // Nets of the batch got in each other's way: go back and do them in turn.
            for (batch.items) |b| r.ripUp(b);
            for (batch.items, olds.items) |b, before| try r.restore(b, before);
            for (batch.items, olds.items) |b, before| {
                r.ripUp(b);
                try r.workers[0].routeUnit(b);
                if (r.worse(b, before)) try r.restore(b, before) else try r.occupy(b);
            }
            break;
        }
    }
}
fn worse(r: *Router, net: u16, before: Old) bool {
    const now = r.old(net);
    return if (now.missing != before.missing) now.missing > before.missing else now.cost > before.cost;
}

fn result(r: *Router, rounds: u32) !Result {
    const links = try r.arena.alloc([]const Link, r.nets.len);
    const gaps = try r.arena.alloc([]const u32, r.nets.len);
    const wires = try r.arena.alloc([]const Wire, r.nets.len);
    const tuned = try r.arena.alloc(?[]const Stroke, r.nets.len);
    for (r.nets, tuned) |n, *x| x.* = if (n.tuned) |y| try r.arena.dupe(Stroke, y) else null;
    var out: Result = .{ .links = links, .wires = wires, .tuned = tuned, .gaps = gaps, .missing = 0, .cost = 0, .vias = 0, .length_mm = 0, .rounds = rounds };
    var in_pairs: f64 = 0;
    var side_by_side: f64 = 0;
    for (r.nets, links, gaps, wires, 0..) |n, *l, *gap, *x, i| {
        gap.* = try r.arena.dupe(u32, n.gaps.items);
        l.* = try copyLinks(r.arena, n.links.items);
        x.* = try copyWires(r.arena, n.wires);
        const c = r.netCost(@intCast(i), l.*, n.wires, n.tuned);
        if (r.isPaired(@intCast(i))) {
            in_pairs += c.length;
            side_by_side += c.wire;
            if (n.unit.len > 0) {
                out.pairs += 1;
                out.coupled += @intFromBool(c.wire > 0);
            }
        }
        out.missing += gap.len;
        out.cost += c.cost;
        out.vias += c.vias;
        out.length_mm += c.length;
    }
    var far: std.ArrayList(Apart) = .empty;
    for (r.nets, 0..) |n, i| if (n.active and r.tooFarApart(@intCast(i), 0))
        try far.append(r.arena, .{ .net = n.unit[0], .mate = n.unit[1], .by = r.apartOf(@intCast(i)) });
    out.apart = far.items;
    if (in_pairs > 0) out.coupled_share = side_by_side / in_pairs;
    return out;
}

/// Nets with new tracks over `times` as long as straight lines between their pads would be, the
/// longest way round first.
pub fn longWays(a: std.mem.Allocator, s: *const Space, done: Result, times: f64) ![]const LongWay {
    const min_mm = 30;
    var out: std.ArrayList(LongWay) = .empty;
    for (s.terminals, done.links, done.wires, done.tuned, 0..) |terms, links, wires, tuned, net| {
        var length: f64 = 0;
        if (tuned) |strokes| {
            for (strokes) |x| length += x.pts[0].sub(x.pts[1]).len();
        } else {
            for (wires) |x| for (x.pts[0 .. x.pts.len - 1], x.pts[1..]) |p, q| {
                length += p.sub(q).len();
            };
            for (links) |l| for (l.nodes[0 .. l.nodes.len - 1], l.nodes[1..]) |p, q| {
                length += s.point(p).sub(s.point(q)).len();
            };
        }
        if (length < min_mm or terms.len < 2) continue;
        // Join the closest terminal until all are joined.
        const left = try a.alloc(f64, terms.len);
        @memset(left, std.math.inf(f64));
        var at: usize = 0;
        var straight: f64 = 0;
        for (1..terms.len) |_| {
            left[at] = -1;
            var next: usize = 0;
            var best = std.math.inf(f64);
            for (terms, left, 0..) |t, *d, k| {
                if (d.* < 0 or t.nodes.len == 0 or terms[at].nodes.len == 0) continue;
                d.* = @min(d.*, s.point(t.nodes[t.nodes.len / 2]).sub(s.point(terms[at].nodes[terms[at].nodes.len / 2])).len());
                if (d.* < best) {
                    best = d.*;
                    next = k;
                }
            }
            if (best == std.math.inf(f64)) break;
            straight += best;
            at = next;
        }
        if (length > times * straight) try out.append(a, .{ .net = @intCast(net), .length = length, .straight = straight });
    }
    std.mem.sort(LongWay, out.items, {}, struct {
        fn before(_: void, x: LongWay, y: LongWay) bool {
            return x.length * y.straight > y.length * x.straight;
        }
    }.before);
    return out.items;
}

fn isPaired(r: *Router, net: u16) bool {
    return r.nets[net].unit.len != 1 and r.nets[net].active;
}

/// `length` includes that of the `wires`.
pub fn netCost(r: *Router, net: u16, links: []const Link, wires: []const Wire, tuned: ?[]const Stroke) struct { cost: f64, vias: u32, length: f64, wire: f64 } {
    if (tuned) |x| return r.strokesCost(net, wires, x);
    const apart: f64 = if (r.isPaired(net)) r.s.config.pair_split_cost else 1;
    var cost: f64 = 0;
    var vias: u32 = 0;
    var length: f64 = 0;
    for (links) |link| for (link.nodes[0 .. link.nodes.len - 1], link.nodes[1..], link.size[1..]) |a, b, size| {
        if (a % r.s.area == b % r.s.area) {
            vias += 1;
            cost += r.s.config.via_cost * r.factor(size);
        } else {
            const d = r.s.point(a).sub(r.s.point(b)).len();
            length += d;
            cost += d * r.s.layer_cost[a / r.s.area] * r.factor(size) * apart;
        }
    };
    var beside: f64 = 0;
    for (wires) |x| {
        const len = lengthOf(x);
        beside += len;
        cost += len * r.s.layer_cost[x.layer];
    }
    return .{ .cost = cost, .vias = vias, .length = length + beside, .wire = beside };
}

fn lengthOf(x: Wire) f64 {
    var sum: f64 = 0;
    for (x.pts[0 .. x.pts.len - 1], x.pts[1..]) |a, b| sum += a.sub(b).len();
    return sum;
}

fn strokesCost(r: *Router, net: u16, wires: []const Wire, strokes: []const Stroke) @TypeOf(r.netCost(net, &.{}, &.{}, null)) {
    const s = r.s;
    const paired = r.isPaired(net);
    const class = s.board.classOf(net);
    var out: @TypeOf(r.netCost(net, &.{}, &.{}, null)) = .{ .cost = 0, .vias = 0, .length = 0, .wire = 0 };
    for (strokes) |x| if (x.layer) |layer| {
        const len = x.pts[1].sub(x.pts[0]).len();
        var beside: f64 = 0;
        if (paired and wires.len == 0) if (r.nets[s.mate[net]].tuned) |others| for (others) |y|
            if (y.layer != null and y.layer.? == layer) {
                beside += besideFor(x.pts, y.pts, class.pair_width + class.pair_gap);
            };
        beside = @min(beside, len);
        out.length += len;
        out.wire += beside;
        const size: Size = if (x.half < s.width(net, .mid) / 2 - 1e-6) .narrow else if (x.half < s.width(net, .full) / 2 - 1e-6) .mid else .full;
        const apart: f64 = if (paired) s.config.pair_split_cost else 1;
        out.cost += (beside + (len - beside) * r.factor(size) * apart) * s.layer_cost[layer];
    } else {
        out.vias += 1;
        out.cost += s.config.via_cost * r.factor(if (x.half < s.viaKind(net, .full).r - 1e-6) .narrow else .full);
    };
    for (wires) |x| out.wire += lengthOf(x);
    return out;
}
/// For what length does `b` run along `a` at this distance?
fn besideFor(a: [2]Point, b: [2]Point, distance: f64) f64 {
    const u = a[1].sub(a[0]);
    const v = b[1].sub(b[0]);
    const len = u.len();
    if (len < 1e-6 or v.len() < 1e-6) return 0;
    if (@abs(u.x * v.y - u.y * v.x) > 1e-4 * len) return 0;
    var at: [2]f64 = undefined;
    for (b, &at) |p, *f| {
        const d = p.sub(a[0]);
        f.* = (d.x * u.x + d.y * u.y) / len;
        if (@abs(@abs(d.x * u.y - d.y * u.x) / len - distance) > 1e-4) return 0;
    }
    return @max(0, @min(len, @max(at[0], at[1])) - @max(0, @min(at[0], at[1])));
}

/// More than 1 makes searches head straight for the target, which looks at far fewer places
/// but may miss the cheapest path.
fn pull(r: *Router) f32 {
    return if (r.quick) 3 else 1;
}
/// Price of copper of this size, relative to full size.
fn factor(r: *Router, size: Size) f32 {
    return switch (size) {
        .full => 1,
        .mid => r.s.config.mid_cost,
        .narrow => r.s.config.neck_cost,
    };
}

/// These work on both nets of a pair, given its first.
fn ripUp(r: *Router, net: u16) void {
    for (r.nets[net].unit) |m| r.ripUpOne(m);
}
fn occupy(r: *Router, net: u16) !void {
    for (r.nets[net].unit) |m| try r.occupyOne(m);
}
fn clashes(r: *Router, net: u16, raise: bool) bool {
    var found = false;
    for (r.nets[net].unit) |m| {
        if (r.clashesOne(m, raise)) found = true;
        if (found and !raise) return true;
    }
    return found;
}

/// Keeps this kind of copper out of a circle, on all layers, or lets it back in.
pub fn block(r: *Router, kind: usize, at: Point, radius: f64, on: bool) !void {
    const s = r.s;
    var it = s.near(.{ .pts = &.{at}, .r = 0 }, radius);
    while (it.next()) |xy| for (0..s.board.layers.len) |l| {
        const u = &r.users[kind][l * s.area + xy];
        if (on) u.* += 1 else u.* -= 1;
    };
}
/// Stops keeping other nets away.
pub fn freeOne(r: *Router, net: u16) void {
    const n = &r.nets[net];
    for (n.spots.items) |p| for (r.users[p.kind][p.index..][0..p.len]) |*u| {
        u.* -= 1;
    };
    n.spots.clearRetainingCapacity();
    if (r.nearby) |*x| x.remove(net);
}
pub fn ripUpOne(r: *Router, net: u16) void {
    r.freeOne(net);
    const n = &r.nets[net];
    n.tuned = null;
    n.links = .empty;
    n.vias = .empty;
    n.gaps = .empty;
    n.wires = &.{};
    n.routed = false;
}

/// Puts back links that are still in memory, so not from before the last `tidy`.
fn restore(r: *Router, net: u16, before: Old) !void {
    const a = r.kept.allocator();
    for (r.nets[net].unit, 0..) |m, i| {
        const n = &r.nets[m];
        n.links = .fromOwnedSlice(try a.dupe(Link, before.links[i]));
        n.gaps = .fromOwnedSlice(try a.dupe(u32, before.gaps[i]));
        n.wires = before.wires[i];
        n.tuned = before.tuned[i];
        n.routed = true;
    }
    try r.occupy(net);
}

/// Is any of the net's copper where another net keeps it away? `raise` makes those
/// places dearer for good.
fn clashesOne(r: *Router, net: u16, raise: bool) bool {
    const class = r.s.board.nets[net].class;
    var found = false;
    for (r.nets[net].links.items) |link| for (link.nodes, 0..) |node, i| {
        // Vias say nothing about the width of the track, so look at the steps beside them.
        const before = i > 0 and link.nodes[i - 1] % r.s.area != node % r.s.area;
        const after = i + 1 < link.nodes.len and link.nodes[i + 1] % r.s.area != node % r.s.area;
        var size: Size = .narrow;
        if (before) size = link.size[i];
        if (after and @backingInt(link.size[i + 1]) < @backingInt(size)) size = link.size[i + 1];
        const tk = r.s.trackKind(net, size);
        if (r.isTaken(net, tk, node)) {
            found = true;
            if (raise) r.history[tk][node] +|= 1;
        }
        const xy = node % r.s.area;
        const vk = if (link.size[i] == .narrow) r.s.small_kind[class] else r.s.via_kind[class];
        if (i > 0 and link.nodes[i - 1] % r.s.area == xy and r.isTaken(net, vk, xy)) {
            found = true;
            if (raise) r.history[vk][xy] +|= 10;
        }
    };
    const n = &r.nets[net];
    if (n.unit.len > 0) for (n.wires) |wire| for (wire.centre) |node| if (r.isTaken(net, r.s.pair_kind[class], node)) {
        found = true;
        if (raise) r.history[r.s.pair_kind[class]][node] +|= 1;
    };
    // These are not on the grid, so measure.
    if (n.tuned) |strokes| if (r.nearby) |near| for (strokes) |x| if (near.clash(net, r.s.mate[net], x) != null) return true;
    return found;
}
/// Does another net keep this place? The net itself counts as one user of its own path. The
/// other net of a pair was there when the path was chosen, so it is not in the way.
fn isTaken(r: *Router, net: u16, kind: usize, index: u32) bool {
    const users = r.users[kind][index];
    if (users <= 1) return false;
    if (!r.isPaired(net)) return true;
    for (r.nets[r.s.mate[net]].spots.items) |p| {
        if (p.kind == kind and index >= p.index and index - p.index < p.len) return users > 2;
    }
    return true;
}

/// All of the net's new tracks and vias.
pub fn strokesOf(r: *Router, net: u16, out: *std.ArrayList(Stroke)) !void {
    const s = r.s;
    out.clearRetainingCapacity();
    if (r.nets[net].tuned) |x| return out.appendSlice(r.gpa, x);
    for (r.nets[net].wires) |x| for (x.pts[0 .. x.pts.len - 1], x.pts[1..]) |a, b|
        try out.append(r.gpa, .{ .pts = .{ a, b }, .half = x.width / 2, .layer = x.layer });
    for (r.nets[net].links.items) |link| {
        var i: usize = 0;
        const nodes = link.nodes;
        while (i + 1 < nodes.len) {
            const a = s.point(nodes[i]);
            if (nodes[i] % s.area == nodes[i + 1] % s.area) {
                const v = s.viaKind(net, link.size[i + 1]);
                try out.append(r.gpa, .{ .pts = .{ a, a }, .half = v.r, .drill_r = v.drill_r, .layer = null });
                i += 1;
                continue;
            }
            const j = link.runEnd(i, s.area);
            try out.append(r.gpa, .{ .pts = .{ a, s.point(nodes[j]) }, .half = s.width(net, link.size[j]) / 2, .layer = nodes[i] / s.area });
            i = j;
        }
    }
}

/// Marks where the net's new tracks and vias keep other nets away.
pub fn occupyOne(r: *Router, net: u16) !void {
    const s = r.s;
    const class = s.board.classOf(net);
    try r.strokesOf(net, &r.strokes);
    if (r.nearby) |*x| try x.add(net, r.strokes.items);
    const spots = &r.nets[net].spots;
    for (s.kinds, 0..) |kind, k| {
        const first = spots.items.len;
        for (r.strokes.items) |*stroke| {
            r.points.clearRetainingCapacity();
            const layers = stroke.layersFor(kind);
            if (layers.count() == 0) continue;
            var it = s.near(stroke.shape(), s.reachFrom(kind, stroke.half, class.clearance, stroke.drill_r));
            while (it.next()) |i| try r.points.append(r.gpa, i);
            if (kind.what == .via) {
                try r.mark(spots, first, @intCast(k), 0);
            } else {
                var l = layers.iterator(.{});
                while (l.next()) |layer| try r.mark(spots, first, @intCast(k), @intCast(layer * s.area));
            }
        }
        for (spots.items[first..]) |p| @memset(r.marks[p.index..][0..p.len], false);
    }
}
fn mark(r: *Router, spots: *std.ArrayList(Spot), first: usize, kind: u16, offset: u32) !void {
    for (r.points.items) |i| {
        const index = offset + i;
        if (r.marks[index]) continue;
        r.marks[index] = true;
        r.users[kind][index] += 1;
        if (spots.items.len > first) {
            const end = &spots.items[spots.items.len - 1];
            if (end.index + end.len == index and end.len < std.math.maxInt(u16)) {
                end.len += 1;
                continue;
            }
        }
        try spots.append(r.gpa, .{ .index = index, .len = 1, .kind = kind });
    }
}

const Piece = struct { nodes: std.ArrayList(u32), box: Bounds };

const Width = struct { kind: usize, size: Size, own: []const u16, users: []const u8, history: []const u16, factor: f32 };

pub fn middle(r: *Router, nodes: []const u32) Point {
    const b = r.bounds(nodes);
    const p = r.s.point(@as(u32, @intCast(b.y0)) * r.s.w + @as(u32, @intCast(b.x0)));
    return .{ .x = p.x + @as(f64, @floatFromInt(b.x1 - b.x0)) * r.s.grid / 2, .y = p.y + @as(f64, @floatFromInt(b.y1 - b.y0)) * r.s.grid / 2 };
}
fn bounds(r: *Router, nodes: []const u32) Bounds {
    var b: Bounds = .{ .x0 = std.math.maxInt(i32), .y0 = std.math.maxInt(i32), .x1 = 0, .y1 = 0, .layers = 0 };
    for (nodes) |node| {
        const i = node % r.s.area;
        const x: i32 = @intCast(i % r.s.w);
        const y: i32 = @intCast(i / r.s.w);
        b = .{ .x0 = @min(b.x0, x), .y0 = @min(b.y0, y), .x1 = @max(b.x1, x), .y1 = @max(b.y1, y), .layers = b.layers | layerBit(node / r.s.area) };
    }
    return b;
}
fn layerBit(layer: u32) u32 {
    return @as(u32, 1) << @intCast(layer);
}
