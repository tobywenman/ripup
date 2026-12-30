//! Says why connections are still open: what surrounds the end that is closed in, and
//! whether parts and fixed copper alone would do that, or only other nets' new tracks.
const std = @import("std");
const geom = @import("geom.zig");
const Board = @import("Board.zig");
const Config = @import("Config.zig");
const Space = @import("Space.zig");
const Point = geom.Point;
const Item = Board.Item;
const Explain = @This();

/// How far round a net's copper to look for a way.
const margin_mm = 10;
/// Places at the edge of the space a track can get to. The ones near the start come first.
const most_places = 4000;
const most_named = 6;

pub const Cause = enum {
    /// Even without any new tracks there is no way: a matter of placement or rules.
    fixed,
    /// Other nets' new tracks close the last way.
    tracks,
    /// There is a way.
    none,
};
/// `fixed` copper was there before routing.
pub const Neighbour = struct { fixed: bool, name: []const u8, distance: f64, places: usize };
pub const Open = struct {
    net: u16,
    at: Point,
    layer: usize,
    cause: Cause,
    /// The end that is closed in, such as "U35.4", and how far a track gets from there.
    end: []const u8 = "",
    gets_mm: f64 = 0,
    neighbours: []const Neighbour = &.{},
    /// Nets whose new tracks are among them, the most common first.
    nets: []const u16 = &.{},
    /// There is a way, but not on the layers that `only_layers` leaves the net.
    limited: bool = false,
    /// A pad at that end.
    end_at: Point = .{ .x = 0, .y = 0 },
};

/// `items` is all copper of the finished board: first that of `board`, which can't change, and
/// then the new tracks.
/// Nets with a copper area are left out.
pub fn find(gpa: std.mem.Allocator, arena: std.mem.Allocator, board: *const Board, items: []const Item, config: *const Config, shift: Point) ![]const Open {
    var out: std.ArrayList(Open) = .empty;
    const mine = try arena.alloc(std.ArrayList(usize), board.nets.len);
    @memset(mine, .empty);
    for (items, 0..) |x, i| if (x.net != Board.no_net and x.net < mine.len and x.shapes.len > 0) try mine[x.net].append(arena, i);
    next: for (mine, 0..) |list, net| {
        if (list.items.len < 2) continue;
        for (config.skip_nets) |name| if (std.mem.eql(u8, name, board.nets[net].name)) continue :next;
        for (board.zones) |z| if (z.net == net) continue :next;
        var temp: std.heap.ArenaAllocator = .init(gpa);
        defer temp.deinit();
        try findNet(temp.allocator(), arena, board, items, config, shift, @intCast(net), list.items, &out);
    }
    return out.items;
}

/// `mine` are the numbers of the net's items.
pub fn findNet(a: std.mem.Allocator, arena: std.mem.Allocator, board: *const Board, items: []const Item, config: *const Config, shift: Point, net: u16, mine: []const usize, out: *std.ArrayList(Open)) !void {
    const group = try a.alloc(usize, mine.len);
    for (group, 0..) |*g, i| g.* = i;
    for (mine, 0..) |i, n| for (mine[0..n], 0..) |j, k| {
        if (group[n] == group[k] or items[i].layers.intersectWith(items[j].layers).count() == 0 or !(if (i < board.items.len and j < board.items.len) items[i].touches(items[j]) else items[i].joins(items[j]))) continue;
        const from = group[n];
        for (group) |*g| if (g.* == from) {
            g.* = group[k];
        };
    };
    // Pads per piece. Pieces without a pad are fan-out that leads nowhere.
    const pads = try a.alloc(usize, mine.len);
    @memset(pads, 0);
    for (mine, group) |i, g| pads[g] += @intFromBool(items[i].kind == .pad);
    const main = std.mem.indexOfMax(usize, pads);
    var pieces: usize = 0;
    for (pads) |n| pieces += @intFromBool(n > 0);
    if (pieces < 2) return;

    var box: geom.Box = .{};
    for (mine) |i| box = box.with(items[i].box());
    box = box.grown(margin_mm);
    // Without the other nets' new tracks, and with them.
    var spaces: [2]Space = undefined;
    var boards: [2]Board = @splat(board.*);
    var fixed: usize = 0;
    var made: usize = 0;
    defer for (spaces[0..made]) |*s| s.deinit();
    for (&spaces, &boards, 0..) |*s, *b, k| {
        var some: std.ArrayList(Item) = .empty;
        for (items, 0..) |x, i| {
            if (k == 0 and i >= board.items.len and x.net != net) continue;
            if (!box.grown(1).meets(x.box())) continue;
            try some.append(a, x);
            if (k == 0 and i < board.items.len) fixed += 1;
        }
        b.items = some.items;
        s.* = try .initWindow(a, b, config, &.{net}, box, shift);
        made += 1;
    }

    for (0..mine.len) |g| {
        if (pads[g] == 0 or g == main) continue;
        const here = try a.alloc(bool, mine.len);
        const there = try a.alloc(bool, mine.len);
        for (group, here, there) |x, *h, *t| {
            h.* = x == g;
            t.* = x != g and pads[x] > 0;
        }
        const first = for (mine, group) |i, x| {
            if (x == g and items[i].kind == .pad) break items[i];
        } else unreachable;
        var open: Open = .{ .net = net, .at = first.pos, .layer = first.layers.findFirstSet() orelse 0, .cause = .none, .end_at = first.pos };
        for (&spaces, [_]Cause{ .fixed, .tracks }) |*s, cause| {
            const from = try flood(a, s, net, items, mine, here, there);
            if (from.reached) continue;
            const back = try flood(a, s, net, items, mine, there, here);
            // The end with less room is the one to look at.
            const near = from.count <= back.count;
            const side = if (near) from else back;
            open.cause = cause;
            if (s.limits[net]) |limit| {
                s.limits[net] = null;
                defer s.limits[net] = limit;
                open.limited = (try flood(a, s, net, items, mine, here, there)).reached;
            }
            open.end = try nameEnd(arena, items, mine, if (near) here else there);
            open.gets_mm = side.far;
            open.neighbours = try neighbours(a, arena, s, net, items, mine, if (near) here else there, side.places, fixed);
            open.nets = try netsAt(a, arena, s, net, side.places, fixed);
            for (mine, if (near) here else there) |i, yes| if (yes and items[i].kind == .pad) {
                open.end_at = items[i].pos;
            };
            break;
        }
        try out.append(arena, open);
    }
}

fn nameEnd(arena: std.mem.Allocator, items: []const Item, mine: []const usize, side: []const bool) ![]const u8 {
    var count: usize = 0;
    var pad: Item = undefined;
    for (mine, side) |i, yes| if (yes and items[i].kind == .pad) {
        pad = items[i];
        count += 1;
    };
    if (count == 1) return std.fmt.allocPrint(arena, "{s}.{s}", .{ pad.part, pad.pin });
    return std.fmt.allocPrint(arena, "{s}.{s} and {d} more pads", .{ pad.part, pad.pin, count - 1 });
}

const Place = struct { node: u32, kind: usize };
const Flood = struct {
    reached: bool = false,
    /// Grid points a track can get to.
    count: usize = 0,
    /// How far from the start.
    far: f64 = 0,
    /// Where it can't go on.
    places: []const Place = &.{},
};
fn flood(a: std.mem.Allocator, s: *const Space, net: u16, items: []const Item, mine: []const usize, from: []const bool, to: []const bool) !Flood {
    const State = enum(u8) { unseen, seen, goal };
    const state = try a.alloc(State, s.area * s.board.layers.len);
    defer a.free(state);
    @memset(state, .unseen);
    var todo: std.ArrayList(u32) = .empty;
    var starts: std.ArrayList(Item) = .empty;
    var places: std.ArrayList(Place) = .empty;
    for ([_][]const bool{ to, from }, [_]State{ .goal, .seen }) |side, mark| for (mine, side) |i, yes| if (yes) {
        if (mark == .seen) try starts.append(a, items[i]);
        for (items[i].shapes) |shape| {
            var it = s.near(shape, s.grid * 0.6);
            while (it.next()) |xy| {
                var l = items[i].layers.iterator(.{});
                while (l.next()) |layer| {
                    const node: u32 = @intCast(layer * s.area + xy);
                    if (!s.routable[layer]) continue;
                    if (!mayGo(s, net, node)) {
                        if (mark == .seen and places.items.len < most_places) try places.append(a, .{ .node = node, .kind = kindAt(s, net, node) });
                        continue;
                    }
                    if (state[node] == .unseen and mark == .seen) try todo.append(a, node);
                    if (state[node] != .goal) state[node] = mark;
                }
            }
        }
    };
    var out: Flood = .{};
    const vias = s.own[s.small_kind[s.board.nets[net].class]];
    var next: usize = 0;
    while (next < todo.items.len) : (next += 1) {
        const n = todo.items[next];
        const p = s.point(n);
        var near = std.math.inf(f64);
        for (starts.items) |x| for (x.shapes) |shape| {
            near = @min(near, shape.distance(p).d);
        };
        out.far = @max(out.far, near);
        const w: i64 = s.w;
        var ways: [8 + Board.max_layers]u32 = undefined;
        var count: usize = 0;
        for ([_]i64{ 1, w + 1, w, w - 1, -1, -w - 1, -w, -w + 1 }) |d| {
            ways[count] = @intCast(@as(i64, n) + d);
            count += 1;
        }
        const xy = n % s.area;
        if (vias[xy] == 0 or vias[xy] == net) for (s.routable, 0..) |ok, l| if (ok) {
            ways[count] = @intCast(l * s.area + xy);
            count += 1;
        };
        for (ways[0..count], 0..) |m, i| {
            if (state[m] == .seen) continue;
            if (state[m] == .goal) {
                out.reached = true;
                return out;
            }
            if (mayGo(s, net, m)) {
                state[m] = .seen;
                try todo.append(a, m);
            } else if (i < 8 and s.mayRun(net, m) and places.items.len < most_places) try places.append(a, .{ .node = m, .kind = kindAt(s, net, m) });
        }
    }
    out.count = todo.items.len;
    out.places = places.items;
    return out;
}
fn kindAt(s: *const Space, net: u16, node: u32) usize {
    return s.trackKind(net, if (s.mayNarrow(net, node)) .narrow else .full);
}
fn mayGo(s: *const Space, net: u16, node: u32) bool {
    const o = s.own[kindAt(s, net, node)][node];
    return (o == 0 or o == net) and s.mayRun(net, node);
}

/// What stands at these places: new tracks before fixed copper, and the most common first.
fn neighbours(a: std.mem.Allocator, arena: std.mem.Allocator, s: *const Space, net: u16, items: []const Item, mine: []const usize, side: []const bool, places: []const Place, fixed: usize) ![]const Neighbour {
    const b = s.board;
    const rules = b.rules;
    const names = try a.alloc(?[]const u8, b.items.len);
    @memset(names, null);
    const boxes = try a.alloc(geom.Box, b.items.len);
    for (b.items, boxes) |x, *o| o.* = x.box();
    var found: std.StringArrayHashMapUnmanaged(Neighbour) = .empty;
    for (places) |place| {
        const p = s.point(place.node);
        const layer = place.node / s.area;
        const kind = s.kinds[place.kind];
        var any = false;
        for (b.items, boxes, names, 0..) |x, box, *name, k| {
            if (x.net == net and x.net != Board.no_net) continue;
            if (!box.grown(2).holds(.{ .x0 = p.x, .y0 = p.y, .x1 = p.x, .y1 = p.y })) continue;
            // Half a grid step more, as the grid is a little stricter at round ends.
            const more = s.grid * 0.75;
            const reach = s.reachFrom(kind, 0, @max(x.clearance, b.classOf(x.net).clearance), 0) + more;
            const hit = blk: {
                if (x.layers.isSet(layer)) for (x.shapes) |shape| if (shape.distance(p).d < reach) break :blk true;
                if (x.hole) |h| if (h.shape.distance(p).d < kind.r + rules.hole_clearance + more) break :blk true;
                break :blk false;
            };
            if (!hit) continue;
            any = true;
            if (name.* == null) name.* = try nameOf(a, b, x, k < fixed);
            const e = try found.getOrPut(a, name.*.?);
            if (!e.found_existing) e.value_ptr.* = .{ .fixed = k < fixed, .name = name.*.?, .distance = std.math.inf(f64), .places = 0 };
            e.value_ptr.places += 1;
            for (mine, side) |i, yes| if (yes) for (items[i].shapes) |u| for (x.shapes) |v| {
                e.value_ptr.distance = @min(e.value_ptr.distance, apart(u, v));
            };
        }
        if (!any) {
            const e = try found.getOrPut(a, "board edge or keep-out");
            if (!e.found_existing) e.value_ptr.* = .{ .fixed = true, .name = "board edge or keep-out", .distance = std.math.inf(f64), .places = 0 };
            e.value_ptr.places += 1;
            for (mine, side) |i, yes| if (yes) for (items[i].shapes) |u| {
                e.value_ptr.distance = @min(e.value_ptr.distance, u.distance(p).d);
            };
        }
    }
    const all = found.values();
    std.mem.sort(Neighbour, all, {}, struct {
        fn f(_: void, x: Neighbour, y: Neighbour) bool {
            // Tracks that could still go elsewhere are of more interest.
            return if (x.fixed != y.fixed) y.fixed else x.places > y.places;
        }
    }.f);
    const out = try arena.dupe(Neighbour, all[0..@min(all.len, most_named)]);
    for (out) |*x| x.name = try arena.dupe(u8, x.name);
    return out;
}
fn netsAt(a: std.mem.Allocator, arena: std.mem.Allocator, s: *const Space, net: u16, places: []const Place, fixed: usize) ![]const u16 {
    const b = s.board;
    const counts = try a.alloc(usize, b.nets.len);
    @memset(counts, 0);
    for (b.items[fixed..]) |x| if (x.net != net) {
        const box = x.box().grown(1);
        for (places) |place| {
            const p = s.point(place.node);
            if (!x.layers.isSet(place.node / s.area) or p.x < box.x0 or p.x > box.x1 or p.y < box.y0 or p.y > box.y1) continue;
            const reach = s.reachFrom(s.kinds[place.kind], 0, @max(x.clearance, b.classOf(x.net).clearance), 0) + s.grid * 0.75;
            for (x.shapes) |shape| if (shape.distance(p).d < reach) {
                counts[x.net] += 1;
                break;
            };
        }
    };
    var out: std.ArrayList(u16) = .empty;
    for (counts, 0..) |n, i| if (n > 0) try out.append(arena, @intCast(i));
    std.mem.sort(u16, out.items, @as([]const usize, counts), struct {
        fn f(c: []const usize, x: u16, y: u16) bool {
            return c[x] > c[y];
        }
    }.f);
    return out.items;
}
fn nameOf(a: std.mem.Allocator, b: *const Board, x: Item, fixed: bool) ![]const u8 {
    const how = if (fixed) "fixed " else "";
    const net = if (x.net == Board.no_net) "no net" else b.nets[x.net].name;
    return switch (x.kind) {
        .pad => a.dupe(u8, x.part),
        .via => std.fmt.allocPrint(a, "{s}via of {s}", .{ how, net }),
        .track => std.fmt.allocPrint(a, "{s}track of {s}", .{ how, net }),
    };
}
fn apart(u: geom.Shape, v: geom.Shape) f64 {
    var best = std.math.inf(f64);
    for (0..if (v.pts.len < 3) 1 else v.pts.len) |i| best = @min(best, u.gap(.{ v.pts[i], v.pts[(i + 1) % v.pts.len] }) - v.r);
    return @max(0, best);
}

pub fn print(board: *const Board, config: *const Config, opens: []const Open) void {
    const has_pour = for (board.zones) |z| {
        const skip = for (config.skip_nets) |name| {
            if (std.mem.eql(u8, name, board.nets[z.net].name)) break true;
        } else false;
        if (z.net != Board.no_net and !skip) break true;
    } else false;
    for (opens) |o| {
        std.debug.print("  not connected: {s} at {d:.2}, {d:.2} on {s}\n", .{ board.nets[o.net].name, o.at.x, o.at.y, board.layers[o.layer].name });
        switch (o.cause) {
            .none => std.debug.print("    there is a way{s}\n", .{if (has_pour) ", but it may cut up a copper area" else ", so resuming from this result may close it"}),
            .fixed, .tracks => {
                std.debug.print("    closed in at {s} by {s}. A track gets {d:.1} mm far. Around it:", .{ o.end, if (o.cause == .fixed) "parts and fixed copper alone" else "other nets' new tracks", o.gets_mm });
                for (o.neighbours, 0..) |n, i| std.debug.print("{s} {s} ({d:.2} mm away)", .{ if (i > 0) "," else "", n.name, n.distance });
                std.debug.print("\n", .{});
                if (o.limited) std.debug.print("    there would be a way on other layers, but only_layers rules them out for this net\n", .{});
            },
        }
    }
}
