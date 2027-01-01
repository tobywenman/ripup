//! Router settings, loaded from a ZON file. Lengths are in mm; costs are in mm of track.
const std = @import("std");
const Config = @This();

pub const Layer = struct {
    name: []const u8,
    /// Cost of 1 mm of track on this layer.
    cost: f32 = 1,
    /// Set false to keep tracks off the layer.
    route: bool = true,
    /// How long a signal takes for 1 mm of track here. With this given for all layers with tracks,
    /// nets are matched by time instead of length.
    ps_per_mm: ?f64 = null,
};

/// Time from the pad to the chip inside the package. Overrides `die_delay` in the board.
pub const PadDelay = struct { pad: []const u8, ps: f64 };
/// How much later than the others of its group a net should arrive.
pub const Offset = struct { net: []const u8, ps: f64 };

/// What a net class of the project needs beyond its KiCad settings.
pub const Class = struct {
    name: []const u8,
    /// Tracks may only be narrower than the class says this close to the net's own pads. 0
    /// means nowhere. Use it where the width sets the impedance.
    narrow_within_mm: f64 = std.math.inf(f64),
};
/// The two nets of a differential pair have the same name, except that one has `p` where
/// the other has `n`.
pub const Pair = struct { p: []const u8, n: []const u8 };

/// Nets that should have the same length. Names may contain `*` and `?`.
pub const Match = struct {
    nets: []const []const u8,
    /// Measure between the pads of these two parts, such as "U1" and "U5". Only needed for
    /// nets with more than two pads.
    from: []const u8 = "",
    to: []const u8 = "",
    /// How much shorter than the longest a net may be.
    within_mm: f64 = 0.5,
    /// Makes all of them this much longer than the longest one is.
    longer_mm: ?f64 = null,
    /// Aim for this length instead of that of the longest. Nets can only be made longer.
    length_mm: ?f64 = null,
    /// The same by time, from chip to chip with the packages. Only if `layers` have a `ps_per_mm`.
    target_ps: ?f64 = null,
    within_ps: ?f64 = null,
    offsets: []const Offset = &.{},
};

/// Nets that go from part to part in a given order, such as the address lines of memory chips.
pub const Order = struct {
    nets: []const []const u8,
    /// References, such as "U1" or "RN*". A net skips parts that it has no pads on.
    parts: []const []const u8,
    /// A track to the next part may leave the one before up to this far from the pad.
    stub_mm: f64 = 1,
};

/// Nets whose tracks have to stay on certain layers, such as the wires of one byte of a memory. If
/// there is no way there, the connection stays open.
pub const OnlyLayers = struct {
    nets: []const []const u8,
    layers: []const []const u8,
    /// A pad on another layer may have a track there to a via, up to this far from the pad's edge.
    stub_mm: f64 = 1,
};

/// Parts that may be moved a little if that makes room for a missing connection.
pub const Movable = struct {
    /// References, such as "R*" or "C12". Locked parts never move.
    parts: []const []const u8,
    /// How far from where it was.
    within_mm: f64 = 1,
    /// A pin such as "U1.A5" to stay close to: a pad on the same net, or any pad if none is,
    /// must be within `near_mm`, from middle to middle.
    near: []const u8 = "",
    near_mm: f64 = 2,
};

/// A net with planes or copper areas, mostly ground, that gets extra vias.
pub const Stitch = struct {
    net: []const u8,
    /// Each surface-mount pad gets a via no further than this from its edge, unless there is one.
    /// Measured to the middle of the via. `null` leaves pads as they are.
    pad_mm: ?f64 = 1,
    /// Each via of another net gets one no further than this, from middle to middle. `null` for none.
    via_mm: ?f64 = 1.5,
    /// Size of the vias. That of the net class if not given. Where it doesn't fit, they get the
    /// smallest the board rules permit.
    size_mm: ?f64 = null,
    drill_mm: ?f64 = null,
    /// Put the vias at the pads before routing, while there is room. The others come last.
    before: bool = true,
};

/// Spacing of the routing grid.
grid_mm: f64 = 0.1,
/// Cost of one via.
via_cost: f32 = 8,
/// Cost of a 45 degree bend. Sharper bends cost more.
bend_cost: f32 = 0.05,
/// Where a net's full track width does not fit, it may narrow to this. 0 means the width
/// of the Default net class.
neck_mm: f64 = 0,
/// Cost of 1 mm of track at 60% of full width, which is tried before the narrowest.
mid_cost: f32 = 2,
/// Allow the smallest via the board rules permit where the net class's own does not fit.
small_vias: bool = true,
/// Vias keep at least this far from surface-mount pads, edge to edge, also from pads of their own net:
/// solder would run down the hole, and the joint would lack it. `null` allows vias in pads, for
/// boards whose vias get filled and capped.
via_pad_gap_mm: ?f64 = 0,
/// Nets to join to their planes with more vias than it takes to connect them.
stitch: []const Stitch = &.{},
/// Cost of the narrowest tracks and small vias, relative to normal ones.
neck_cost: f32 = 4,
/// Overrides per layer. Others cost 1; "power" layers carry no tracks unless listed here.
layers: []const Layer = &.{},
/// Nets that may only use some of the layers. The first entry that matches a net counts.
only_layers: []const OnlyLayers = &.{},
/// Overrides per net class.
classes: []const Class = &.{},
/// How to tell differential pairs. They run side by side at the width and gap of their net
/// class, if both nets are in the same one.
pairs: []const Pair = &.{.{ .p = "_P", .n = "_N" }},
/// How far from its pads a pair may split up. Up to four times as far if there is no room for
/// it to run side by side closer in.
pair_fan_mm: f64 = 2.5,
/// Cost of 1 mm of track where the two tracks of a pair run apart.
pair_split_cost: f32 = 3,
/// How much the lengths of a pair's two tracks may differ. The shorter one gets small bumps
/// to make up for more. 0 leaves pairs as they are.
pair_skew_mm: f64 = 0.1,
/// The same by time, if nets are matched by that.
pair_skew_ps: ?f64 = null,
/// Time for 1 mm of depth in a via. The average of the layers if not given.
via_ps_per_mm: ?f64 = null,
pad_delays: []const PadDelay = &.{},
/// When closing the last connections: rather leave a pair open than connect it with total track
/// lengths that differ by more than this. Finished pairs beyond it are listed. 0 for no limit.
pair_apart_mm: f64 = 5,
/// Groups of nets to make equally long.
match: []const Match = &.{},
/// Which way round some nets go. Only for nets that are not part of a pair.
order: []const Order = &.{},
/// Share of the time to keep for the end, for nets of a `match` group that bumps alone don't give
/// the right length. They are routed anew then. 0 turns this off.
fit_share: f64 = 0.25,
/// Greatest height of the bumps that make tracks longer.
bump_mm: f64 = 2,
/// Route nets that the grid is too coarse for on one of half the spacing, before the rest.
fine_pass: bool = true,
/// Nets to leave alone.
skip_nets: []const []const u8 = &.{},
/// Negotiation rounds before giving up.
max_rounds: u32 = 150,
/// Price of a clash in round one, and its growth per round.
clash_cost: f32 = 0.5,
clash_growth: f32 = 1.3,
/// How much a clash permanently raises the price of a spot.
history_cost: f32 = 0.3,
/// Most clean-up passes after everything is connected. They stop once one doesn't help.
cleanup_passes: u32 = 6,
/// When connections are still missing, room is made for them one at a time by rerouting the nets
/// in their way, first whole nets and then just in small boxes where they are in the way. Stop
/// after this many passes over them without success. 0 turns this off.
repair_passes: u32 = 3,
/// Nets with this much more track than the straight lines between their pads, and at least half
/// as much again, are routed anew at the end, if that makes them shorter and opens nothing. 0
/// turns this off, and so does `repair_passes = 0`.
detour_mm: f64 = 15,
/// Parts to move if connections are still missing at the end. None unless listed.
movable: []const Movable = &.{},
/// Independent attempts with different net orders. The best one is kept.
attempts: u32 = 16,
/// Worker threads. 0 means one per CPU.
threads: u32 = 0,
/// Nets to route side by side within an attempt. They don't see each other's new paths, so
/// more is faster but may take more rounds. The result doesn't depend on `threads`.
batch: u32 = 1,
/// After this many seconds, stop looking for something better and write the best result so
/// far. Finishing off can take a little longer. 0 means no limit. With a limit, the result
/// depends on the speed of the computer.
time_limit_s: f64 = 0,
/// Print each negotiation round of the first attempt.
progress: bool = false,

pub fn parse(arena: std.mem.Allocator, source: [:0]const u8, diag: *std.zon.parse.Diagnostics) !Config {
    return std.zon.parse.fromSlice(Config, .{ .gpa = arena, .arena = arena, .source = source, .diagnostics = diag });
}

/// Are nets matched by time instead of length?
pub fn timed(c: Config) bool {
    return for (c.layers) |l| {
        if (l.ps_per_mm != null) break true;
    } else false;
}
pub fn check(c: Config) !void {
    const positive = c.grid_mm > 0 and c.via_cost >= 0 and c.clash_cost > 0 and c.history_cost >= 0 and c.clash_growth >= 1 and c.bend_cost >= 0 and c.neck_mm >= 0 and c.mid_cost >= 1 and c.neck_cost >= c.mid_cost and c.time_limit_s >= 0 and c.pair_fan_mm > 0 and c.pair_split_cost >= 1 and c.pair_skew_mm >= 0 and c.pair_apart_mm >= 0 and c.bump_mm > 0 and c.batch >= 1 and c.detour_mm >= 0 and c.fit_share >= 0 and c.fit_share <= 1;
    if (!positive or c.attempts == 0 or c.max_rounds == 0) return error.BadConfig;
    if (c.via_pad_gap_mm) |v| if (!(v >= 0 and v < std.math.inf(f64))) return error.BadConfig;
    for (c.stitch) |x| {
        for ([_]?f64{ x.pad_mm, x.via_mm, x.size_mm, x.drill_mm }) |v| if (v) |mm| if (!(mm > 0 and mm <= 10)) return error.BadConfig;
        if (x.size_mm != null and x.drill_mm != null and x.size_mm.? <= x.drill_mm.?) return error.BadConfig;
    }
    for (c.classes) |l| if (!(l.narrow_within_mm >= 0)) return error.BadConfig;
    for (c.pairs) |p| if (p.p.len == 0 or p.n.len == 0) return error.BadConfig;
    for (c.match) |m| if (!(m.within_mm >= 0) or (m.from.len == 0) != (m.to.len == 0) or (m.length_mm != null and (m.longer_mm != null or !(m.length_mm.? > 0)))) return error.BadConfig;
    for (c.layers) |l| if (l.ps_per_mm) |v| if (!(v > 0)) return error.BadConfig;
    if (c.via_ps_per_mm) |v| if (!(v > 0)) return error.BadConfig;
    if (c.pair_skew_ps) |v| if (!(v >= 0) or !c.timed()) return error.BadConfig;
    for (c.pad_delays) |d| if (!(d.ps >= 0)) return error.BadConfig;
    for (c.match) |m| {
        const by_time = m.target_ps != null or m.within_ps != null or m.offsets.len > 0;
        if (if (c.timed()) m.length_mm != null or m.longer_mm != null else by_time) return error.BadConfig;
        if (m.target_ps) |v| if (!(v > 0)) return error.BadConfig;
        if (m.within_ps) |v| if (!(v >= 0)) return error.BadConfig;
    }
    for (c.order) |o| if (o.parts.len < 2 or !(o.stub_mm >= 0)) return error.BadConfig;
    for (c.only_layers) |o| if (o.nets.len == 0 or o.layers.len == 0 or !(o.stub_mm >= 0)) return error.BadConfig;
    for (c.movable) |m| if (!(m.within_mm >= 0 and m.near_mm > 0)) return error.BadConfig;
    // The A* estimate assumes that no layer is cheaper than 1.
    for (c.layers) |l| if (l.cost < 1) return error.BadConfig;
}
