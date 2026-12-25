//! Board rules and net classes from the .kicad_pro file (JSON).
const std = @import("std");
const Rules = @This();
const Value = std.json.Value;

pub const Class = struct {
    name: []const u8,
    clearance: f64 = 0.2,
    track: f64 = 0.2,
    via: f64 = 0.6,
    drill: f64 = 0.3,
    /// Track width and gap of differential pairs. 0 means the same as for other tracks.
    pair_width: f64 = 0,
    pair_gap: f64 = 0,
    priority: i64 = std.math.maxInt(i32),
};
const Pattern = struct { glob: []const u8, class: usize };

/// The first one is "Default".
classes: []const Class,
patterns: []const Pattern,
min_track: f64,
min_via: f64,
min_drill: f64,
edge_clearance: f64,
hole_clearance: f64,
hole_to_hole: f64,

pub fn parse(arena: std.mem.Allocator, source: []const u8) !Rules {
    const root = try std.json.parseFromSliceLeaky(Value, arena, source, .{});
    const settings = get(root, "net_settings") orelse return error.NoNetClasses;
    const list = array(get(settings, "classes"));

    var base: Class = .{ .name = "Default" };
    for (list) |c| if (std.mem.eql(u8, string(get(c, "name")), "Default")) {
        base = read(c, base);
    };
    var classes: std.ArrayList(Class) = .empty;
    try classes.append(arena, base);
    for (list) |c| if (!std.mem.eql(u8, string(get(c, "name")), "Default"))
        try classes.append(arena, read(c, base));

    var patterns: std.ArrayList(Pattern) = .empty;
    for (array(get(settings, "netclass_patterns"))) |p|
        try patterns.append(arena, .{ .glob = string(get(p, "pattern")), .class = find(classes.items, string(get(p, "netclass"))) orelse return error.UnknownNetClass });
    if (get(settings, "netclass_assignments")) |a| if (a == .object) {
        var it = a.object.iterator();
        while (it.next()) |e| {
            const names: []const Value = if (e.value_ptr.* == .array) e.value_ptr.array.items else e.value_ptr[0..1];
            for (names) |n| try patterns.append(arena, .{ .glob = e.key_ptr.*, .class = find(classes.items, string(n)) orelse return error.UnknownNetClass });
        }
    };

    const design = get(get(root, "board") orelse .null, "design_settings") orelse .null;
    const r = get(design, "rules") orelse .null;
    const floor = number(get(r, "min_clearance")) orelse 0;
    const min_track = number(get(r, "min_track_width")) orelse 0;
    const min_drill = number(get(r, "min_through_hole_diameter")) orelse 0.3;
    for (classes.items) |*c| {
        c.clearance = @max(c.clearance, floor);
        c.track = @max(c.track, min_track);
        c.pair_width = @max(if (c.pair_width > 0) c.pair_width else c.track, min_track);
        c.pair_gap = @max(c.pair_gap, c.clearance);
    }
    return .{
        .classes = classes.items,
        .patterns = patterns.items,
        .min_track = min_track,
        .min_drill = min_drill,
        .min_via = @max(number(get(r, "min_via_diameter")) orelse 0.5, min_drill + 2 * (number(get(r, "min_via_annular_width")) orelse 0.1)),
        .edge_clearance = number(get(r, "min_copper_edge_clearance")) orelse 0.5,
        .hole_clearance = number(get(r, "min_hole_clearance")) orelse 0.25,
        .hole_to_hole = number(get(r, "min_hole_to_hole")) orelse 0.25,
    };
}

/// Class of a net. When several match, KiCad lets the lowest priority number win.
pub fn classOf(r: Rules, net: []const u8) usize {
    var best: usize = 0;
    for (r.patterns) |p| if (globMatch(p.glob, net) and (best == 0 or r.classes[p.class].priority < r.classes[best].priority)) {
        best = p.class;
    };
    return best;
}

fn find(classes: []const Class, name: []const u8) ?usize {
    for (classes, 0..) |c, i| if (std.mem.eql(u8, c.name, name)) return i;
    return null;
}
fn read(v: Value, base: Class) Class {
    return .{
        .name = string(get(v, "name")),
        .clearance = number(get(v, "clearance")) orelse base.clearance,
        .track = number(get(v, "track_width")) orelse base.track,
        .via = number(get(v, "via_diameter")) orelse base.via,
        .drill = number(get(v, "via_drill")) orelse base.drill,
        .pair_width = number(get(v, "diff_pair_width")) orelse base.pair_width,
        .pair_gap = number(get(v, "diff_pair_gap")) orelse base.pair_gap,
        .priority = if (number(get(v, "priority"))) |p| @intFromFloat(p) else base.priority,
    };
}
fn get(v: Value, key: []const u8) ?Value {
    return if (v == .object) v.object.get(key) else null;
}
fn array(v: ?Value) []const Value {
    return if (v != null and v.? == .array) v.?.array.items else &.{};
}
fn string(v: ?Value) []const u8 {
    return if (v != null and v.? == .string) v.?.string else "";
}
fn number(v: ?Value) ?f64 {
    return switch (v orelse return null) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

/// `*` matches any run of characters, `?` exactly one.
pub fn globMatch(glob: []const u8, s: []const u8) bool {
    var g: usize = 0;
    var i: usize = 0;
    var star: ?usize = null;
    var resume_at: usize = 0;
    while (i < s.len) {
        if (g < glob.len and glob[g] == '*') {
            star = g;
            resume_at = i;
            g += 1;
        } else if (g < glob.len and (glob[g] == '?' or glob[g] == s[i])) {
            g += 1;
            i += 1;
        } else if (star) |at| {
            g = at + 1;
            resume_at += 1;
            i = resume_at;
        } else return false;
    }
    while (g < glob.len and glob[g] == '*') g += 1;
    return g == glob.len;
}
