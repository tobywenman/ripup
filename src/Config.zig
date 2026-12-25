//! Router settings, loaded from a ZON file. Lengths are in mm; costs are in mm of track.
const std = @import("std");
const Config = @This();

pub const Layer = struct {
    name: []const u8,
    /// Cost of 1 mm of track on this layer.
    cost: f32 = 1,
    /// Set false to keep tracks off the layer.
    route: bool = true,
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
/// Cost of the narrowest tracks and small vias, relative to normal ones.
neck_cost: f32 = 4,
/// Overrides per layer. Others cost 1; "power" layers carry no tracks unless listed here.
layers: []const Layer = &.{},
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
/// Independent attempts with different net orders. The best one is kept.
attempts: u32 = 16,
/// Worker threads. 0 means one per CPU.
threads: u32 = 0,
/// Print each negotiation round of the first attempt.
progress: bool = false,

pub fn parse(arena: std.mem.Allocator, source: [:0]const u8, diag: *std.zon.parse.Diagnostics) !Config {
    return std.zon.parse.fromSlice(Config, .{ .gpa = arena, .arena = arena, .source = source, .diagnostics = diag });
}

pub fn check(c: Config) !void {
    const positive = c.grid_mm > 0 and c.via_cost >= 0 and c.clash_cost > 0 and c.clash_growth >= 1 and c.bend_cost >= 0 and c.neck_mm >= 0 and c.mid_cost >= 1 and c.neck_cost >= c.mid_cost;
    if (!positive or c.attempts == 0 or c.max_rounds == 0) return error.BadConfig;
    // The A* estimate assumes that no layer is cheaper than 1.
    for (c.layers) |l| if (l.cost < 1) return error.BadConfig;
}
