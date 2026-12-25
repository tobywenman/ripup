# Ripup

Ripup is a PCB autorouter for KiCad 10, written in Zig 0.17 with no dependencies beyond the standard library.

## Compared with Freerouting

[pmod_to_hub75](https://github.com/tobywenman/pmod_to_hub75), a two-layer board with 81 connections:

| | Ripup | Freerouting 2.6.0 |
|---|---|---|
| Time | **1.4 s** | 22.3 s |
| CPU time | **4.9 s** | 189 s |
| Peak memory | **162 MB** | 1,388 MB |
| Unconnected / rule errors | 0 / 0 | 0 / 0 |
| Vias | **7** | 14 |
| Track length | **595 mm** | 707 mm |

[FMC-IO](https://github.com/tobywenman/fmc-io), a dense four-layer board with 370 connections. Its hand-planned HDMI, USB and
converter tracks were locked and kept:

| | Ripup | Freerouting 2.6.0 |
|---|---|---|
| Time | **43 s** | 15 min 3 s |
| CPU time | **2 min 6 s** | 96 min |
| Peak memory | **1,222 MB** | 2,376 MB |
| Unconnected | **0** | 8 |
| Rule errors | **0** | 2 |
| Vias | **226** | 280 |
| Track length | **4,052 mm** | 4,483 mm |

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
Exit codes: 0 all connected, 1 error, 2 some connections missing.

## How it works

| File | What |
|---|---|
| `src/sexpr.zig`, `src/Board.zig` | Read the board. Text that isn't a track or via is copied byte for byte |
| `src/Rules.zig` | Net classes and board rules from the `.kicad_pro` |
| `src/Space.zig` | Grid: which net may put copper where, exact clearances, pours with thermal spokes |
| `src/Router.zig` | A* search and negotiated congestion (PathFinder), then clean-up passes |
| `src/output.zig` | Writes the result |

Ground pours take part in the routing: each round it works out which islands the tracks cut the pour into and links them.

Where the net class's width or via doesn't fit, tracks narrow to 60%, then to the Default class's width, and vias shrink to the
smallest the board rules allow. Each step costs more. Check supply tracks afterwards. Nets that the grid is too coarse
for are routed first, on a grid of half the spacing.

`ripup info` lists pads that no track can reach. `config/two_layer.zon` and `config/four_layer.zon` are starting points.

## Tests and benchmark

```sh
zig build test --release=safe
python3 bench/bench.py testdata/pmod_hub75/pmod_hub75.kicad_pcb config/two_layer.zon
```

The benchmark compares with Freerouting on the same stripped board; KiCad's rule check judges both.

## Not supported yet

- Differential pairs, length matching, blind vias, custom rules (`.kicad_dru`)
- Large boards: a dense 77 x 69 mm four-layer board takes about a minute and 1 GB with four attempts

The test board in `testdata/` is from https://github.com/tobywenman/pmod_to_hub75 (MIT, see its LICENSE).

## Licence

MIT, see [LICENSE](LICENSE).
