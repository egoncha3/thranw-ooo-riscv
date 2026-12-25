# BOOM through Vivado: guide

BOOM's core with its L1 caches (`BoomTile`), generated from Berkeley's sources: BOOM v3 in Chipyard 1.13.0, see
`docs/boom-comparison.md`. Licences are inside the archives. Same steps and settings as `timing.tcl effort=fast`, same chip (ZU7EV).
Nothing to install or unpack; needs `tar` (part of Windows since 10).

From the repository's folder, one after the other:

```
vivado -mode batch -source fpga/vivado/boom.tcl -tclargs size=medium mhz=100
vivado -mode batch -source fpga/vivado/boom.tcl -tclargs size=medium mhz=100 retiming=1
vivado -mode batch -source fpga/vivado/boom.tcl -tclargs size=large mhz=70 stop=synth
vivado -mode batch -source fpga/vivado/boom.tcl -tclargs size=mega mhz=70 stop=synth
```

1. **medium** (2 instructions per cycle, 16 KiB caches): the comparison with our clock. With 80 MHz asked for it reached 88.1, so
   it gets a harder target now, once as before and once with register retiming, which BOOM's guide asks for. If the better
   one meets 100 MHz (slack above 0), run that one again with `mhz=115`.
2. **large** (3 per cycle, 32 KiB): size first. If `size_synth.txt` says fewer than about 185,000 CLB LUTs (80% of the
   chip), run it once more without `stop=synth`.
3. **mega** (4 per cycle): only its size. It probably doesn't fit a ZU7EV (230,400 LUTs); the ZU48DR needs a licence.

How long it takes isn't known: medium should be similar to our out-of-order core, large and mega longer. If Vivado runs out of memory, say so
and go on with the next one.

Please commit these to the branch `vivado-results`, from each `fpga/vivado/build/boom_*` folder: `summary.txt`,
`groups.txt`, `size_synth.txt`, `size_synth_by_module.txt`, `memories_synth.txt`, `size.txt`, `size_by_module.txt`, and the first 300 lines of
`paths.txt`. No `.dcp` files. Report critical warnings about memories or latches.
