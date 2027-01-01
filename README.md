# Ripup

Ripup is a PCB autorouter for KiCad 10, written in Zig 0.17 with no dependencies beyond the standard library.

## Compared with Freerouting

[pmod_to_hub75](https://github.com/tobywenman/pmod_to_hub75), a two-layer board with 81 connections:

| | Ripup | Freerouting 2.6.0 |
|---|---|---|
| Time | **1.0 s** | 22.3 s |
| CPU time | **3.2 s** | 189 s |
| Peak memory | **61 MB** | 1,388 MB |
| Unconnected / rule errors | 0 / 0 | 0 / 0 |
| Vias | **7** | 14 |
| Track length | **595 mm** | 707 mm |

[FMC-IO](https://github.com/tobywenman/fmc-io), a dense four-layer board with 370 connections. Its hand-planned HDMI, USB and
converter tracks were locked and kept:

| | Ripup | Freerouting 2.6.0 |
|---|---|---|
| Time | **31 s** | 15 min 3 s |
| CPU time | **1 min 41 s** | 96 min |
| Peak memory | **377 MB** | 2,376 MB |
| Unconnected | **0** | 8 |
| Rule errors | **0** | 2 |
| Vias | **234** | 280 |
| Track length | **4,060 mm** | 4,483 mm |

Freerouting was limited to 25 passes here; its log still showed 5 unrouted at the last one. Four of its 8 gaps are pieces
of the ground pour, which it doesn't model and a few stitching vias would join. The other four are USB PHY pins with only
a few hundredths of a mm to spare.

Both routers start from the same stripped board. KiCad refills the zones and runs its own design rule check on the result.
Measured on a Ryzen 7 5700U, with four Ripup attempts in parallel. These are only two boards, and Ripup was developed on
them, so expect less elsewhere. Java also takes spare memory when it can: with its heap capped at 128 MB, Freerouting
peaked at 635 MB on the first board and took 29.7 s.

## Use

```sh
zig build --release=fast
zig-out/bin/ripup strip board.kicad_pcb stripped.kicad_pcb     # optional: drop unlocked tracks
zig-out/bin/ripup route board.kicad_pcb routed.kicad_pcb config/two_layer.zon
kicad-cli pcb drc --refill-zones --save-board routed.kicad_pcb      # always refill and check
```

`route` needs the `.kicad_pro` next to the input board: net classes and clearances come from it.
It keeps tracks that are already there and writes a new file. Settings are in ZON; `src/Config.zig` lists them all.
Set `time_limit_s` or press Ctrl-C to stop early: Ripup then settles what still clashes and writes what it has, which can
take minutes on a big board. A second Ctrl-C ends it at once, without a result.
Exit codes: 0 all connected, 1 error, 2 some connections missing.

## How it works

| File | What |
|---|---|
| `src/sexpr.zig`, `src/Board.zig` | Read the board. Text that isn't a track or via is copied byte for byte |
| `src/Rules.zig` | Net classes and board rules from the `.kicad_pro` |
| `src/Space.zig` | Grid: which net may put copper where, exact clearances, pours with thermal spokes |
| `src/Router.zig` | A* search and negotiated congestion (PathFinder), then clean-up passes |
| `src/Untangle.zig` | Makes room for a connection in small boxes |
| `src/Mover.zig`, `src/Placer.zig` | Closes what is left open, by making room and by moving small parts |
| `src/Explain.zig` | Says what closes in an open connection |
| `src/Resume.zig` | Checks which tracks of an earlier result still fit |
| `src/Nearby.zig` | Exact distances between tracks that are not on the grid |
| `src/Tuner.zig` | Makes tracks longer to match lengths |
| `src/Stitch.zig` | Joins pads to planes with vias, and puts some beside other nets' vias |
| `src/pair.zig` | Splits the path of a differential pair into two tracks |
| `src/output.zig` | Writes the result |
| `src/Line.zig` | Impedance and crosstalk of tracks, from their cross-section |
| `src/Sim.zig` | Simulates what signals look like when they arrive |

Ground pours take part in the routing: each round it works out which islands the tracks cut the pour into and links them.

Where the net class's width or via doesn't fit, tracks narrow to 60%, then to the Default class's width, and vias shrink to the
smallest the board rules allow. Each step costs more. Check supply tracks afterwards. Nets that the grid is too coarse
for are routed first, on a grid of half the spacing.

The grid is shifted so that as few pads as possible are out of reach: ball grids need a grid point between the balls for
vias, and fine-pitch chips need a grid line through their pads.

With `batch` set, nets are routed side by side on several threads. They don't see each other's new paths until all are
done, so the result is the same for any number of threads.

### Changing the board without starting over

```sh
ripup route changed.kicad_pcb out.kicad_pcb settings.zon --resume old_out.kicad_pcb
```

This starts from the tracks of an earlier result. Parts may have moved, pads may have other nets, and rules or keep-outs may
have changed. Nets are matched by name. Tracks that no longer fit or lead nowhere are dropped, and those nets are finished
first in the room that is left. For what is still missing, Ripup reroutes just the nets in the way, and undoes that if it
doesn't leave fewer connections open. It never ends with more missing than it started with, so it can also carry on with a run
that ran out of time.

- Tracks in `changed.kicad_pcb` itself never move. If you edited a routed board, take them out first:
  `ripup strip edited.kicad_pcb changed.kicad_pcb`, then resume from `edited.kicad_pcb`. Locked tracks stay.
- Links between the islands of a copper pour are made anew.
- `repair_passes` is how often it goes over the missing connections without success before it gives up.

### Why a connection is still open

At the end of a run, each open connection comes with what closes it in. To ask again for an earlier result:

```sh
ripup explain board.kicad_pcb out.kicad_pcb settings.zon
```

`board.kicad_pcb` is the file that was routed, and `out.kicad_pcb` the result. If parts were moved, use a board with the new places.

- "By parts and fixed copper alone" means that there is no way even for this net on its own: change the placement or the rules.
- "By other nets' new tracks" means that these took the last way. Many parts close to the pads can still be the reason.
- "There is a way" means that resuming may close it, unless that would cut up a copper area.
- It looks up to 10 mm round the net. Nets with a copper area are listed without an explanation.

### Closing the last connections

If connections are still missing at the end, Ripup makes room for them one at a time. It lets the connection cross other nets'
tracks, then clears a small box of 3 to 8 mm round each crossing and routes everything inside again. Outside the boxes nothing
changes. Several connections are tried side by side, and only a result that keeps all rules and leaves fewer connections open
counts. `repair_passes = 0` turns this off. Nets of differential pairs are not taken apart like this. After that, whole groups of
nets are routed again: the open one and those that close it in. That is slower and works less often.

If that no longer helps, an open net may take the place of others, as long as no more connections are open than before. Those
others then get their turn, and often there is a way for them somewhere else. A net that has just taken a place keeps it for a
while, so that two don't push each other to and fro.

Room for a connection is sometimes only found a long way round. So in the end, nets with over `detour_mm` (15 by default, 0 for
never) more track than the straight lines between their pads are routed anew in the same way, and keep the new tracks if they
are at least 5 mm shorter. With `--resume`, this can also change nets that were finished before. Pairs and nets with a copper
area are left alone, and so are nets that were made longer to match others.

A pair stays open rather than being connected with track lengths that differ by more than `pair_apart_mm` (5 by default, 0 for no
limit). Finished pairs beyond that, for example from an earlier result, are listed at the end of the output.

Nets whose tracks are more than three times as long as straight lines between their pads would be are listed at the end as
"long way round". If a fast net is among them, route it before the nets that are in its way.

### Moving parts

```zig
.movable = .{
    .{ .parts = .{ "C12", "C13" }, .within_mm = 0.5, .near = "U1.A5", .near_mm = 2 },
    .{ .parts = .{ "R*", "C*" }, .within_mm = 1 },
},
```

If connections are still missing at the end, Ripup tries small moves of these parts and keeps those that close a connection.

- Nothing moves unless it is listed, and parts locked in KiCad never do. The first entry that matches a part counts.
- A part takes along the tracks and vias that only it uses. Parts whose fixed tracks lead to something else stay.
- `near` keeps a part close to a pin. Parts are never turned or put on the other side.
- The output lists the old and new positions, for boards that are made by a script.
- With a time limit, 60% of it goes to routing (20% with `--resume`), and most of the rest to making room and moving parts.
- Most tries only look at the part of the board around the connection, and reroute only nets that lie within it. Boards with
  copper areas to connect are routed as a whole each time, or get each find checked on the whole board if they are big.
- With `.progress = true` it says which move closed which connection, and for the others how many tries failed.
- Only one part moves per try, and each part on its own: groups that must keep their pattern should not be listed.

### Controlled impedance

```zig
.pairs = .{ .{ .p = "_P", .n = "_N" }, .{ .p = "DQS_T", .n = "DQS_C" } },
.classes = .{ .{ .name = "DDR4_DQ", .narrow_within_mm = 8 } },
```

- `pairs` says how the names of a differential pair differ. The default is `_P` and `_N`. Both nets need the same net class,
  which gives the width and gap. A pair runs side by side on one layer; near its pads the two tracks split up and have
  their own vias. If there is no room for that, they are routed one by one. The last lines of the output say how many pairs
  run side by side.
- A pair that visits several chips is split into legs, along the shortest tree between its groups of pads. Each leg runs side by
  side where there is room, and each gets matched on its own.
- `classes` keeps tracks from being narrowed further than this from the net's own pads. 0 means nowhere. A low limit can
  leave pads deep under a ball grid unconnected.

### Vias and pads

```zig
.via_pad_gap_mm = 0.1,
```

New vias never touch surface-mount pads, not even those of their own net: solder would run down the hole and the joint would
lack it. KiCad's rule check doesn't report such vias.

- `via_pad_gap_mm` keeps them further away, from copper to copper, so that there is solder mask in between. The default is 0.
- `null` allows vias in pads. Use it only if the vias get filled and capped, which most makers charge for.
- With `--resume`, vias of the earlier result that are too close go, and their nets are finished anew. Nets with a copper area
  are always routed anew.
- Vias in the board itself stay, such as locked ones. The output says how many are in pads, and `ripup info` lists them.
  To clear out a routed board: `ripup strip routed.kicad_pcb stripped.kicad_pcb`, then route that.

### Ground vias

```zig
.stitch = .{ .{ .net = "GND", .pad_mm = 1, .via_mm = 1.5, .size_mm = 0.5, .drill_mm = 0.3 } },
```

A copper area connects a pad as soon as it reaches it, even if the next via to the ground plane is far away. KiCad finds
nothing wrong with that, but capacitors then do little, and signals that change layers have no way back close by. **Without
this setting, no such vias are made, and `ripup strip` takes out those a board had.** So use it on boards with a ground plane.

- `pad_mm`: every surface-mount pad of the net gets a via, joined by a track, up to this far from its edge.
- `via_mm`: every via of another net gets one this close. `null` turns off either.
- The vias at pads are placed before routing. If that leaves connections open, try `.before = false`.
- Pads without room for a via are listed at the end. These connect through the copper area or a track only.

### Nets on certain layers

```zig
.only_layers = .{ .{ .nets = .{ "DDR4_DQ?", "DDR4_DQS_?0" }, .layers = .{ "In2.Cu" }, .stub_mm = 1 } },
```

These nets only get tracks on the layers listed, for example to keep one byte of a memory together. Names may contain `*` and
`?`, and the first entry that matches a net counts.

- A pad on another layer may have a track there to a via, up to `stub_mm` from the pad's edge.
- If there is no way on these layers, the connection stays open, and the output says if other layers would have helped.
- Vias still go through all layers, and the other nets may use these layers too.
- With `--resume`, new tracks of these nets on other layers are routed again. Tracks in the board itself stay as they are.

### From chip to chip

```zig
.order = .{ .{ .nets = .{ "DDR4_ADR*" }, .parts = .{ "U1", "U5", "U4", "RN*" }, .stub_mm = 1 } },
```

Address lines of memory chips have to go from one chip to the next and end at the resistor. Nets listed in `order` are routed
leg by leg, and each leg keeps clear of the others. It may leave the leg before up to `stub_mm` from the pad. To match every
leg, use one `match` group for each two parts.

- A leg without a way stays open, as any other way round would break the order.
- Making room in small boxes, swaps and part moves leave these nets as they are.
- With `--resume`, tracks that are already there keep their way, even in another order. Take them out first.
- Differential pairs aren't affected; they always go leg by leg, along the shortest way.

### Length matching

```zig
.pair_skew_mm = 0.1,
.match = .{
    .{ .nets = .{ "DDR4_DQ?", "DDR4_DQS_?0", "DDR4_DM_DBI_N0" }, .from = "U1", .to = "U4", .within_mm = 0.5 },
},
```

After routing, shorter tracks get bumps, up to `bump_mm` high, until they match the longest one. In the last part of the time
(`fit_share`, a quarter by default), nets and pairs that still have the wrong length are routed anew: short ones go a longer way
round, and long ones get the direct way. Others in their way are routed anew too, and may end up to a fifth longer if no length
was asked for them. A change stays if the lengths are better in all and nothing opens. With equal lengths, pairs that run side by side win. This leaves out nets with a copper area,
nets that are matched on several legs and those in `order`. On crowded boards it needs time, so raise `fit_share` when you
resume a finished board. It also helps to route the pairs alone first, lock them, and then route the rest around them. The output lists nets that are still too short or too long, and
those it couldn't measure.

- `pair_skew_mm` is how much the two tracks of a pair may differ. This is on by default; 0 turns it off. Pairs that visit
  several chips are matched leg by leg, and each leg counts in the numbers at the end.
- `match` lists groups of nets. `from` and `to` are the parts to measure between, needed for nets with more than two pads.
  `longer_mm` makes the whole group longer than its longest net. `length_mm` gives the length to aim for instead, such as
  that of a clock; nets that are longer already are listed.
  The two nets of a pair in a group only get longer as far as both can.
- Lengths run from pad to pad, with vias and with locked tracks on the way, so don't subtract those from `length_mm`. Their depth comes from the board's stackup, or from its thickness with evenly spaced
  layers if it has none. A `die_length` that a pad has in the board counts too.

Signals don't travel equally fast on all layers, and packages of large chips add a different delay per pin. So for fast buses,
match by time from chip to chip instead:

```zig
.layers = .{ .{ .name = "F.Cu", .ps_per_mm = 6.16 }, .{ .name = "In2.Cu", .ps_per_mm = 6.98 } },
.via_ps_per_mm = 7,
.pair_skew_ps = 1,
.pad_delays = .{ .{ .pad = "U1.A5", .ps = 92.4 } },
.match = .{
    .{ .nets = .{"DDR4_ADR*"}, .from = "U1", .to = "U5", .target_ps = 440, .within_ps = 4, .offsets = .{ .{ .net = "DDR4_ADR3", .ps = -5 } } },
},
```

- Every layer that Ripup may use for tracks needs a `ps_per_mm`. Once one has it, all matching is by time, and `length_mm` and
  `longer_mm` are refused. Without `target_ps`, the group follows its slowest net.
- `via_ps_per_mm` is per mm of depth. If it isn't given, vias count like the average layer.
- Package delays come from the `die_delay` of the pads in the board, or from `pad_delays`, which goes first.
- `offsets` are for nets that should arrive later than the others, or earlier if negative.
- Without `within_ps` and `pair_skew_ps`, the limits in mm hold, at the average speed of the layers.

`ripup info` lists pads that no track can reach. `config/two_layer.zon`, `config/four_layer.zon` and `config/large.zon` are starting points.

### Checking how signals arrive

```sh
ripup simulate board.kicad_pcb config/ddr4_write.zon eyes.svg
```

This sends bits down all wires of a memory or another parallel bus at once. It reports how far each wire stays from the
voltage that separates 0 and 1, and draws the worst eyes of each group. The settings name the nets, the part that
drives them, the parts that receive, their resistances and capacitances, and the wires inside the packages; `Config` in `src/Sim.zig` lists them all.
`config/ddr4_write.zon` and `config/ddr4_read.zon` are examples. The exit code is 2 if an eye is too small or a wire
is not connected.

It covers reflections, terminations, vias, losses and crosstalk between tracks side by side. Use it to find weak wires
and compare layouts, not to sign off a board. It leaves out:

- Noise and voltage drop on the supplies, jitter, and the models that chip makers publish (IBIS)
- Crosstalk between vias, in the ball field and in packages
- Gaps in planes: a plane counts wherever its zone's outline is
- Whether wires arrive at the right time relative to each other; see length matching

Impedances are within 5 % and crosstalk within 4 % of a field solution on a grid.

## Tests and benchmark

```sh
zig build test --release=safe
python3 bench/bench.py testdata/pmod_hub75/pmod_hub75.kicad_pcb config/two_layer.zon
```

The benchmark compares with Freerouting on the same stripped board; KiCad's rule check judges both.

## Not supported yet

- Vias side by side within a pair's run
- Blind vias, custom rules (`.kicad_dru`)
- Finishing big, dense boards: on a 170 x 170 mm eight-layer board with 1,244 connections, 20 minutes on 8 threads and
  2.2 GB left 64 connections open

The test board in `testdata/` is from https://github.com/tobywenman/pmod_to_hub75 (MIT, see its LICENSE).

## Licence

MIT, see [LICENSE](LICENSE).
