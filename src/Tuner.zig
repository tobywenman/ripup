//! Makes tracks longer until the ones that belong together have the same length. This is the
//! last step: the paths stay as they are, apart from bumps where there is room for them. Only nets
//! that still have the wrong length are routed anew.
const std = @import("std");
const geom = @import("geom.zig");
const Rules = @import("Rules.zig");
const Space = @import("Space.zig");
const Router = @import("Router.zig");
const Point = geom.Point;
const Shape = geom.Shape;
const Stroke = Router.Stroke;
const Tuner = @This();

/// What became of the nets that should have the same length.
pub const Report = struct {
    /// Nets or pairs compared, and how many are within their tolerance.
    compared: u32 = 0,
    matched: u32 = 0,
    misses: []const Miss = &.{},
    /// Nets without a single way between two pads that could be measured: they are not
    /// finished, very short, a pour, or their tracks were there before.
    unmeasured: []const u16 = &.{},

    pub const Miss = struct { net: u16, short_by: f64 };
};

/// The way from one pad to another, which decides the length, and the net's other copper.
const Path = struct {
    way: std.ArrayList(Stroke) = .empty,
    rest: std.ArrayList(Stroke) = .empty,
    length: f64 = 0,
    changed: bool = false,
    lengthened: bool = false,
};

/// The length that a net should have between two of its terminals.
const Aim = struct { net: u16, ends: [2]usize, target: f64, within: f64, length: f64 };

r: *Router,
a: std.mem.Allocator,
paths: std.AutoHashMapUnmanaged(u16, Path) = .empty,
report: Report = .{},
misses: std.ArrayList(Report.Miss) = .empty,
unmeasured: std.ArrayList(u16) = .empty,
aims: std.ArrayList(Aim) = .empty,
/// Between which terminals the path of a net was measured.
measured: std.AutoHashMapUnmanaged(u16, [2]usize) = .empty,

pub fn run(r: *Router, a: std.mem.Allocator) !Report {
    var t: Tuner = .{ .r = r, .a = a };
    const s = r.s;
    if (s.config.pair_skew_mm > 0) for (r.nets) |n| if (n.unit.len == 2) {
        const legs = try r.workers[0].legs(a, n.unit);
        for (n.unit, 0..) |net, i| {
            const ends = if (legs.len > 0) [2]usize{ legs[0][0].terms[i], legs[0][1].terms[i] } else t.endsOf(net, "", "") orelse continue;
            try t.trace(net, ends[0], ends[1]);
        }
        for (n.unit) |net| if (!t.paths.contains(net)) try t.unmeasured.append(a, net);
    };
    for (s.config.match) |m| {
        var group: std.ArrayList(u16) = .empty;
        for (r.nets, s.board.nets, 0..) |n, info, i| {
            for (m.nets) |glob| {
                if (Rules.globMatch(glob, info.name)) break;
            } else continue;
            const net: u16 = @intCast(i);
            // With parts given, measure between those, unless an earlier group has done this net.
            const ends = t.endsOf(net, m.from, m.to);
            const same = if (t.measured.get(net)) |x| (if (ends) |e| x[0] == e[0] and x[1] == e[1] else false) else false;
            const done = if (t.paths.get(net)) |p| m.from.len == 0 or (p.lengthened and same) else false;
            if (!done) {
                _ = t.paths.remove(net);
                if (n.active) if (ends) |e| try t.trace(net, e[0], e[1]);
                if (!t.paths.contains(net)) {
                    try t.unmeasured.append(a, net);
                    continue;
                }
            }
            try group.append(a, net);
        }
        try t.match(group.items, m.within_mm, m.longer_mm, m.length_mm);
    }
    try t.fit();
    // Pairs come last, as they have to match more closely than groups.
    if (s.config.pair_skew_mm > 0) for (r.nets) |n| if (n.unit.len == 2) {
        const legs = try r.workers[0].legs(a, n.unit);
        if (legs.len < 2) {
            try t.match(n.unit, s.config.pair_skew_mm, null, null);
            continue;
        }
        // Between chips each stretch has to match, not just the sum.
        for (legs) |leg| {
            for (n.unit, 0..) |net, i| {
                _ = t.paths.remove(net);
                try t.trace(net, leg[0].terms[i], leg[1].terms[i]);
                if (!t.paths.contains(net) and std.mem.indexOfScalar(u16, t.unmeasured.items, net) == null) try t.unmeasured.append(a, net);
            }
            try t.match(n.unit, s.config.pair_skew_mm, null, null);
        }
    };
    t.report.misses = t.misses.items;
    t.report.unmeasured = t.unmeasured.items;
    return t.report;
}

/// The pads to measure between: those of two parts, or the only two there are.
fn endsOf(t: *Tuner, net: u16, from: []const u8, to: []const u8) ?[2]usize {
    const terms = t.r.s.terminals[net];
    if (from.len == 0) return if (terms.len == 2) .{ 0, 1 } else null;
    var out: [2]?usize = @splat(null);
    for (terms, 0..) |term, i| for (term.parts) |part| for ([_][]const u8{ from, to }, &out) |name, *o| {
        if (std.mem.eql(u8, part, name)) o.* = i;
    };
    return if (out[0] != null and out[1] != null and out[0].? != out[1].?) .{ out[0].?, out[1].? } else null;
}

/// Gives all nets the length of the longest, or `exact`, or as much of it as there is room for.
fn match(t: *Tuner, nets: []const u16, within: f64, longer: ?f64, exact: ?f64) !void {
    var target: f64 = 0;
    var count: usize = 0;
    for (nets) |net| if (t.paths.get(net)) |p| {
        target = @max(target, p.length);
        count += 1;
    };
    if (count < @as(usize, if (exact == null) 2 else 1)) return;
    target = exact orelse target + (longer orelse 0);
    const group = nets.len > 2 or longer != null or exact != null;
    const alone = !group;
    var worst: Report.Miss = .{ .net = 0, .short_by = 0 };
    for (nets, 0..) |net, i| {
        const p = t.paths.getPtr(net) orelse continue;
        const mate = t.r.s.mate[net];
        const both = !alone and t.r.s.config.pair_skew_mm > 0 and mate != 0 and t.paths.contains(mate) and std.mem.indexOfScalar(u16, nets, mate) != null;
        if (both) {
            if (std.mem.indexOfScalar(u16, nets[0..i], mate) == null) try t.matchPair(.{ net, mate }, target, within);
        } else if (p.changed or target - p.length > within) try t.lengthen(net, p, @max(0, target - p.length));
        const short = target - p.length;
        if (group) {
            t.report.compared += 1;
            if (mate == 0) if (t.measured.get(net)) |ends| try t.aims.append(t.a, .{ .net = net, .ends = ends, .target = target, .within = within, .length = p.length });
            if (@abs(short) <= within + 1e-6) t.report.matched += 1 else try t.misses.append(t.a, .{ .net = net, .short_by = short });
        } else if (short > worst.short_by) worst = .{ .net = net, .short_by = short };
    }
    if (group) return;
    t.report.compared += 1;
    if (worst.short_by <= within + 1e-6) t.report.matched += 1 else try t.misses.append(t.a, worst);
}

/// Nets that `fit` takes out in one try.
const most_at_once = 5;
fn missBy(x: Aim) f64 {
    return @max(0, @abs(x.target - x.length) - x.within);
}
/// Routes nets anew that bumps alone don't give the right length, together with some of their
/// neighbours. Changes stay if the lengths are better in all and nothing opens.
fn fit(t: *Tuner) !void {
    const r = t.r;
    const s = r.s;
    const w = &r.workers[0];
    if (s.config.fit_share == 0) return;
    if (r.stop) |stop| if (stop.fitting()) return;
    // A net that has to match on several legs would lose one for the other.
    var list: std.ArrayList(Aim) = .empty;
    for (t.aims.items) |x| {
        var n: u32 = 0;
        for (t.aims.items) |y| n += @intFromBool(x.net == y.net);
        if (n == 1 and r.nets[x.net].pour == null and r.nets[x.net].gaps.items.len == 0 and s.orders[x.net].stops.len == 0) try list.append(t.a, x);
    }
    const aims = list.items;
    var total: f64 = 0;
    for (aims) |x| total += missBy(x);
    if (total == 0) return;
    const first = total;
    const a = t.a;
    // Pairs still need what was measured before.
    const paths = t.paths;
    const measured = t.measured;
    defer {
        t.a = a;
        t.paths = paths;
        t.measured = measured;
    }
    var temp: std.heap.ArenaAllocator = .init(r.gpa);
    defer temp.deinit();
    t.a = temp.allocator();
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    r.strict = true;
    r.hasty = true;
    var tries: u32 = 0;
    var idle: u32 = 0;
    while (total > 0 and idle < 20 * aims.len) : (tries += 1) {
        if (r.stop) |stop| if (stop.fitting()) break;
        if (tries % 50 == 49) try r.tidy();
        idle += 1;
        t.paths = .empty;
        t.measured = .empty;
        _ = temp.reset(.retain_capacity);

        // One with the wrong length, and some that are in its way.
        var some: [most_at_once]usize = undefined;
        some[0] = while (true) {
            const i = random.uintLessThan(usize, aims.len);
            if (missBy(aims[i]) > 0) break i;
        };
        var count: usize = 1;
        const more = random.uintLessThan(usize, most_at_once);
        for (0..12) |_| {
            if (count > more) break;
            const i = random.uintLessThan(usize, aims.len);
            if (std.mem.indexOfScalar(usize, some[0..count], i) != null or !r.nets[aims[i].net].box.overlaps(r.nets[aims[some[0]].net].box)) continue;
            some[count] = i;
            count += 1;
        }
        const mine = some[0..count];
        var before: f64 = 0;
        var olds: [most_at_once]Saved = undefined;
        for (mine, olds[0..count]) |i, *o| {
            before += missBy(aims[i]);
            o.* = try .of(t.a, r, aims[i].net);
            r.ripUpOne(aims[i].net);
        }
        var after: f64 = 0;
        var lengths: [most_at_once]f64 = undefined;
        const ok = for (mine, lengths[0..count]) |i, *length| {
            length.* = try t.aimed(w, random, aims[i]) orelse break false;
            var x = aims[i];
            x.length = length.*;
            after += missBy(x);
            if (after >= before - 1e-3) break false;
        } else true;
        if (!ok) {
            for (mine) |i| r.ripUpOne(aims[i].net);
            for (mine, olds[0..count]) |i, o| try o.putBack(r, aims[i].net);
            continue;
        }
        for (mine, lengths[0..count]) |i, length| {
            aims[i].length = length;
            const n = &r.nets[aims[i].net];
            if (n.tuned) |x| n.tuned = try a.dupe(Stroke, x);
        }
        total = 0;
        for (aims) |x| total += missBy(x);
        idle = 0;
    }
    try r.tidy();
    if (s.config.progress) std.debug.print("  lengths: {d} tries, {d:.1} mm wrong in all instead of {d:.1}\n", .{ tries, total, first });

    for (aims) |x| {
        const k = for (t.misses.items, 0..) |m, k| {
            if (m.net == x.net) break k;
        } else null;
        if (k) |i| {
            _ = t.misses.orderedRemove(i);
        } else t.report.matched -= 1;
        if (missBy(x) <= 1e-6) t.report.matched += 1 else try t.misses.append(a, .{ .net = x.net, .short_by = x.target - x.length });
    }
}
const Saved = struct {
    links: []const Router.Link,
    wires: @FieldType(Router.Net, "wires"),
    tuned: ?[]const Stroke,

    fn of(a: std.mem.Allocator, r: *Router, net: u16) !Saved {
        const n = r.nets[net];
        return .{ .links = try Router.copyLinks(a, n.links.items), .wires = n.wires, .tuned = n.tuned };
    }
    fn putBack(o: Saved, r: *Router, net: u16) !void {
        const n = &r.nets[net];
        n.links = .fromOwnedSlice(try Router.copyLinks(r.workers[0].arena.allocator(), o.links));
        n.wires = o.wires;
        n.tuned = o.tuned;
        n.routed = true;
        try r.occupyOne(net);
    }
};
/// Routes a net with about the right length and adds bumps. Returns the length, or null if
/// there is no way.
fn aimed(t: *Tuner, w: *Router.Worker, random: std.Random, x: Aim) !?f64 {
    const r = t.r;
    const s = r.s;
    const ends = [2]Point{ r.middle(s.terminals[x.net][x.ends[0]].nodes), r.middle(s.terminals[x.net][x.ends[1]].nodes) };
    const along = ends[1].sub(ends[0]);
    const direct = along.len();
    var best: ?f64 = null;
    var kept: ?Saved = null;
    for (0..4) |try_nr| {
        w.detour = null;
        defer w.detour = null;
        if (try_nr > 0) {
            // A place from which both ends together are about the right length away.
            const f = 0.1 + 0.8 * random.float(f64);
            const sum = x.target * (0.7 + 0.3 * random.float(f64));
            if (sum <= direct or direct < 1e-6) break;
            var off: [2]f64 = .{ 0, sum };
            for (0..20) |_| {
                const m = (off[0] + off[1]) / 2;
                const way = std.math.hypot(f * direct, m) + std.math.hypot((1 - f) * direct, m);
                if (way < sum) off[0] = m else off[1] = m;
            }
            const h = if (random.boolean()) off[0] else -off[0];
            const p: Point = .{ .x = ends[0].x + along.x * f - along.y / direct * h, .y = ends[0].y + along.y * f + along.x / direct * h };
            const gx = @round((p.x - s.origin.x) / s.grid);
            const gy = @round((p.y - s.origin.y) / s.grid);
            if (gx < 1 or gy < 1 or gx > @as(f64, @floatFromInt(s.w - 2)) or gy > @as(f64, @floatFromInt(s.h - 2))) continue;
            const layer = random.uintLessThan(u32, @intCast(s.routable.len));
            const node = layer * s.area + @as(u32, @intFromFloat(gy)) * s.w + @as(u32, @intFromFloat(gx));
            if (!s.routable[layer] or !r.isOpen(s.trackKind(x.net, .full), x.net, node)) continue;
            w.detour = .{ .from = @intCast(x.ends[0]), .to = @intCast(x.ends[1]), .past = node };
        }
        r.quick = try_nr > 0;
        defer r.quick = false;
        r.ripUpOne(x.net);
        try w.route(x.net);
        if (r.nets[x.net].gaps.items.len > 0) {
            if (try_nr == 0) return null;
            continue;
        }
        try r.occupyOne(x.net);
        _ = t.paths.remove(x.net);
        try t.trace(x.net, x.ends[0], x.ends[1]);
        const p = t.paths.getPtr(x.net) orelse continue;
        if (p.changed or p.length < x.target) try t.lengthen(x.net, p, @max(0, x.target - p.length));
        if (best == null or @abs(p.length - x.target) < @abs(best.? - x.target)) {
            best = p.length;
            kept = try .of(t.a, r, x.net);
        }
        if (@abs(p.length - x.target) <= x.within) return p.length;
        // Too long even by the shortest way.
        if (try_nr == 0 and p.length > x.target) return p.length;
    }
    r.ripUpOne(x.net);
    if (kept) |k| try k.putBack(r, x.net);
    return best;
}

/// Brings the two nets of a pair closer to the length of their group, but only as far as both
/// can follow: it matters more that they match each other.
fn matchPair(t: *Tuner, nets: [2]u16, target: f64, within: f64) !void {
    const skew = t.r.s.config.pair_skew_mm;
    var short = nets[0];
    var long = nets[1];
    if (t.paths.get(short).?.length > t.paths.get(long).?.length) std.mem.swap(u16, &short, &long);
    const a = t.paths.getPtr(short).?;
    const b = t.paths.getPtr(long).?;
    if (a.changed or b.length - a.length > skew) try t.lengthen(short, a, b.length - a.length);
    if (b.changed) try t.lengthen(long, b, 0);
    if (b.length - a.length > skew + 1e-6 or target - b.length <= within) return;

    var before = a.*;
    before.way = try a.way.clone(t.a);
    before.rest = try a.rest.clone(t.a);
    try t.lengthen(short, a, target - a.length);
    if (a.length > b.length) try t.lengthen(long, b, a.length - b.length);
    if (a.length - b.length <= skew + 1e-6) return;
    a.* = before;
    try t.lengthen(short, a, @max(0, b.length - a.length));
}

/// A place where tracks end, or a terminal.
const Place = struct { at: Point, layer: usize };
const Edge = struct {
    a: usize,
    b: usize,
    length: f64,
    /// Which track or via. None inside a terminal.
    piece: ?usize,
};

/// Finds the way between two of the net's terminals. Nets with a gap on the way are left out.
fn trace(t: *Tuner, net: u16, from: usize, to: usize) !void {
    try t.measured.put(t.a, net, .{ from, to });
    try t.traceWith(net, from, to, false);
    // Perhaps some tracks are joined off their centre lines.
    if (!t.paths.contains(net)) try t.traceWith(net, from, to, true);
}

/// Short tracks from ends that lie inside another track to its centre line.
fn bridge(t: *Tuner, all: []const Stroke) ![]const Stroke {
    var out: std.ArrayList(Stroke) = .empty;
    try out.appendSlice(t.a, all);
    for (all, 0..) |x, i| {
        if (x.layer == null) continue;
        const way = x.pts[1].sub(x.pts[0]);
        const l2 = way.x * way.x + way.y * way.y;
        if (l2 < 1e-12) continue;
        for (all, 0..) |y, j| {
            if (i == j or (y.layer != null and y.layer.? != x.layer.?)) continue;
            for (y.pts[0..if (y.layer == null) 1 else 2]) |p| {
                const d = p.sub(x.pts[0]);
                const k = std.math.clamp((d.x * way.x + d.y * way.y) / l2, 0, 1);
                const q: Point = .{ .x = x.pts[0].x + way.x * k, .y = x.pts[0].y + way.y * k };
                const off = q.sub(p).len();
                if (off < 1e-5 or off >= x.half - 1e-6) continue;
                var link = x;
                link.pts = .{ p, q };
                if (y.layer != null) link.half = @min(x.half, y.half);
                try out.append(t.a, link);
            }
        }
    }
    return out.items;
}

fn traceWith(t: *Tuner, net: u16, from: usize, to: usize, loose: bool) !void {
    const r = t.r;
    const s = r.s;
    const a = t.a;
    if (r.nets[net].pour != null) return;
    const near = 1e-5;
    try r.strokesOf(net, &r.strokes);
    const all = if (loose) try t.bridge(r.strokes.items) else r.strokes.items;
    // Cut the tracks where others end on them.
    var pieces: std.ArrayList(Stroke) = .empty;
    for (all) |x| {
        if (x.layer == null) {
            try pieces.append(a, x);
            continue;
        }
        const way = x.pts[1].sub(x.pts[0]);
        const len = way.len();
        if (len < 1e-6) continue;
        var cuts: std.ArrayList(f64) = .empty;
        try cuts.append(a, len);
        for (all) |y| if (y.layer == null or y.layer.? == x.layer.?) for (y.pts) |p| {
            const d = p.sub(x.pts[0]);
            const along = (d.x * way.x + d.y * way.y) / len;
            const off = @abs(d.x * way.y - d.y * way.x) / len;
            if (off < near and along > near and along < len - near) try cuts.append(a, along);
        };
        std.mem.sort(f64, cuts.items, {}, std.sort.asc(f64));
        var last: f64 = 0;
        for (cuts.items) |c| if (c > last + near) {
            var piece = x;
            if (last > 0) piece.pts[0] = .{ .x = x.pts[0].x + way.x * last / len, .y = x.pts[0].y + way.y * last / len };
            if (c < len) piece.pts[1] = .{ .x = x.pts[0].x + way.x * c / len, .y = x.pts[0].y + way.y * c / len };
            try pieces.append(a, piece);
            last = c;
        };
    }

    // Terminals come first in the numbering, then the places.
    const terms = s.terminals[net];
    var places: std.ArrayList(Place) = .empty;
    var edges: std.ArrayList(Edge) = .empty;
    for (pieces.items, 0..) |x, i| if (x.layer) |layer| {
        var ends: [2]usize = undefined;
        for (x.pts, &ends) |p, *end| end.* = terms.len + (for (places.items, 0..) |q, k| {
            if (q.layer == layer and q.at.sub(p).len() < near) break k;
        } else new: {
            try places.append(a, .{ .at = p, .layer = layer });
            break :new places.items.len - 1;
        });
        try edges.append(a, .{ .a = ends[0], .b = ends[1], .length = x.pts[1].sub(x.pts[0]).len(), .piece = i });
    };
    // A via can also stand on a pad with no track on that layer.
    for (pieces.items, 0..) |x, i| if (x.layer == null) {
        var last: ?usize = null;
        for (0..s.board.layers.len) |layer| {
            const k = for (places.items, 0..) |q, k| {
                if (q.layer == layer and q.at.sub(x.pts[0]).len() < near) break k;
            } else new: {
                if (t.terminalAt(net, x.pts[0], layer) == null) continue;
                try places.append(a, .{ .at = x.pts[0], .layer = layer });
                break :new places.items.len - 1;
            };
            const depths = s.board.depths;
            if (last) |l| try edges.append(a, .{ .a = terms.len + l, .b = terms.len + k, .length = @abs(depths[layer] - depths[places.items[l].layer]), .piece = i });
            last = k;
        }
    };
    for (places.items, terms.len..) |q, k| if (t.terminalAt(net, q.at, q.layer)) |term|
        try edges.append(a, .{ .a = term, .b = k, .length = try t.leadIn(terms[term], q.at, q.layer), .piece = null });

    // Shortest way. There are few branches, so simply repeat until nothing changes.
    const far = std.math.inf(f64);
    const dist = try a.alloc(f64, terms.len + places.items.len);
    const back = try a.alloc(usize, dist.len);
    const branches = try a.alloc(u32, dist.len);
    @memset(dist, far);
    @memset(branches, 0);
    dist[from] = 0;
    var again = true;
    while (again) {
        again = false;
        for (edges.items, 0..) |e, i| for ([_][2]usize{ .{ e.a, e.b }, .{ e.b, e.a } }) |step| if (dist[step[0]] + e.length < dist[step[1]] - 1e-9) {
            dist[step[1]] = dist[step[0]] + e.length;
            back[step[1]] = i;
            again = true;
        };
    }
    if (dist[to] == far) return;

    var p: Path = .{ .length = dist[to] };
    const used = try a.alloc(bool, pieces.items.len);
    @memset(used, false);
    for (edges.items) |e| {
        branches[e.a] += 1;
        branches[e.b] += 1;
    }
    var at = to;
    var open = false; // may the next track join the last?
    while (at != from) {
        const e = edges.items[back[at]];
        const next = if (e.a == at) e.b else e.a;
        if (e.piece) |i| {
            var x = pieces.items[i];
            const items = p.way.items;
            if (x.layer == null) {
                // One via can take several steps.
                if (!used[i]) try p.way.append(a, x);
                open = false;
            } else {
                if (e.a != at) std.mem.swap(Point, &x.pts[0], &x.pts[1]);
                if (open and joins(items[items.len - 1], x)) items[items.len - 1].pts[1] = x.pts[1] else try p.way.append(a, x);
                open = branches[next] <= 2;
            }
            used[i] = true;
        } else open = false;
        at = next;
    }
    for (pieces.items, used) |x, yes| if (!yes) try p.rest.append(a, x);
    if (terms.len == 2 and p.rest.items.len > 0) {
        // With only two ends to join, the rest leads nowhere.
        p.rest.clearRetainingCapacity();
        p.changed = true;
    }
    if (terms.len == 2) p.length -= unfold(&p) + try t.skipDetours(&p);
    try t.paths.put(a, net, p);
}
/// Do they go on in the same direction?
fn joins(x: Stroke, y: Stroke) bool {
    if (x.layer == null or y.layer == null or x.layer.? != y.layer.? or @abs(x.half - y.half) > 1e-6) return false;
    const u = x.pts[1].sub(x.pts[0]);
    const v = y.pts[1].sub(y.pts[0]);
    return @abs(u.x * v.y - u.y * v.x) < 1e-5 * @min(u.len(), v.len()) and u.x * v.x + u.y * v.y > 0;
}
/// The terminal that a track ending here is joined to.
fn terminalAt(t: *Tuner, net: u16, p: Point, layer: usize) ?usize {
    const s = t.r.s;
    for (s.terminals[net], 0..) |term, i| for (term.items) |item| if (touches(item, p, layer)) return i;
    // Pads that no grid point lies in are reached from the nearest one.
    const x = @round((p.x - s.origin.x) / s.grid);
    const y = @round((p.y - s.origin.y) / s.grid);
    if (x < 0 or y < 0 or x >= @as(f64, @floatFromInt(s.w)) or y >= @as(f64, @floatFromInt(s.h))) return null;
    const node: u32 = @intCast(layer * s.area + @as(u32, @intFromFloat(y)) * s.w + @as(u32, @intFromFloat(x)));
    if (s.point(node).sub(p).len() > 1e-5) return null;
    for (s.terminals[net], 0..) |term, i| if (std.mem.indexOfScalar(u32, term.nodes, node) != null) return i;
    return null;
}
/// From where a track reaches a terminal to the middle of its pad. The terminal may be more
/// than a pad, such as a pad with a short track to a via, so follow that copper.
fn leadIn(t: *Tuner, term: Space.Terminal, at: Point, layer: usize) !f64 {
    const s = t.r.s;
    const Spot = struct { at: Point, layer: usize, dist: f64 = std.math.inf(f64), pad: bool = false };
    var spots: std.ArrayList(Spot) = .empty;
    defer spots.deinit(t.a);
    try spots.append(t.a, .{ .at = at, .layer = layer, .dist = 0 });
    for (term.items) |item| for (0..s.board.layers.len) |l| if (item.layers.isSet(l)) {
        if (item.kind != .track) {
            try spots.append(t.a, .{ .at = if (item.kind == .pad) item.pos else item.shapes[0].pts[0], .layer = l, .pad = item.kind == .pad });
        } else for (item.shapes) |shape| for (shape.pts) |p| try spots.append(t.a, .{ .at = p, .layer = l });
    };
    // Any two places on the same piece are joined along it. Pieces that touch share a place,
    // as an end of one lies on the other.
    var again = true;
    while (again) {
        again = false;
        for (term.items) |item| for (spots.items) |x| {
            if (x.dist == std.math.inf(f64) or !touches(item, x.at, x.layer)) continue;
            for (spots.items) |*y| {
                if (!touches(item, y.at, y.layer)) continue;
                const d = x.dist + x.at.sub(y.at).len() + @abs(s.board.depths[x.layer] - s.board.depths[y.layer]);
                if (d < y.dist - 1e-9) {
                    y.dist = d;
                    again = true;
                }
            }
        };
    }
    var best = std.math.inf(f64);
    for (spots.items) |x| if (x.pad) {
        best = @min(best, x.dist);
    };
    return if (best < std.math.inf(f64)) best else 0;
}
fn touches(item: @import("Board.zig").Item, p: Point, layer: usize) bool {
    if (!item.layers.isSet(layer)) return false;
    for (item.shapes) |shape| if (shape.distance(p).d < 1e-5) return true;
    return false;
}

/// Where a track goes back over itself, as it can at the end of a pair's run, leaves out the
/// detour. Returns how much shorter that makes the way.
fn unfold(p: *Path) f64 {
    const tiny = 0.005;
    var saved: f64 = 0;
    var i: usize = 0;
    // The two directions can be a hair apart, with a tiny piece between them.
    while (i < p.way.items.len) {
        const x = p.way.items[i];
        const len = x.pts[1].sub(x.pts[0]).len();
        const before = if (i > 0) &p.way.items[i - 1] else null;
        if (x.layer == null or len > tiny or before == null or before.?.layer != x.layer or @abs(before.?.half - x.half) > 1e-6 or
            before.?.pts[1].sub(x.pts[0]).len() > 1e-5)
        {
            i += 1;
            continue;
        }
        const old = before.?.pts[1].sub(before.?.pts[0]).len();
        before.?.pts[1] = x.pts[1];
        saved += old + len - x.pts[1].sub(before.?.pts[0]).len();
        _ = p.way.orderedRemove(i);
        p.changed = true;
    }
    i = 0;
    while (i + 1 < p.way.items.len) {
        const x = p.way.items[i];
        const y = p.way.items[i + 1];
        const u = x.pts[1].sub(x.pts[0]);
        const v = y.pts[1].sub(y.pts[0]);
        const back = x.layer != null and y.layer != null and x.layer.? == y.layer.? and @abs(x.half - y.half) < 1e-6 and
            x.pts[1].sub(y.pts[0]).len() < 1e-5 and @abs(u.x * v.y - u.y * v.x) < tiny * @max(u.len(), v.len()) and u.x * v.x + u.y * v.y < 0;
        const branch = for (p.rest.items) |o| {
            if ((Shape{ .pts = &o.pts }).distance(x.pts[1]).d < 1e-6) break true;
        } else false;
        if (!back or branch) {
            i += 1;
            continue;
        }
        const now = y.pts[1].sub(x.pts[0]).len();
        saved += u.len() + v.len() - now;
        p.changed = true;
        p.way.items[i].pts[1] = y.pts[1];
        _ = p.way.orderedRemove(i + 1);
        if (now < 1e-6) _ = p.way.orderedRemove(i);
        i -|= 1;
    }
    return saved;
}

/// Where a net comes back to its own copper, the signal takes the short way. Cuts out the
/// loop before that. Returns how much shorter that makes the way.
fn skipDetours(t: *Tuner, p: *Path) !f64 {
    // Round a corner, tracks always touch.
    const least = 0.3;
    var saved: f64 = 0;
    if (p.rest.items.len > 0) return 0;
    var i: usize = 0;
    next: while (i < p.way.items.len) : (i += 1) {
        const x = p.way.items[i];
        var between_them: f64 = 0;
        var best: struct { gain: f64 = least, j: usize = 0, at: [2]Point = undefined } = .{};
        for (p.way.items[i + 1 ..], i + 1..) |y, j| {
            const layer = x.layer orelse y.layer orelse break;
            if (y.layer == null or y.layer.? == layer) {
                const at = closest(x.pts, y.pts);
                const d = at[0].sub(at[1]).len();
                const gain = x.pts[1].sub(at[0]).len() + between_them + at[1].sub(y.pts[0]).len() - d;
                if (d < x.half + y.half - 1e-3 and gain > best.gain) best = .{ .gain = gain, .j = j, .at = at };
            }
            // Past a via the layer changes.
            if (y.layer == null or y.layer.? != layer) break;
            between_them += y.pts[1].sub(y.pts[0]).len();
        }
        if (best.j == 0) continue :next;
        const y = p.way.items[best.j];
        const thin = if (x.layer == null or (y.layer != null and y.half < x.half)) y else x;
        var link = thin;
        link.pts = best.at;
        var new: std.ArrayList(Stroke) = .empty;
        var first = x;
        first.pts[1] = best.at[0];
        var last = y;
        last.pts[0] = best.at[1];
        for ([_]Stroke{ first, link, last }) |o| {
            if (o.layer == null or o.pts[0].sub(o.pts[1]).len() > 1e-6) try new.append(t.a, o);
        }
        try p.way.replaceRange(t.a, i, best.j - i + 1, new.items);
        saved += best.gain;
        p.changed = true;
    }
    return saved;
}
/// The points of two straight lines that are closest to each other.
fn closest(a: [2]Point, b: [2]Point) [2]Point {
    const u = a[1].sub(a[0]);
    const v = b[1].sub(b[0]);
    const w = b[0].sub(a[0]);
    const cross = u.x * v.y - u.y * v.x;
    if (@abs(cross) > 1e-12) {
        const f = (w.x * v.y - w.y * v.x) / cross;
        const g = (w.x * u.y - w.y * u.x) / cross;
        if (f >= 0 and f <= 1 and g >= 0 and g <= 1) {
            const at: Point = .{ .x = a[0].x + f * u.x, .y = a[0].y + f * u.y };
            return .{ at, at };
        }
    }
    const on = struct {
        fn f(line: [2]Point, p: Point) Point {
            const d = line[1].sub(line[0]);
            const len2 = d.x * d.x + d.y * d.y;
            if (len2 == 0) return line[0];
            const k = std.math.clamp(((p.x - line[0].x) * d.x + (p.y - line[0].y) * d.y) / len2, 0, 1);
            return .{ .x = line[0].x + k * d.x, .y = line[0].y + k * d.y };
        }
    }.f;
    var best: [2]Point = .{ a[0], on(b, a[0]) };
    for ([_][2]Point{ .{ a[1], on(b, a[1]) }, .{ on(a, b[0]), b[0] }, .{ on(a, b[1]), b[1] } }) |c| {
        if (c[0].sub(c[1]).len() < best[0].sub(best[1]).len()) best = c;
    }
    return best;
}

/// Adds bumps to the way until it is `need` longer.
fn lengthen(t: *Tuner, net: u16, p: *Path, need: f64) !void {
    const r = t.r;
    const w = &r.workers[0];
    const mate = r.s.mate[net];
    r.freeOne(net);
    if (mate != 0) try w.keepClearOf(mate);
    defer w.forget();
    var left = need;
    // Few high bumps are better than many low ones, but take what there is.
    for ([_]f64{ 1, 0.7, 0.45, 0.25, 0.12 }) |share| {
        var i: usize = 0;
        while (i < p.way.items.len and left > 1e-4) {
            const added = try t.bump(net, p, i, @max(share * t.r.s.config.bump_mm, 0.02), left);
            left -= added.length;
            i = added.next;
        }
    }
    p.length += need - left;
    p.lengthened = true;
    var tuned: std.ArrayList(Stroke) = .empty;
    try tuned.appendSlice(t.a, p.way.items);
    try tuned.appendSlice(t.a, p.rest.items);
    r.nets[net].tuned = tuned.items;
    try r.occupyOne(net);
}

/// Extra length of a bump with slanted sides, per mm of height.
const slant = 2 * (std.math.sqrt2 - 1);

const Added = struct { length: f64, next: usize };

/// Tries to put one bump, at most `height` high, on stroke `i`. Returns the length it adds
/// and which stroke to go on with.
fn bump(t: *Tuner, net: u16, p: *Path, i: usize, height: f64, need: f64) !Added {
    const s = t.r.s;
    const stroke = p.way.items[i];
    const none: Added = .{ .length = 0, .next = i + 1 };
    if (stroke.layer == null) return none;
    const from = stroke.pts[0];
    const total = stroke.pts[1].sub(from).len();
    if (total < 0.3) return none;
    const u: Point = .{ .x = (stroke.pts[1].x - from.x) / total, .y = (stroke.pts[1].y - from.y) / total };
    const width = 2 * stroke.half;
    const class = s.board.classOf(net);
    // The sides of a bump, and two bumps, stay three widths apart so that they don't couple.
    const pitch = width + @max(3 * width, class.clearance);
    const cut = @max(width, 0.1);
    const cut_loss = 4 * (2 - std.math.sqrt2) * cut;
    // Small bumps have slanted sides. Higher ones go straight up, with the corners cut.
    const upright = height >= 3 * cut and need > 2 * 2 * cut - cut_loss;
    const h = if (upright) @min(height, (need + cut_loss) / 2) else @min(height, need / slant);
    const gain = if (upright) 2 * h - cut_loss else slant * h;
    if (gain <= 1e-5) return none;
    const span = if (upright) pitch + 2 * cut else 2 * h + pitch;
    const margin = @max(width + class.clearance, cut);
    var at = margin;
    while (at + span + margin <= total) : (at += 0.1) for ([_]f64{ 1, -1 }) |side| {
        const v: Point = .{ .x = -u.y * side, .y = u.x * side };
        const upright_shape = [_][2]f64{ .{ 0, 0 }, .{ cut, cut }, .{ cut, h - cut }, .{ 2 * cut, h }, .{ span - 2 * cut, h }, .{ span - cut, h - cut }, .{ span - cut, cut }, .{ span, 0 } };
        const slanted_shape = [_][2]f64{ .{ 0, 0 }, .{ h, h }, .{ span - h, h }, .{ span, 0 } };
        const shape: []const [2]f64 = if (upright) &upright_shape else &slanted_shape;
        var pts: [10]Point = undefined;
        for (shape, 1..) |q, k| pts[k] = .{ .x = from.x + u.x * (at + q[0]) + v.x * q[1], .y = from.y + u.y * (at + q[0]) + v.y * q[1] };
        const n = shape.len + 2;
        for (pts[1 .. n - 2], pts[2 .. n - 1]) |x, y| {
            if (!t.hasRoom(net, p, i, x, y, stroke)) break;
        } else {
            pts[0] = from;
            pts[n - 1] = stroke.pts[1];
            var new: [9]Stroke = undefined;
            for (new[0 .. n - 1], pts[0 .. n - 1], pts[1..n]) |*o, x, y| {
                o.* = stroke;
                o.pts = .{ x, y };
            }
            // The next bump goes on what is left, a gap further on.
            try p.way.replaceRange(t.a, i, 1, new[0 .. n - 1]);
            return .{ .length = gain, .next = i + n - 2 };
        }
    };
    return none;
}

/// Is there room for a track from `x` to `y`? Every grid point next to it must be free for
/// that width, and it must not come close to the rest of its own net.
fn hasRoom(t: *Tuner, net: u16, p: *Path, own: usize, x: Point, y: Point, like: Stroke) bool {
    const r = t.r;
    const s = r.s;
    const kind = for ([_]Space.Size{ .full, .mid, .narrow }) |size| {
        const k = s.trackKind(net, size);
        if (@abs(s.kinds[k].r - like.half) < 1e-6) break k;
    } else return false;
    const layer = like.layer.?;
    const len = y.sub(x).len();
    const steps: usize = @intFromFloat(@ceil(len / s.grid * 4));
    for (0..steps + 1) |i| {
        const f = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(@max(1, steps)));
        const gx = (x.x + (y.x - x.x) * f - s.origin.x) / s.grid;
        const gy = (x.y + (y.y - x.y) * f - s.origin.y) / s.grid;
        if (gx < 1 or gy < 1 or gx > @as(f64, @floatFromInt(s.w - 2)) or gy > @as(f64, @floatFromInt(s.h - 2))) return false;
        for ([_]f64{ @floor(gx + 1e-6), @ceil(gx - 1e-6) }) |cx| for ([_]f64{ @floor(gy + 1e-6), @ceil(gy - 1e-6) }) |cy| {
            const node = layer * s.area + @as(u32, @intFromFloat(cy)) * s.w + @as(u32, @intFromFloat(cx));
            const o = s.own[kind][node];
            if (o != 0 and o != net) return false;
            // The other net of a pair runs close by. Its distance is measured below.
            if (r.users[kind][node] > @intFromBool(r.workers[0].avoid[kind][node])) return false;
        };
    }
    const line = [2]Point{ x, y };
    const clear = like.half + s.board.classOf(net).clearance - 1e-6;
    for (r.workers[0].strokes.items) |*o| if (s.mate[net] != 0 and (o.layer == null or o.layer.? == layer) and geom.between(line, o.pts) < o.half + clear) return false;
    for ([_][]const Stroke{ p.way.items, p.rest.items }, 0..) |list, k| for (list, 0..) |*o, i| {
        if (k == 0 and i == own) continue;
        if ((o.layer == null or o.layer.? == layer) and geom.between(line, o.pts) < o.half + clear) return false;
    };
    for (s.terminals[net]) |term| for (term.items) |item| {
        if (!item.layers.isSet(layer)) continue;
        for (item.shapes) |shape| for (0..steps + 1) |i| {
            const f = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(@max(1, steps)));
            if (shape.distance(.{ .x = x.x + (y.x - x.x) * f, .y = x.y + (y.y - x.y) * f }).d < clear) return false;
        };
    };
    return true;
}
