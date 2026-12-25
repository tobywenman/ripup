//! Connects the nets by negotiated congestion (the PathFinder algorithm). Nets may
//! overlap at first. Each round the price of overlapping rises, until every net has found
//! a path of its own. A net with a copper pour only needs links between the islands that
//! the other nets' tracks cut the pour into, so it takes part in every round.
const std = @import("std");
const Space = @import("Space.zig");
const Size = Space.Size;
const Shape = @import("geom.zig").Shape;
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
pub const Result = struct {
    links: []const []const Link,
    /// Connections that could not be made.
    missing: usize,
    /// Per net: a node on each piece of copper that is still cut off.
    gaps: []const []const u32,
    cost: f64,
    vias: u32,
    length_mm: f64,
    rounds: u32,

    pub fn betterThan(a: Result, b: Result) bool {
        return if (a.missing != b.missing) a.missing < b.missing else a.cost < b.cost - 1e-6;
    }
};

const Spot = struct { kind: u16, index: u32 };
const Net = struct {
    links: std.ArrayList(Link) = .empty,
    /// Where this net's tracks and vias keep other nets away.
    spots: std.ArrayList(Spot) = .empty,
    /// Grid points of its new vias. Only kept up to date while the net is being routed.
    vias: std.ArrayList(u32) = .empty,
    gaps: std.ArrayList(u32) = .empty,
    active: bool = false,
    pour: ?usize = null,
};
const Open = struct {
    /// Cost so far plus the estimate to go.
    f: f32,
    cost: f32,
    node: u32,
    fn order(_: void, a: Open, b: Open) std.math.Order {
        // On a tie, go on from the path that is further along.
        if (a.f == b.f) return std.math.order(b.cost, a.cost);
        return std.math.order(a.f, b.f);
    }
};
const Queue = std.PriorityQueue(Open, void, Open.order);
const State = struct { cost: f32, seen: u32, from: u8, size: Size = .full };
const Label = struct { of: u32, piece: u16 };
const Bounds = struct { x0: i32, y0: i32, x1: i32, y1: i32, layers: u32 };

/// `from` values: 0-7 a step in that direction, `start`, or `via` + the layer left.
const start = 254;
const via = 100;
const dx = [8]i32{ 1, 1, 0, -1, -1, -1, 0, 1 };
const dy = [8]i32{ 0, 1, 1, 1, 0, -1, -1, -1 };

gpa: std.mem.Allocator,
/// Holds links; they are small, so nothing is freed until the attempt ends.
arena: std.mem.Allocator,
s: *const Space,
rng: std.Random.DefaultPrng,
nets: []Net,
/// Per kind and node: how many nets keep it from being used.
users: [][]u8,
/// Per kind and node: price added by past clashes.
history: [][]f32,
marks: [][]u32,
mark: u32 = 0,
clash_cost: f32,
/// Clashes are forbidden, not just expensive.
strict: bool = false,
show_progress: bool = false,

/// Search state per node, valid if `seen` matches `search`.
at: []State,
search: u32 = 0,
queue: Queue = .empty,
/// Which piece of the current net's copper a node belongs to, if `of` matches `labels`.
label: []Label,
labels: u32 = 0,

pub fn init(gpa: std.mem.Allocator, arena: std.mem.Allocator, s: *const Space, seed: u64) !Router {
    const nodes = s.area * s.board.layers.len;
    var r: Router = .{
        .gpa = gpa,
        .arena = arena,
        .s = s,
        .rng = .init(seed),
        .nets = try arena.alloc(Net, s.board.nets.len),
        .users = try arena.alloc([]u8, s.kinds.len),
        .history = try arena.alloc([]f32, s.kinds.len),
        .marks = try arena.alloc([]u32, s.kinds.len),
        .clash_cost = s.config.clash_cost,
        .at = try arena.alloc(State, nodes),
        .label = try arena.alloc(Label, nodes),
    };
    for (r.users, r.history, r.marks, s.own) |*u, *h, *m, o| {
        u.* = try arena.alloc(u8, o.len);
        h.* = try arena.alloc(f32, o.len);
        m.* = try arena.alloc(u32, o.len);
        @memset(u.*, 0);
        @memset(h.*, 0);
        @memset(m.*, 0);
    }
    @memset(r.at, .{ .cost = 0, .seen = 0, .from = start });
    @memset(r.label, .{ .of = 0, .piece = 0 });
    for (r.nets, s.skip, s.terminals) |*n, skip, terms| n.* = .{ .active = terms.len > 1 and !skip };
    for (s.pours, 0..) |p, i| r.nets[p.net].pour = i;
    return r;
}

pub fn deinit(r: *Router) void {
    r.queue.deinit(r.gpa);
    for (r.nets) |*n| n.spots.deinit(r.gpa);
}

/// Nets that can't be connected even while no other net is in the way.
pub fn unroutable(r: *Router) ![]const u16 {
    var out: std.ArrayList(u16) = .empty;
    for (r.nets, 0..) |*n, i| if (n.active and n.pour == null) {
        try r.route(@intCast(i));
        if (n.gaps.items.len > 0) try out.append(r.arena, @intCast(i));
        r.ripUp(@intCast(i));
    };
    return out.items;
}

pub fn run(r: *Router) !Result {
    var order: std.ArrayList(u16) = .empty;
    for (r.nets, 0..) |n, i| if (n.active) try order.append(r.arena, @intCast(i));
    const random = r.rng.random();

    var round: u32 = 0;
    while (round < r.s.config.max_rounds) {
        random.shuffle(u16, order.items);
        for (order.items) |net| {
            if (round > 0 and r.nets[net].pour == null and !r.clashes(net, false)) continue;
            r.ripUp(net);
            try r.route(net);
        }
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
        if (clashing == 0) break;
        r.clash_cost = @min(1000, r.clash_cost * r.s.config.clash_growth);
    }

    // From here on nothing may clash. Nets that still do get one last try.
    r.strict = true;
    for (order.items) |net| if (r.clashes(net, false)) {
        r.ripUp(net);
        try r.route(net);
    };
    for (order.items) |net| if (r.nets[net].pour != null) {
        r.ripUp(net);
        try r.route(net);
    };

    // Reroute each net with the others in place, as long as that helps.
    var best = try r.result(round);
    var last = best;
    for (0..r.s.config.cleanup_passes) |_| {
        random.shuffle(u16, order.items);
        for ([_]bool{ false, true }) |pours| for (order.items) |net| {
            const n = &r.nets[net];
            if ((n.pour != null) != pours) continue;
            const old = try r.arena.dupe(Link, n.links.items);
            const old_gaps = try r.arena.dupe(u32, n.gaps.items);
            const old_cost = r.netCost(old).cost;
            r.ripUp(net);
            try r.route(net);
            // A pour's old links may no longer join its islands, so they can't come back.
            if (!pours and (n.gaps.items.len > old_gaps.len or (n.gaps.items.len == old_gaps.len and r.netCost(n.links.items).cost > old_cost))) {
                r.ripUp(net);
                try r.restore(net, old, old_gaps);
            }
        };
        const now = try r.result(round);
        if (now.betterThan(best)) best = now;
        if (!now.betterThan(last)) break;
        last = now;
    }
    return best;
}

fn result(r: *Router, rounds: u32) !Result {
    const links = try r.arena.alloc([]const Link, r.nets.len);
    const gaps = try r.arena.alloc([]const u32, r.nets.len);
    var out: Result = .{ .links = links, .gaps = gaps, .missing = 0, .cost = 0, .vias = 0, .length_mm = 0, .rounds = rounds };
    for (r.nets, links, gaps) |n, *l, *gap| {
        gap.* = try r.arena.dupe(u32, n.gaps.items);
        l.* = try r.arena.dupe(Link, n.links.items);
        const c = r.netCost(l.*);
        out.missing += gap.len;
        out.cost += c.cost;
        out.vias += c.vias;
        out.length_mm += c.length;
    }
    return out;
}

fn netCost(r: *Router, links: []const Link) struct { cost: f64, vias: u32, length: f64 } {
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
            cost += d * r.s.layer_cost[a / r.s.area] * r.factor(size);
        }
    };
    return .{ .cost = cost, .vias = vias, .length = length };
}

/// Price of copper of this size, relative to full size.
fn factor(r: *Router, size: Size) f32 {
    return switch (size) {
        .full => 1,
        .mid => r.s.config.mid_cost,
        .narrow => r.s.config.neck_cost,
    };
}

fn ripUp(r: *Router, net: u16) void {
    const n = &r.nets[net];
    for (n.spots.items) |p| r.users[p.kind][p.index] -= 1;
    n.spots.clearRetainingCapacity();
    n.links.clearRetainingCapacity();
    n.vias.clearRetainingCapacity();
    n.gaps.clearRetainingCapacity();
}

fn restore(r: *Router, net: u16, links: []const Link, gaps: []const u32) !void {
    const n = &r.nets[net];
    try n.links.appendSlice(r.arena, links);
    try n.gaps.appendSlice(r.arena, gaps);
    try r.occupy(net);
}

/// Is any of the net's copper where another net keeps it away? `raise` makes those
/// places dearer for good.
fn clashes(r: *Router, net: u16, raise: bool) bool {
    const class = r.s.board.nets[net].class;
    var found = false;
    for (r.nets[net].links.items) |link| for (link.nodes, 0..) |node, i| {
        // Vias say nothing about the width of the track, so look at the steps beside them.
        const before = i > 0 and link.nodes[i - 1] % r.s.area != node % r.s.area;
        const after = i + 1 < link.nodes.len and link.nodes[i + 1] % r.s.area != node % r.s.area;
        var size: Size = .narrow;
        if (before) size = link.size[i];
        if (after and @backingInt(link.size[i + 1]) < @backingInt(size)) size = link.size[i + 1];
        const tk = r.s.trackKind(class, size);
        // The net itself counts as one user of its own path.
        if (r.users[tk][node] > 1) {
            found = true;
            if (raise) r.history[tk][node] += r.s.config.history_cost;
        }
        const xy = node % r.s.area;
        const vk = if (link.size[i] == .narrow) r.s.small_kind[class] else r.s.via_kind[class];
        if (i > 0 and link.nodes[i - 1] % r.s.area == xy and r.users[vk][xy] > 1) {
            found = true;
            if (raise) r.history[vk][xy] += r.s.config.history_cost * 10;
        }
    };
    return found;
}

/// Marks where the net's new tracks and vias keep other nets away.
fn occupy(r: *Router, net: u16) !void {
    const s = r.s;
    const class = s.board.classOf(net);
    r.mark += 1;
    for (r.nets[net].links.items) |link| {
        var i: usize = 0;
        const nodes = link.nodes;
        while (i + 1 < nodes.len) {
            const a = s.point(nodes[i]);
            if (nodes[i] % s.area == nodes[i + 1] % s.area) {
                const v = s.viaKind(net, link.size[i + 1]);
                try r.keepAway(net, null, .{ .pts = &.{a} }, v.r, class.clearance, v.drill_r);
                i += 1;
                continue;
            }
            const j = link.runEnd(i, s.area);
            try r.keepAway(net, nodes[i] / s.area, .{ .pts = &.{ a, s.point(nodes[j]) } }, s.width(net, link.size[j]) / 2, class.clearance, 0);
            i = j;
        }
    }
}
fn keepAway(r: *Router, net: u16, layer: ?u32, line: Shape, half: f64, clearance: f64, drill_r: f64) !void {
    const s = r.s;
    for (s.kinds, 0..) |kind, k| {
        var it = s.near(line, s.reachFrom(kind, half, clearance, drill_r));
        while (it.next()) |i| {
            const first: u32 = if (kind.what == .via) 0 else layer orelse 0;
            const last: u32 = if (kind.what == .via) 0 else layer orelse @intCast(s.board.layers.len - 1);
            for (first..last + 1) |l| {
                const index: u32 = @intCast(l * s.area + i);
                if (r.marks[k][index] == r.mark) continue;
                r.marks[k][index] = r.mark;
                r.users[k][index] +|= 1;
                try r.nets[net].spots.append(r.gpa, .{ .kind = @intCast(k), .index = index });
            }
        }
    }
}

const Piece = struct { nodes: std.ArrayList(u32), box: Bounds };

/// Joins all copper of one net. The net must have been ripped up.
fn route(r: *Router, net: u16) !void {
    var temp: std.heap.ArenaAllocator = .init(r.gpa);
    defer temp.deinit();
    const a = temp.allocator();
    const n = &r.nets[net];

    var pieces: std.ArrayList(Piece) = .empty;
    r.labels += 1;
    for (r.s.terminals[net]) |t| {
        if (n.pour) |p| {
            if (r.labelOf(t.nodes[0]) != null) continue; // the pour already joins it to another
            try pieces.append(a, try r.flood(a, r.s.pours[p], t.nodes, @intCast(pieces.items.len)));
        } else {
            var piece: Piece = .{ .nodes = .empty, .box = undefined };
            try piece.nodes.appendSlice(a, t.nodes);
            for (t.nodes) |node| r.setLabel(node, @intCast(pieces.items.len));
            piece.box = r.bounds(t.nodes);
            try pieces.append(a, piece);
        }
    }

    var left = pieces.items.len;
    var current: usize = 0;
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
        const link = try r.findPath(net, pieces.items, @intCast(current)) orelse {
            try n.gaps.append(r.arena, pieces.items[current].nodes.items[0]);
            for (pieces.items[current].nodes.items) |node| r.label[node].of = 0;
            pieces.items[current].nodes = .empty;
            continue;
        };
        try n.links.append(r.arena, link);
        for (link.nodes[0 .. link.nodes.len - 1], link.nodes[1..]) |b, c| {
            if (b % r.s.area == c % r.s.area) try n.vias.append(r.arena, b % r.s.area);
        }
        const hit = r.labelOf(link.nodes[link.nodes.len - 1]).?;
        const keep = if (pieces.items[hit].nodes.items.len > pieces.items[current].nodes.items.len) hit else current;
        const gone = if (keep == hit) current else hit;
        const into = &pieces.items[keep];
        for ([_][]const u32{ link.nodes, pieces.items[gone].nodes.items }) |nodes| for (nodes) |node| {
            if (r.labelOf(node) == @as(u16, @intCast(keep))) continue;
            r.setLabel(node, @intCast(keep));
            try into.nodes.append(a, node);
        };
        for ([_]Bounds{ pieces.items[gone].box, r.bounds(link.nodes) }) |b| into.box = .{
            .x0 = @min(into.box.x0, b.x0),
            .y0 = @min(into.box.y0, b.y0),
            .x1 = @max(into.box.x1, b.x1),
            .y1 = @max(into.box.y1, b.y1),
            .layers = into.box.layers | b.layers,
        };
        pieces.items[gone].nodes = .empty;
        current = keep;
    }
    try r.occupy(net);
}

const Width = struct { kind: usize, size: Size, own: []const u16, users: []const u8, history: []const f32, factor: f32 };

fn labelOf(r: *Router, node: u32) ?u16 {
    const l = r.label[node];
    return if (l.of == r.labels) l.piece else null;
}
fn setLabel(r: *Router, node: u32, l: u16) void {
    r.label[node] = .{ .of = r.labels, .piece = l };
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

/// Everything the pour joins to `seeds`, with the other nets' tracks where they are now.
fn flood(r: *Router, a: std.mem.Allocator, pour: Space.Pour, seeds: []const u32, l: u16) !Piece {
    const s = r.s;
    // Only the distance estimate uses the box, and pours search without one.
    var piece: Piece = .{ .nodes = .empty, .box = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0, .layers = 0 } };
    for (seeds) |node| if (r.labelOf(node) == null) {
        r.setLabel(node, l);
        try piece.nodes.append(a, node);
    };
    const opened = try a.alloc(bool, s.terminals[pour.net].len);
    @memset(opened, false);
    var i: usize = 0;
    while (i < piece.nodes.items.len) : (i += 1) {
        const node = piece.nodes.items[i];
        for ([_]i64{ 1, -1, s.w, -@as(i64, s.w) }) |d| {
            const next: u32 = @intCast(std.math.clamp(@as(i64, node) + d, 0, @as(i64, @intCast(pour.cells.len - 1))));
            if (r.labelOf(next) != null) continue;
            switch (pour.cells[next]) {
                .none => continue,
                .pad => {},
                .pour => if (r.users[pour.kind][next] > 0) continue,
            }
            r.setLabel(next, l);
            try piece.nodes.append(a, next);
        }
        // Reaching a plated hole gives access to the other layers.
        const t = pour.terminal[node];
        if (t == 0 or opened[t - 1]) continue;
        opened[t - 1] = true;
        for (s.terminals[pour.net][t - 1].nodes) |other| if (r.labelOf(other) == null) {
            r.setLabel(other, l);
            try piece.nodes.append(a, other);
        };
    }
    return piece;
}

/// Cheapest path from piece `source` to any other piece (A*).
fn findPath(r: *Router, net: u16, pieces: []const Piece, source: u16) !?Link {
    const s = r.s;
    const class = s.board.nets[net].class;
    // The widths to choose from, without repeats.
    var widths: [3]Width = undefined;
    var count: usize = 0;
    for (std.enums.values(Size)) |size| {
        const k = s.trackKind(class, size);
        for (widths[0..count]) |w| {
            if (w.kind == k) break;
        } else {
            widths[count] = .{ .kind = k, .size = size, .own = s.own[k], .users = r.users[k], .history = r.history[k], .factor = r.factor(size) };
            count += 1;
        }
    }
    const vk = s.via_kind[class];
    const nk = s.neck_kind[class];
    const own_neck = s.own[nk];
    const sk = s.small_kind[class];
    const own_via = s.own[vk];
    const own_small = s.own[sk];
    const g: f32 = @floatCast(s.grid);
    const estimate = r.nets[net].pour == null;
    r.search += 1;
    r.queue.clearRetainingCapacity();
    for (pieces[source].nodes.items) |node| {
        if (!s.routable[node / s.area] and r.nets[net].pour == null) continue;
        if (own_neck[node] != 0 and own_neck[node] != net) continue;
        if (r.strict and r.users[nk][node] > 0) continue;
        if (r.at[node].seen == r.search) continue;
        r.at[node] = .{ .cost = 0, .seen = r.search, .from = start };
        try r.queue.push(r.gpa, .{ .f = if (estimate) r.toGo(pieces, source, node) else 0, .cost = 0, .node = node });
    }
    while (r.queue.pop()) |open| {
        const node = open.node;
        const base = r.at[node].cost;
        if (open.cost > base) continue; // a cheaper way here was found since
        if (r.labelOf(node)) |l| if (l != source) return try r.trace(node);

        const layer = node / s.area;
        const xy = node % s.area;
        const from = r.at[node].from;
        // A step needs room for its width at both ends.
        var fits: [3]bool = undefined;
        for (widths[0..count], fits[0..count]) |w, *f| f.* = (w.own[node] == 0 or w.own[node] == net) and !(r.strict and w.users[node] > 0);
        if (s.routable[layer]) for (0..8) |d| {
            // The border is always blocked, so a step never leaves the grid.
            const next: u32 = @intCast(@as(i64, node) + dy[d] * @as(i64, s.w) + dx[d]);
            const o = own_neck[next];
            if (o != 0 and o != net) continue; // not even a narrow track fits
            const len: f32 = if (d % 2 == 0) g else g * std.math.sqrt2;
            var step = std.math.inf(f32);
            var size: Size = .full;
            for (widths[0..count], fits[0..count]) |w, fit| {
                if (!fit or (w.own[next] != 0 and w.own[next] != net)) continue;
                const users = w.users[next];
                if (r.strict and users > 0) continue;
                const c = len * (s.layer_cost[layer] * w.factor + w.history[next] + r.clash_cost * @as(f32, @floatFromInt(users)));
                if (c < step) {
                    step = c;
                    size = w.size;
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
            try r.reach(pieces, source, next, cost, @intCast(d), size, estimate);
        };
        if (from >= via and from != start) continue;
        var hop = std.math.inf(f32);
        var via_size: Size = .full;
        for ([_]usize{ vk, sk }, [_][]const u16{ own_via, own_small }, [_]f32{ 1, s.config.neck_cost }) |k, o, price| {
            if (o[xy] != 0 and o[xy] != net) continue;
            const users = r.users[k][xy];
            if (r.strict and users > 0) continue;
            const c = s.config.via_cost * price + r.history[k][xy] + 10 * r.clash_cost * @as(f32, @floatFromInt(users));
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
            if (l == layer or r.known(next, cost)) continue;
            if (r.nearOwnVia(net, xy)) break;
            if (s.routable[l] or r.labelOf(next) != null) try r.reach(pieces, source, next, cost, @intCast(via + layer), via_size, estimate);
        }
    }
    return null;
}

/// Has the search already found a way to this node that is as cheap?
fn known(r: *Router, node: u32, cost: f32) bool {
    const a = r.at[node];
    return a.seen == r.search and cost >= a.cost - 1e-5;
}

fn reach(r: *Router, pieces: []const Piece, source: u16, node: u32, cost: f32, from: u8, size: Size, estimate: bool) !void {
    if (r.known(node, cost)) return;
    r.at[node] = .{ .cost = cost, .seen = r.search, .from = from, .size = size };
    try r.queue.push(r.gpa, .{ .f = cost + if (estimate) r.toGo(pieces, source, node) else 0, .cost = cost, .node = node });
}

fn layerBit(layer: u32) u32 {
    return @as(u32, 1) << @intCast(layer);
}

/// Lower bound on the cost from a node to the nearest other piece.
fn toGo(r: *Router, pieces: []const Piece, source: u16, node: u32) f32 {
    const i = node % r.s.area;
    const x: i32 = @intCast(i % r.s.w);
    const y: i32 = @intCast(i / r.s.w);
    const here = layerBit(node / r.s.area);
    var best: f32 = std.math.inf(f32);
    for (pieces, 0..) |p, k| {
        if (k == source or p.nodes.items.len == 0) continue;
        const a: f32 = @floatFromInt(@max(p.box.x0 - x, x - p.box.x1, 0));
        const b: f32 = @floatFromInt(@max(p.box.y0 - y, y - p.box.y1, 0));
        // A piece that has nothing on this layer costs at least one via.
        const vias: f32 = if (p.box.layers & here == 0) r.s.config.via_cost else 0;
        best = @min(best, (@max(a, b) + (std.math.sqrt2 - 1) * @min(a, b)) * @as(f32, @floatCast(r.s.grid)) + vias);
    }
    return best;
}

/// Two drill holes of one net still need a gap between them.
fn nearOwnVia(r: *Router, net: u16, xy: u32) bool {
    const gap = r.s.board.classOf(net).drill + r.s.board.rules.hole_to_hole;
    const p = r.s.point(xy);
    for (r.nets[net].vias.items) |v| if (r.s.point(v).sub(p).len() < gap) return true;
    return false;
}

fn trace(r: *Router, end: u32) !Link {
    var nodes: std.ArrayList(u32) = .empty;
    var sizes: std.ArrayList(Size) = .empty;
    var node = end;
    while (true) {
        try nodes.append(r.arena, node);
        try sizes.append(r.arena, r.at[node].size);
        const from = r.at[node].from;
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
