//! Makes tracks longer until the ones that belong together have the same length. This is the
//! last step: the paths stay as they are, apart from bumps where there is room for them. Only nets
//! that still have the wrong length are routed anew.
const std = @import("std");
const geom = @import("geom.zig");
const Config = @import("Config.zig");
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
    /// To get ps from the lengths here. 0 if nets are matched by length.
    ps_per_mm: f64 = 0,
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
/// Nets that `fit` routed anew, so that their paths are out of date.
changed: std.AutoHashMapUnmanaged(u16, void) = .empty,
/// Between which terminals the path of a net was measured.
measured: std.AutoHashMapUnmanaged(u16, [2]usize) = .empty,

pub fn run(r: *Router, a: std.mem.Allocator) !Report {
    var t: Tuner = .{ .r = r, .a = a };
    const s = r.s;
    t.report.ps_per_mm = s.ps_per_mm;
    const skew = pairSkew(s);
    if (skew > 0) for (r.nets) |n| if (n.unit.len == 2) {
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
        try t.match(group.items, .{
            .within = if (m.within_ps) |ps| ps / s.ps_per_mm else m.within_mm,
            .longer = m.longer_mm,
            .exact = if (m.target_ps) |ps| ps / s.ps_per_mm else m.length_mm,
            .offsets = m.offsets,
        });
    }
    try t.fit();
    // Pairs come last, as they have to match more closely than groups.
    if (skew > 0) for (r.nets) |n| if (n.unit.len == 2) {
        const legs = try r.workers[0].legs(a, n.unit);
        if (legs.len < 2) {
            for (n.unit) |net| if (t.changed.contains(net)) if (t.measured.get(net)) |ends| {
                _ = t.paths.remove(net);
                try t.trace(net, ends[0], ends[1]);
            };
            try t.match(n.unit, .{ .within = skew });
            continue;
        }
        // Between chips each stretch has to match, not just the sum.
        for (legs) |leg| {
            for (n.unit, 0..) |net, i| {
                _ = t.paths.remove(net);
                try t.trace(net, leg[0].terms[i], leg[1].terms[i]);
                if (!t.paths.contains(net) and std.mem.indexOfScalar(u16, t.unmeasured.items, net) == null) try t.unmeasured.append(a, net);
            }
            try t.match(n.unit, .{ .within = skew });
        }
    };
    t.report.misses = t.misses.items;
    t.report.unmeasured = t.unmeasured.items;
    return t.report;
}

fn pairSkew(s: *const Space) f64 {
    return if (s.config.pair_skew_ps) |ps| ps / s.ps_per_mm else s.config.pair_skew_mm;
}
fn offsetOf(t: *Tuner, goal: Goal, net: u16) f64 {
    return for (goal.offsets) |o| {
        if (std.mem.eql(u8, o.net, t.r.s.board.nets[net].name)) break o.ps / t.r.s.ps_per_mm;
    } else 0;
}
/// What the way inside the package adds at this end. If pads are joined, that of the longest.
fn dieOf(t: *Tuner, term: *const Space.Terminal) f64 {
    const s = t.r.s;
    var most: f64 = 0;
    for (term.items) |x| if (x.kind == .pad) {
        const ps = for (s.config.pad_delays) |d| {
            if (x.isPad(d.pad)) break d.ps;
        } else x.die_ps;
        most = @max(most, if (s.ps_per_mm > 0) ps / s.ps_per_mm else x.die_mm);
    };
    return most;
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
const Goal = struct { within: f64, longer: ?f64 = null, exact: ?f64 = null, offsets: []const Config.Offset = &.{} };
fn match(t: *Tuner, nets: []const u16, goal: Goal) !void {
    const within = goal.within;
    const longer = goal.longer;
    const exact = goal.exact;
    var target: f64 = 0;
    var count: usize = 0;
    for (nets) |net| if (t.paths.get(net)) |p| {
        target = @max(target, p.length - t.offsetOf(goal, net));
        count += 1;
    };
    if (count < @as(usize, if (exact == null) 2 else 1)) return;
    target = exact orelse target + (longer orelse 0);
    const group = nets.len > 2 or longer != null or exact != null;
    const alone = !group;
    var worst: Report.Miss = .{ .net = 0, .short_by = 0 };
    const common = target;
    for (nets, 0..) |net, i| {
        const p = t.paths.getPtr(net) orelse continue;
        target = common + t.offsetOf(goal, net);
        const mate = t.r.s.mate[net];
        const both = !alone and pairSkew(t.r.s) > 0 and mate != 0 and t.paths.contains(mate) and std.mem.indexOfScalar(u16, nets, mate) != null;
        if (both) {
            if (std.mem.indexOfScalar(u16, nets[0..i], mate) == null) try t.matchPair(.{ net, mate }, target, within);
        } else if (p.changed or target - p.length > within) try t.lengthen(net, p, @max(0, target - p.length));
        const short = target - p.length;
        if (group) {
            t.report.compared += 1;
            if (t.measured.get(net)) |ends| try t.aims.append(t.a, .{ .net = net, .ends = ends, .target = target, .within = within, .length = p.length });
            if (@abs(short) <= within + 1e-6) t.report.matched += 1 else try t.misses.append(t.a, .{ .net = net, .short_by = short });
        } else if (short > worst.short_by) worst = .{ .net = net, .short_by = short };
    }
    if (group) return;
    t.report.compared += 1;
    if (worst.short_by <= within + 1e-6) t.report.matched += 1 else try t.misses.append(t.a, worst);
}

/// Nets that `fit` takes out in one try.
const most_at_once = 6;
/// A millimetre of a pair that isn't side by side is as bad as this much wrong length.
const split_price = 0.05;
/// How much worse the lengths may get in a step back, in all.
const most_worse = 1.5;
/// A net or a pair that `fit` can route anew. One without a target only has to stay connected.
const Unit = struct {
    nets: []const u16,
    aimed: bool = false,
    ends: [2][2]usize = undefined,
    target: f64 = 0,
    within: f64 = 0,
    length: [2]f64 = @splat(0),
    skew: f64 = 0,
    /// How much of a pair, per net, doesn't run side by side.
    split: f64 = 0,
    /// How much of a pair ran side by side before anything was changed.
    beside: f64 = 0,

    /// What to bring down: wrong lengths, and as a tie-break pairs that don't stay together.
    fn cost(x: Unit) f64 {
        return x.miss() + split_price * x.split;
    }
    fn measureSplit(x: *Unit, r: *Router) void {
        if (x.nets.len < 2) return;
        x.split = 0;
        for (x.nets) |net| {
            const n = r.nets[net];
            const c = r.netCost(net, n.links.items, n.wires, n.tuned);
            x.split += @max(0, c.length - c.wire) / 2;
        }
    }
    fn miss(x: Unit) f64 {
        if (!x.aimed) return 0;
        var sum: f64 = 0;
        for (x.length[0..x.nets.len]) |l| sum += @max(0, @abs(x.target - l) - x.within);
        if (x.nets.len == 1) return sum;
        return sum / 2 + @max(0, @abs(x.length[0] - x.length[1]) - x.skew);
    }
    /// Does a pair run side by side for a clearly shorter stretch than at first? Many small
    /// steps apart must not add up.
    fn cameApart(x: Unit, r: *Router) bool {
        return x.nets.len == 2 and x.beside > 0 and besideOf(r, x.nets[0]) < 0.7 * x.beside;
    }
    fn besideOf(r: *Router, net: u16) f64 {
        const n = r.nets[net];
        return r.netCost(net, n.links.items, n.wires, n.tuned).wire;
    }
    fn ripUp(x: Unit, r: *Router) void {
        for (x.nets) |net| r.ripUpOne(net);
    }
};
/// All that may be routed anew.
fn unitsToFit(t: *Tuner) ![]Unit {
    const r = t.r;
    const s = r.s;
    var out: std.ArrayList(Unit) = .empty;
    next: for (r.nets) |n| {
        if (n.unit.len == 0 or !n.active or r.missingIn(n.unit[0]) > 0) continue;
        var x: Unit = .{ .nets = n.unit, .skew = pairSkew(s) };
        var found: usize = 0;
        for (n.unit, 0..) |net, i| {
            if (r.nets[net].pour != null or s.orders[net].stops.len > 0) continue :next;
            for (t.aims.items) |aim| if (aim.net == net) {
                found += 1;
                x.ends[i] = aim.ends;
                x.length[i] = aim.length;
                x.target = aim.target;
                x.within = aim.within;
            };
        }
        // With several legs to match, one would suffer for the other.
        if (found > n.unit.len) continue;
        if (found > 0) {
            if (found < n.unit.len) continue;
            for (n.unit) |net| if (!for (t.aims.items) |aim| {
                if (aim.net == net) break true;
            } else false) continue :next;
            x.aimed = true;
        }
        x.measureSplit(r);
        if (n.unit.len == 2) x.beside = Unit.besideOf(r, n.unit[0]);
        try out.append(t.a, x);
    }
    return out.items;
}
/// Routes nets anew that bumps alone don't give the right length, together with others that are
/// in their way. Changes stay if the lengths are better in all and nothing opens.
fn fit(t: *Tuner) !void {
    const r = t.r;
    const s = r.s;
    const w = &r.workers[0];
    if (s.config.fit_share == 0) return;
    if (r.stop) |stop| if (stop.fitting()) return;
    const units = try t.unitsToFit();
    var wrong: std.ArrayList(usize) = .empty;
    var total: f64 = 0;
    var first: f64 = 0;
    var aimed_at: usize = 0;
    for (units) |x| {
        total += x.cost();
        first += x.miss();
        aimed_at += @intFromBool(x.aimed);
    }
    if (first == 0) return;
    const a = t.a;
    // Pairs still need what was measured before.
    const paths = t.paths;
    const measured = t.measured;
    var temp: std.heap.ArenaAllocator = .init(r.gpa);
    defer temp.deinit();
    t.a = temp.allocator();
    defer {
        t.a = a;
        t.paths = paths;
        t.measured = measured;
    }
    var changed: std.AutoHashMapUnmanaged(u16, void) = .empty;
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    r.strict = true;
    r.hasty = true;
    // A step back now and then finds better places in the end, so remember the best so far.
    var least = total;
    var best: std.heap.ArenaAllocator = .init(r.gpa);
    defer best.deinit();
    var best_units: []const Unit = &.{};
    var best_ways: []Saved = &.{};
    var tries: u32 = 0;
    var idle: usize = 0;
    while (idle < 20 * aimed_at) : (tries += 1) {
        if (r.stop) |stop| if (stop.fitting()) break;
        if (tries % 50 == 49) try r.tidy();
        idle += 1;
        t.paths = .empty;
        t.measured = .empty;
        _ = temp.reset(.retain_capacity);

        wrong.clearRetainingCapacity();
        for (units, 0..) |x, i| if (x.miss() > 0 or (x.aimed and x.split > 5)) try wrong.append(a, i);
        if (wrong.items.len == 0) break;
        var some: [most_at_once]usize = undefined;
        some[0] = wrong.items[random.uintLessThan(usize, wrong.items.len)];
        var olds: [most_at_once]Saved = undefined;
        const main = units[some[0]];
        olds[0] = try .of(t.a, r, main.nets);
        main.ripUp(r);
        var count: usize = 1;
        const plan: ?Plan = if (random.uintLessThan(u32, 5) > 0) t.planFor(random, main) else null;
        // Either whatever is in the way, or some others at random.
        const found = if (random.boolean()) try t.blockers(w, random, main, plan, units, some[0], some[1..]) else some: {
            const more = random.uintLessThan(usize, most_at_once - 1);
            var n: usize = 0;
            for (0..20) |_| {
                if (n == more) break;
                const i = random.uintLessThan(usize, units.len);
                if (!units[i].aimed or std.mem.indexOfScalar(usize, some[0 .. n + 1], i) != null or !r.nets[units[i].nets[0]].box.overlaps(r.nets[main.nets[0]].box)) continue;
                n += 1;
                some[n] = i;
            }
            break :some n;
        };
        if (found) |n| {
            for (some[1..][0..n], olds[1..][0..n]) |i, *o| {
                o.* = try .of(t.a, r, units[i].nets);
                units[i].ripUp(r);
            }
            count += n;
        }
        const mine = some[0..count];
        // The one with the wrong length goes first, the others in any order.
        var left = count - 1;
        while (left > 1) : (left -= 1) {
            const k = 1 + random.uintLessThan(usize, left);
            std.mem.swap(usize, &some[left], &some[k]);
            std.mem.swap(Saved, &olds[left], &olds[k]);
        }
        var before: f64 = 0;
        for (mine) |i| before += units[i].cost();
        const slack = if (random.uintLessThan(u32, 4) == 0) most_worse * random.float(f64) else -1e-3;
        var after: f64 = 0;
        var news: [most_at_once]Unit = undefined;
        const ok = found != null and for (mine, olds[0..count], news[0..count], 0..) |i, o, *new, k| {
            new.* = units[i];
            if (!try t.aimed(w, random, new, o, if (k == 0) plan else null)) break false;
            after += new.cost();
            if (after > before + slack) break false;
        } else true;
        if (!ok) {
            for (mine) |i| units[i].ripUp(r);
            for (olds[0..count]) |o| try o.putBack(r);
            continue;
        }
        if (after >= before and total <= least and best_ways.len == 0) {
            // These are the best so far, apart from the ones that were just changed.
            _ = best.reset(.retain_capacity);
            best_units = try best.allocator().dupe(Unit, units);
            best_ways = try best.allocator().alloc(Saved, units.len);
            for (units, best_ways, 0..) |x, *o, i| o.* = if (std.mem.indexOfScalar(usize, mine, i)) |k| try olds[k].copy(best.allocator()) else try .of(best.allocator(), r, x.nets);
        }
        for (mine, news[0..count]) |i, new| {
            units[i] = new;
            for (new.nets) |net| {
                try changed.put(a, net, {});
                const n = &r.nets[net];
                if (n.tuned) |x| n.tuned = try a.dupe(Stroke, x);
            }
        }
        total = 0;
        for (units) |x| total += x.cost();
        if (total < least - 1e-3) {
            least = total;
            best_ways = &.{};
            idle = 0;
        }
    }
    if (best_ways.len > 0) {
        for (units) |x| x.ripUp(r);
        for (best_ways) |o| try o.putBack(r);
        @memcpy(units, best_units);
        total = least;
    }
    try r.tidy();
    var last: f64 = 0;
    for (units) |x| last += x.miss();
    if (s.config.progress) std.debug.print("  lengths: {d} tries, {d:.1} mm wrong in all instead of {d:.1}\n", .{ tries, last, first });

    for (units) |x| if (x.aimed) for (x.nets, x.length[0..x.nets.len]) |net, length| {
        const k = for (t.misses.items, 0..) |m, k| {
            if (m.net == net) break k;
        } else null;
        if (k) |i| {
            _ = t.misses.orderedRemove(i);
        } else t.report.matched -= 1;
        if (@abs(x.target - length) <= x.within + 1e-6) t.report.matched += 1 else try t.misses.append(a, .{ .net = net, .short_by = x.target - length });
    };
    t.changed = changed;
}
const Saved = struct {
    const One = struct { links: []const Router.Link, wires: @FieldType(Router.Net, "wires"), tuned: ?[]const Stroke };
    nets: []const u16,
    old: [2]One = undefined,
    apart: f64,
    length: f64 = 0,

    fn of(a: std.mem.Allocator, r: *Router, nets: []const u16) !Saved {
        var out: Saved = .{ .nets = nets, .apart = r.apartOf(nets[0]) };
        for (nets, out.old[0..nets.len]) |net, *o| {
            const n = r.nets[net];
            o.* = .{ .links = try Router.copyLinks(a, n.links.items), .wires = try Router.copyWires(a, n.wires), .tuned = n.tuned };
            const c = r.netCost(net, n.links.items, n.wires, n.tuned);
            out.length += c.length;
        }
        return out;
    }
    fn copy(x: Saved, a: std.mem.Allocator) !Saved {
        var out = x;
        for (out.old[0..x.nets.len]) |*o| {
            o.links = try Router.copyLinks(a, o.links);
            o.wires = try Router.copyWires(a, o.wires);
        }
        return out;
    }
    fn putBack(x: Saved, r: *Router) !void {
        for (x.nets, x.old[0..x.nets.len]) |net, o| {
            const n = &r.nets[net];
            n.links = .fromOwnedSlice(try Router.copyLinks(r.workers[0].arena.allocator(), o.links));
            n.wires = try Router.copyWires(r.workers[0].arena.allocator(), o.wires);
            n.tuned = o.tuned;
            n.routed = true;
            try r.occupyOne(net);
        }
    }
};
/// How to make a way longer: a net goes past `node`, and a pair round a circle at `at`.
const Plan = struct { node: u32, at: Point, radius: f64 };
/// A random plan that gives the net about the length it needs. Null if it needs none.
fn planFor(t: *Tuner, random: std.Random, x: Unit) ?Plan {
    if (!x.aimed) return null;
    // Many places are taken.
    for (0..12) |_| if (t.planOnce(random, x)) |p| return p;
    return null;
}
fn planOnce(t: *Tuner, random: std.Random, x: Unit) ?Plan {
    const r = t.r;
    const s = r.s;
    const terms = s.terminals[x.nets[0]];
    const ends = [2]Point{ r.middle(terms[x.ends[0][0]].nodes), r.middle(terms[x.ends[0][1]].nodes) };
    const along = ends[1].sub(ends[0]);
    const direct = along.len();
    const f = 0.1 + 0.8 * random.float(f64);
    // Vias and packages leave less for the tracks.
    const sum = (x.target - t.dieOf(&terms[x.ends[0][0]]) - t.dieOf(&terms[x.ends[0][1]])) * (0.7 + 0.3 * random.float(f64));
    if (sum <= direct or direct < 1e-6) return null;
    var off: [2]f64 = .{ 0, sum };
    for (0..20) |_| {
        const m = (off[0] + off[1]) / 2;
        const way = std.math.hypot(f * direct, m) + std.math.hypot((1 - f) * direct, m);
        if (way < sum) off[0] = m else off[1] = m;
    }
    const on: Point = .{ .x = ends[0].x + along.x * f, .y = ends[0].y + along.y * f };
    const h = if (random.boolean()) off[0] else -off[0];
    const p: Point = .{ .x = on.x - along.y / direct * h, .y = on.y + along.x / direct * h };
    const gx = @round((p.x - s.origin.x) / s.grid);
    const gy = @round((p.y - s.origin.y) / s.grid);
    if (gx < 1 or gy < 1 or gx > @as(f64, @floatFromInt(s.w - 2)) or gy > @as(f64, @floatFromInt(s.h - 2))) return null;
    const layer = random.uintLessThan(u32, @intCast(s.routable.len));
    const node = layer * s.area + @as(u32, @intFromFloat(gy)) * s.w + @as(u32, @intFromFloat(gx));
    if (x.nets.len == 1) {
        const o = s.own[s.trackKind(x.nets[0], .full)][node];
        if (!s.belongsOn(x.nets[0], layer) or (o != 0 and o != x.nets[0])) return null;
    }
    return .{ .node = node, .at = on, .radius = off[0] };
}
/// Routes a net or pair, longer by way of the plan if there is one.
fn routeBy(t: *Tuner, w: *Router.Worker, x: Unit, plan: ?Plan) !void {
    const r = t.r;
    x.ripUp(r);
    w.detour = null;
    defer w.detour = null;
    const p = plan orelse return w.routeUnit(x.nets[0]);
    if (x.nets.len == 1) {
        w.detour = .{ .from = @intCast(x.ends[0][0]), .to = @intCast(x.ends[0][1]), .past = p.node };
        return w.routeUnit(x.nets[0]);
    }
    const kind = r.s.pair_kind[r.s.board.nets[x.nets[0]].class];
    const was = r.strict;
    r.strict = true;
    defer r.strict = was;
    try r.block(kind, p.at, p.radius, true);
    defer r.block(kind, p.at, p.radius, false) catch unreachable;
    try w.routeUnit(x.nets[0]);
}
/// Finds what a net would run into on its best way through. Returns how many, or null if they
/// are too many.
fn blockers(t: *Tuner, w: *Router.Worker, random: std.Random, x: Unit, plan: ?Plan, units: []const Unit, own: usize, out: []usize) !?usize {
    const r = t.r;
    const s = r.s;
    r.strict = false;
    r.quick = true;
    const price = r.clash_cost;
    r.clash_cost = 8 * std.math.pow(f32, 8, random.float(f32));
    defer {
        r.strict = true;
        r.quick = false;
        r.clash_cost = price;
        x.ripUp(r);
    }
    try t.routeBy(w, x, if (x.nets.len == 1) plan else null);
    var ways: [2]std.ArrayList(Stroke) = @splat(.empty);
    defer for (&ways) |*o| o.deinit(r.gpa);
    for (x.nets, ways[0..x.nets.len]) |net, *o| try r.strokesOf(net, o);
    var other: std.ArrayList(Stroke) = .empty;
    defer other.deinit(r.gpa);
    var n: usize = 0;
    for (units, 0..) |u, i| {
        if (i == own) continue;
        const hit = search: for (u.nets) |net| {
            const clearance = @max(s.board.classOf(net).clearance, s.board.classOf(x.nets[0]).clearance);
            try r.strokesOf(net, &other);
            for (ways[0..x.nets.len]) |list| for (list.items) |p| for (other.items) |q| {
                if (p.layer != null and q.layer != null and p.layer.? != q.layer.?) continue;
                if (geom.between(p.pts, q.pts) < p.half + q.half + clearance - 1e-6) break :search true;
            };
        } else false;
        if (!hit) continue;
        if (n == out.len) return null;
        out[n] = i;
        n += 1;
    }
    return n;
}
/// Routes a net or pair with about the right length and adds bumps. Says whether there is a way.
fn aimed(t: *Tuner, w: *Router.Worker, random: std.Random, x: *Unit, old: Saved, plan: ?Plan) !bool {
    const r = t.r;
    if (!x.aimed) {
        w.together = x.beside > 0;
        defer w.together = false;
        try t.routeBy(w, x.*, null);
        if (r.missingIn(x.nets[0]) > 0 or x.cameApart(r)) return false;
        for (x.nets) |net| try r.occupyOne(net);
        x.measureSplit(r);
        // It may give way, but not go astray.
        var length: f64 = 0;
        for (x.nets) |net| {
            const n = r.nets[net];
            length += r.netCost(net, n.links.items, n.wires, n.tuned).length;
        }
        return length <= 1.2 * old.length + 2 and r.apartOf(x.nets[0]) <= @max(old.apart, 1);
    }
    var best: ?Unit = null;
    var kept: Saved = undefined;
    // Such a way would be turned down for having come apart.
    w.together = x.beside > 0;
    defer w.together = false;
    // The direct way comes first for a net that was too long, and last for the others.
    const direct_at: usize = if (@max(x.length[0], x.length[1]) > x.target + x.within) 0 else 3;
    for (0..4) |try_nr| {
        const how = if (try_nr == direct_at) null else (if (try_nr < 2) plan else null) orelse t.planFor(random, x.*);
        if (try_nr != direct_at and how == null) continue;
        r.quick = how != null;
        defer r.quick = false;
        try t.routeBy(w, x.*, how);
        if (r.missingIn(x.nets[0]) > 0 or x.cameApart(r)) {
            if (how == null and direct_at == 0) return false;
            continue;
        }
        for (x.nets) |net| try r.occupyOne(net);
        var shortest = std.math.inf(f64);
        const measured = for (x.nets, x.ends[0..x.nets.len]) |net, ends| {
            _ = t.paths.remove(net);
            try t.trace(net, ends[0], ends[1]);
            shortest = @min(shortest, (t.paths.get(net) orelse break false).length);
        } else true;
        if (!measured) continue;
        if (x.nets.len == 2) {
            try t.matchPair(x.nets[0..2].*, x.target, x.within);
        } else {
            const p = t.paths.getPtr(x.nets[0]).?;
            if (p.changed or p.length < x.target) try t.lengthen(x.nets[0], p, @max(0, x.target - p.length));
        }
        for (x.nets, x.length[0..x.nets.len]) |net, *l| l.* = t.paths.get(net).?.length;
        x.measureSplit(r);
        if (best == null or x.cost() < best.?.cost()) {
            best = x.*;
            kept = try .of(t.a, r, x.nets);
        }
        if (x.miss() == 0 and x.split < 2) return true;
        // Too long even by the shortest way.
        if (how == null and direct_at == 0 and shortest > x.target) return true;
    }
    x.ripUp(r);
    x.* = best orelse return false;
    try kept.putBack(r);
    return true;
}

/// Brings the two nets of a pair closer to the length of their group, but only as far as both
/// can follow: it matters more that they match each other.
fn matchPair(t: *Tuner, nets: [2]u16, target: f64, within: f64) !void {
    const skew = pairSkew(t.r.s);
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
                // A via reaches further than the track.
                if (off < 1e-5 or off >= (if (y.layer == null) @max(x.half, y.half) else x.half) - 1e-6) continue;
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
        try edges.append(a, .{ .a = ends[0], .b = ends[1], .length = x.pts[1].sub(x.pts[0]).len() * s.pace[layer], .piece = i });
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
            if (last) |l| try edges.append(a, .{ .a = terms.len + l, .b = terms.len + k, .length = @abs(depths[layer] - depths[places.items[l].layer]) * s.via_pace, .piece = i });
            last = k;
        }
    };
    const ends_on = try a.alloc(?usize, places.items.len);
    const reached = try a.alloc(bool, terms.len);
    @memset(reached, false);
    for (places.items, ends_on) |q, *term| {
        term.* = t.terminalAt(net, q.at, q.layer);
        if (term.*) |i| reached[i] = true;
    }
    for (places.items, ends_on, terms.len..) |q, on, k| {
        // How far the copper of what ends here reaches.
        var reach: f64 = 0;
        if (loose) for (pieces.items) |x| if (x.layer == null or x.layer.? == q.layer) for (x.pts) |p| {
            if (q.at.sub(p).len() < near) reach = @max(reach, x.half);
        };
        const term = on orelse t.terminalNear(net, q.at, q.layer, reach) orelse continue;
        // Where a track does end on the pad, stopping short of it would cut off that end.
        if (on == null and reached[term]) continue;
        try edges.append(a, .{ .a = term, .b = k, .length = try t.leadIn(terms[term], q.at, q.layer), .piece = null });
    }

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

    var p: Path = .{ .length = dist[to] + t.dieOf(&terms[from]) + t.dieOf(&terms[to]) };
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
    if (terms.len == 2) p.length -= t.unfold(&p) + try t.skipDetours(&p);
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
/// The nearest terminal whose copper is less than `reach` away.
fn terminalNear(t: *Tuner, net: u16, p: Point, layer: usize, reach: f64) ?usize {
    var best: ?usize = null;
    var least = reach - 1e-6;
    for (t.r.s.terminals[net], 0..) |term, i| for (term.items) |item| if (item.layers.isSet(layer)) for (item.shapes) |shape| {
        const d = shape.distance(p).d;
        if (d < least) {
            least = d;
            best = i;
        }
    };
    return best;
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
    // The track may end beside the copper, with only its edge on it. Then go straight to it.
    const outside = for (term.items) |item| {
        if (touches(item, at, layer)) break false;
    } else true;
    if (outside) {
        var least = std.math.inf(f64);
        var nearest: ?@import("Board.zig").Item = null;
        for (term.items) |item| if (item.layers.isSet(layer)) for (item.shapes) |shape| {
            const d = shape.distance(at).d;
            if (d < least) {
                least = d;
                nearest = item;
            }
        };
        if (nearest) |item| for (spots.items[1..]) |*y| {
            if (touches(item, y.at, y.layer)) y.dist = at.sub(y.at).len() * s.pace[layer] + @abs(s.board.depths[layer] - s.board.depths[y.layer]) * s.via_pace;
        };
    }
    // Any two places on the same piece are joined along it. Pieces that touch share a place,
    // as an end of one lies on the other.
    var on: std.ArrayList(u32) = .empty; // the places on each piece, one piece after the other
    defer on.deinit(t.a);
    const ends = try t.a.alloc(usize, term.items.len);
    defer t.a.free(ends);
    for (term.items, ends) |item, *end| {
        for (spots.items, 0..) |x, i| if (touches(item, x.at, x.layer)) try on.append(t.a, @intCast(i));
        end.* = on.items.len;
    }
    var again = true;
    while (again) {
        again = false;
        var start: usize = 0;
        for (ends) |end| {
            defer start = end;
            for (on.items[start..end]) |i| {
                const x = spots.items[i];
                if (x.dist == std.math.inf(f64)) continue;
                for (on.items[start..end]) |j| {
                    const y = &spots.items[j];
                    const d = x.dist + x.at.sub(y.at).len() * s.pace[x.layer] + @abs(s.board.depths[x.layer] - s.board.depths[y.layer]) * s.via_pace;
                    if (d < y.dist - 1e-9) {
                        y.dist = d;
                        again = true;
                    }
                }
            }
        }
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
fn unfold(t: *Tuner, p: *Path) f64 {
    const pace = t.r.s.pace;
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
        saved += (old + len - x.pts[1].sub(before.?.pts[0]).len()) * pace[x.layer.?];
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
        saved += (u.len() + v.len() - now) * pace[x.layer.?];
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
        saved += best.gain * t.r.s.pace[(x.layer orelse y.layer).?];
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
            const pace = if (p.way.items[i].layer) |l| t.r.s.pace[l] else 1;
            const added = try t.bump(net, p, i, @max(share * t.r.s.config.bump_mm, 0.02), left / pace);
            left -= added.length * pace;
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
    // Next to a pad on another layer there is only room for the way to a via.
    if (stroke.layer == null or !s.belongsOn(net, stroke.layer.?)) return none;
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
