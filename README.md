# Ripup

Ripup is a PCB autorouter for KiCad 10, written in Zig 0.17 with no dependencies beyond the standard library.

## Compared with Freerouting

[pmod_to_hub75](https://github.com/tobywenman/pmod_to_hub75), a two-layer board with 81 connections:

| | Ripup | Freerouting 2.6.0 |
|---|---|---|
| Time | **1.4 s** | 22.3 s |
| CPU time | **4.9 s** | 189 s |
| Peak memory | **63 MB** | 1,388 MB |
| Unconnected / rule errors | 0 / 0 | 0 / 0 |
| Vias | **7** | 14 |
| Track length | **595 mm** | 707 mm |

[FMC-IO](https://github.com/tobywenman/fmc-io), a dense four-layer board with 370 connections. Its hand-planned HDMI, USB and
converter tracks were locked and kept:

| | Ripup | Freerouting 2.6.0 |
|---|---|---|
| Time | **43 s** | 15 min 3 s |
| CPU time | **2 min 6 s** | 96 min |
| Peak memory | **364 MB** | 2,376 MB |
| Unconnected | **0** | 8 |
| Rule errors | **0** | 2 |
| Vias | **227** | 280 |
| Track length | **4,067 mm** | 4,483 mm |

Freerouting was limited to 25 passes here; its log still showed 5 unrouted at the last one. Four of its 8 gaps are pieces
of the ground pour, which it doesn't model and a few stitching vias would join. The other four are USB PHY pins with only
a few hundredths of a mm to spare.

Both routers start from the same stripped board. KiCad refills the zones and runs its own design rule check on the result.
Measured on a Ryzen 7 5700U, with four Ripup attempts in parallel. The times are from before Ripup routed differential
pairs, which takes about 6% more CPU time on FMC-IO. These are only two boards, and Ripup was developed on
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
| `src/Tuner.zig` | Makes tracks longer to match lengths |
| `src/pair.zig` | Splits the path of a differential pair into two tracks |
| `src/output.zig` | Writes the result |

Ground pours take part in the routing: each round it works out which islands the tracks cut the pour into and links them.

Where the net class's width or via doesn't fit, tracks narrow to 60%, then to the Default class's width, and vias shrink to the
smallest the board rules allow. Each step costs more. Check supply tracks afterwards. Nets that the grid is too coarse
for are routed first, on a grid of half the spacing.

The grid is shifted so that as few pads as possible are out of reach: ball grids need a grid point between the balls for
vias, and fine-pitch chips need a grid line through their pads.

With `batch` set, nets are routed side by side on several threads. They don't see each other's new paths until all are
done, so the result is the same for any number of threads.

### Controlled impedance

```zig
.pairs = .{ .{ .p = "_P", .n = "_N" }, .{ .p = "DQS_T", .n = "DQS_C" } },
.classes = .{ .{ .name = "DDR4_DQ", .narrow_within_mm = 8 } },
```

- `pairs` says how the names of a differential pair differ. The default is `_P` and `_N`. Both nets need the same net class,
  which gives the width and gap. A pair runs side by side on one layer; near its pads the two tracks split up and have
  their own vias. If there is no room for that, they are routed one by one. The last lines of the output say how many pairs
  run side by side. A pair with more than two groups of pads only does so on the longest stretch.
- `classes` keeps tracks from being narrowed further than this from the net's own pads. 0 means nowhere. A low limit can
  leave pads deep under a ball grid unconnected.

### Length matching

```zig
.pair_skew_mm = 0.1,
.match = .{
    .{ .nets = .{ "DDR4_DQ?", "DDR4_DQS_?0", "DDR4_DM_DBI_N0" }, .from = "U1", .to = "U4", .within_mm = 0.5 },
},
```

After routing, shorter tracks get bumps, up to `bump_mm` high, until they match the longest one. Paths don't change
otherwise, so it only works where there is room. The output lists nets that are still too short, and those it couldn't measure.

- `pair_skew_mm` is how much the two tracks of a pair may differ. This is on by default; 0 turns it off. Pairs with more than
  two groups of pads are only matched on the stretch that runs side by side.
- `match` lists groups of nets. `from` and `to` are the parts to measure between, needed for nets with more than two pads.
  `longer_mm` makes the whole group longer than its longest net.
- Lengths run from pad to pad, with vias. Their depth comes from the board's stackup, or from its thickness with evenly spaced
  layers if it has none.

`ripup info` lists pads that no track can reach. `config/two_layer.zon`, `config/four_layer.zon` and `config/large.zon` are starting points.

## Tests and benchmark

```sh
zig build test --release=safe
python3 bench/bench.py testdata/pmod_hub75/pmod_hub75.kicad_pcb config/two_layer.zon
```

The benchmark compares with Freerouting on the same stripped board; KiCad's rule check judges both.

## Not supported yet

- Vias side by side within a pair's run
- Matching by signal delay: only lengths are compared, without the delay inside chips or the speed on each layer
- Blind vias, custom rules (`.kicad_dru`)
- Finishing big, dense boards: on a 170 x 170 mm eight-layer board with 1,244 connections, 20 minutes on 8 threads and
  2.2 GB left 64 connections open

The test board in `testdata/` is from https://github.com/tobywenman/pmod_to_hub75 (MIT, see its LICENSE).

## Licence

MIT, see [LICENSE](LICENSE).
