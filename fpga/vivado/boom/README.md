# BOOM through Vivado: guide

BOOM's core with its L1 caches (`BoomTile`), generated from Berkeley's sources: BOOM v3 in Chipyard 1.13.0, see
`docs/boom-comparison.md`. Licences are inside the archives. Same steps and settings as `timing.tcl effort=fast`, same chip (ZU7EV).
Nothing to install or unpack; needs `tar` (part of Windows since 10).

Done so far: medium at 80, 100 (with and without `retiming=1`, no difference) and 115 MHz, each target met (116.2 MHz at best); large after
synthesis: 206,718 LUTs, 90% of the chip, so it isn't placed. Still useful, from the repository's folder:

```
vivado -mode batch -source fpga/vivado/boom.tcl -tclargs size=medium mhz=130 retiming=1
vivado -mode batch -source fpga/vivado/boom.tcl -tclargs size=mega mhz=70 stop=synth
```

1. **medium** (2 instructions per cycle, 16 KiB caches): the clock is known once a run misses its target. If it meets 130 MHz, go on with 145.
   Each run writes `registers.txt`: whether synthesis moved registers, and whether the multipliers had slack to begin with. For
   an earlier run, `stop=count` with the same options writes it from its `synth.dcp`, without a new synthesis.
2. **mega** (4 per cycle): only its size. It doesn't fit a ZU7EV if it is larger than large by more than a tenth; the ZU48DR needs a licence.

How long it takes isn't known: medium is similar to our out-of-order core, mega longer. If Vivado runs out of memory, say so
and go on with the next one.

Please commit these to the branch `vivado-results`, from each `fpga/vivado/build/boom_*` folder: `summary.txt`,
`groups.txt`, `size_synth.txt`, `size_synth_by_module.txt`, `memories_synth.txt`, `registers.txt`, `size.txt`, `size_by_module.txt`, and the first 300 lines of
`paths.txt`. No `.dcp` files. Report critical warnings about memories or latches.
