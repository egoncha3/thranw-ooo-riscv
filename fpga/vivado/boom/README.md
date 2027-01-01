# BOOM through Vivado: guide

BOOM's core with its L1 caches (`BoomTile`), generated from Berkeley's sources: BOOM v3 in Chipyard 1.13.0, see
`docs/boom-comparison.md`. Licences are inside the archives. Same steps and settings as `timing.tcl effort=fast`, same chip (ZU7EV).
Nothing to install or unpack; needs `tar` (part of Windows since 10).

Done: medium at 80, 100, 115 and 130 MHz (116.2 at best, with 115 asked for; 130 missed); large and mega after synthesis: 206,718 and 377,797 LUTs, 90%
and 164% of the chip, so neither is placed. To repeat one, from the repository's folder:

```
vivado -mode batch -source fpga/vivado/boom.tcl -tclargs size=medium mhz=115 retiming=1
vivado -mode batch -source fpga/vivado/boom.tcl -tclargs size=large mhz=70 stop=synth
```

Each run writes `registers.txt`: whether synthesis moved registers, and how much slack the multipliers have. For
an earlier run, `stop=count` with the same options writes it from its `synth.dcp`, without a new synthesis.

Please commit these to the branch `vivado-results`, from each `fpga/vivado/build/boom_*` folder: `summary.txt`,
`groups.txt`, `size_synth.txt`, `size_synth_by_module.txt`, `memories_synth.txt`, `registers.txt`, `size.txt`, `size_by_module.txt`, and the first 300 lines of
`paths.txt`. No `.dcp` files. Report critical warnings about memories or latches.
