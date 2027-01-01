# Linux on the RFSoC 4x2: design

How the processor sits on the RealDigital RFSoC 4x2 (Zynq UltraScale+ ZU48DR). **Nothing here has run on
the board or through Vivado yet**; what was tested, and how, is at the end. The guide for
the first day is `fpga/rfsoc4x2/README.md`.

```
 ARM cores (PYNQ Linux: files, network, terminal; program rv64host)
   | HPM0_LPD, 32 bits: registers          | HPM0_FPD, 64 bits after SmartConnect: memory window
   v                                       v
 +--------------------- rv64_board_top, one clock ------------------------------------------+
 | rv64_board_ctl        core <-> xbar -> halt -> merge <- split                             |
 |  run, console,          ^      |                 |                                        |
 |  virtio (ARM side)      |      +-> CLINT        L2 cache, 512 KiB                         |
 |        |              PLIC <-- +-> UART, virtio, |                                        |
 |        +-- shared registers ---+   PLIC, TOHOST  v                                        |
 +--------------------------------------------- AXI4, 64 bits ------------------------------+
                                                    | SmartConnect: 100 -> 300 MHz, 64 -> 512 bits
                                                    v
                                            DDR4 controller -> 4 GB on the programmable logic
```

## Clocks and resets

- **DDR4 reference:** 200 MHz, pins G13/G12. One input buffer and a BUFG feed the DDR4 controller and the
  clock wizard, as in PYNQ's own design for this board, which is known to work.
- **Core clock:** from the clock wizard, a build parameter, 100 MHz at first. Everything of ours uses it, also the clocks of the
  PS's two AXI ports. The only clock crossing outside AMD's blocks is `mem_ok`, a level (two flip-flops).
- **Three resets.** (1) `rst_n`, when the clock wizard has locked: everything. (2) `mem_ok`, when the DDR4 controller has
  calibrated: the memory path starts. Before that the ARM's memory window answers with `0xDEADDEADDEADDEAD` instead of hanging
  the ARM. (3) the core's reset (core, CLINT, PLIC, UART, the guest's half of virtio), under the ARM's control and on after power-up.
- **Stopping a running core** can't just pull its reset: the L2 and the DDR4 controller would wait for the rest of a burst
  for ever. `rv64_axi_halt` first lets no new address through, waits until everything under way has been answered, and only then
  comes the reset. The memory path itself is never reset while it is in use.

## Addresses

| Processor | ARM | What |
|---|---|---|
| `0x0200_0000` | - | CLINT. `mtime` counts core clocks; the loader writes the real clock into the device tree |
| `0x8000_0000` - `0xEFFF_FFFF` | `0x4_8000_0000` - `0x4_EFFF_FFFF` | RAM: **1.75 GiB of the 4 GB** |
| `0xF000_0000` | | TOHOST: 1 = power off, `0x7777` = restart, anything else is an exit code. +8: a word from the ARM |
| `0xF000_1000` | | UART, 16550, 8 bytes per register: as in simulation |
| `0xF001_0000` + `0x1000` n | | virtio-mmio device n = 0..3 |
| `0xF400_0000` | | PLIC: source 1 UART, 2..5 virtio 0..3 |
| - | `0x8000_0000` (64 KiB) | control registers (`rv64_board_ctl.sv`) |

ARM address = `0x4_0000_0000` + ours. DDR4 address = ours: the lower 2 GiB of the DDR4 are unused, and 256 MiB behind the I/O addresses.
More needs physical addresses wider than 32 bits in core, page walker and L2 (Sv39 allows 56): a change to the cores, for later.

## Memory

- **Path:** L2 master (64 bits, whole 32-byte lines, 8 reads and 4 writes in flight) -> SmartConnect (clock and width) -> DDR4 controller (512 bits at
  300 MHz). A line is half a word of the controller. Expected latency: 30 to 50 core cycles at 100 MHz (estimate).
- **The ARM goes through the L2.** So there is nothing to flush, and data is coherent at every moment. `rv64_axi_split` cuts the ARM's bursts (up to 256
  beats, INCR, WRAP or FIXED, any size) at 32-byte lines, one piece at a time; `rv64_axi_merge` joins the two. The first-level
  caches don't watch the bus, so for the processor the ARM is a non-coherent device: Linux cleans and invalidates (Zicbom), and maps rings uncached
  (Svpbmt), as with `copytest`.
- **Speed of the window:** the ARM itself copies 8 bytes per access, one at a time. In simulation, with an ARM that takes no time between accesses, that gives 66 MB/s writing
  and 138 reading; the real one waits longer for each (estimate: 20 to 60 MB/s). In bursts of 256 bytes, as the DMA engine makes them, 365 and 351 MB/s
  (L2 256 KiB, 25 clocks of memory latency, 100 MHz): that is the window's limit, `rv64_axi_split` handles one 32-byte line after the other.
- **DMA (`--dma`, off by default):** a channel of the ARM's own engine (FPD GDMA) copies blocks of 256 bytes and more between the window and a 2 MiB page of the
  ARM's memory. Linux offers this engine to no program, so `platform_arm.c` uses the registers of a channel that Linux's driver knows but doesn't use, and has the
  driver keep its clock on (`power/control`). Caches are cleaned by hand (`dc civac`). Ring entries and other small things are still written by the ARM,
  after the data: every DMA write is followed by a read of its last 8 bytes. Any error, timeout or difference turns it off for good, and the ARM does the copy again.

**Ordering.** A real controller may answer reads before older writes. Checked against the AXI rules:

| Assumption | Holds? |
|---|---|
| Reads with different IDs come in any order, beats interleaved | not assumed: every ID has its own counter (`rv64_biu`) or miss register (`rv64_l2`) |
| Same ID: in order | AXI guarantees it; at most one read per ID is in flight anyway |
| A read after a write to the same address sees it | only assumed after the write's response, which AXI guarantees. The L2 holds back a read of a line whose write-back isn't confirmed |
| Write responses in order | all writes have ID 0: guaranteed |
| The slave takes a write's address without seeing its data | **was assumed by the L2, and AXI doesn't guarantee it**: it offered data only after AWREADY. With a slave that waits for WVALID first, both wait for ever. Fixed; tested with such a memory (`+mem_aw_waits`) |
| The same between our own blocks | `rv64_biu` offers address and data independently. `rv64_axi_xbar`, `rv64_axi_merge` and `rv64_axi_split` hold data back until the address is taken, so **what comes behind them must take an address without waiting for data**: `rv64_l2`, `rv64_axi_regs`, `rv64_axi_merge` and the simulated memory all do. Never put a real memory controller directly behind them, without the L2 |
| Error responses | ignored. The whole range is mapped, so none should come |

Uncached writes of the core wait for their response, so a ring's index is in memory before the doorbell rings. The ARM maps the
window as device memory: it waits for each write's response, so data is in the L2 before the interrupt.

## Devices

virtio-mmio (version 2): Linux has the drivers, the device side is software on the ARM (`rv64host`), and the registers are hardware, so the
processor never waits for software to read one. `rv64_board_ctl` holds the registers of four devices (disk, network, random numbers, one spare), seen from
both sides. Writing QueueNotify sets a bit that the ARM polls; the ARM sets the interrupt status, which goes to the PLIC until Linux acknowledges it.
What the devices are, their features and configuration space, is up to the ARM.
- The device offers `ACCESS_PLATFORM` and `ORDER_PLATFORM`: that is what makes Linux clean caches and use real fences.
- One wait remains: after a device reset, a read of `Status` waits until the ARM has let go of the old queues (at most 2^24 cycles, for
  when nobody serves).
- **The ARM sleeps until `irq_host`** (pl_ps_irq0, GIC 121), a key or a network frame. No driver of our own: PYNQ's device tree has a UIO entry `fabric` for this line (according to
  PYNQ's forum, not seen on a board). After work it looks around 50 more times before it sleeps. No such device, or three times something to do without an interrupt:
  it looks every 200 us, as it did before.

**Console:** the 16550, as in simulation, into a 2 KiB FIFO which the ARM empties. With `CTRL.CON_WAIT` the processor waits when
it is full, otherwise new bytes are lost (and counted): firmware must not hang because nobody listens.

**Boot:** the ARM writes OpenSBI, kernel, device tree and a five-instruction start-up code into memory, then sets `CTRL.RUN`. The disk stays a file on the SD card.

**For debugging:** the ARM can read the number of committed instructions, the last PC and the cycle count at any time.

## What the user needs

- A Vivado licence for the ZU48DR (Enterprise; AMD's University Program), or the 30-day trial. Without it only `check` on the free ZU7EV works: the processor
  with everything of ours around it, but no DDR4 or pins, so no bitstream.
- RealDigital's board files are not needed. The pins are in `fpga/rfsoc4x2/rfsoc4x2.xdc`, and the PS is configured by the SD card's boot loader before our bitstream comes.

## What was tested, and what wasn't

In simulation (Verilator), with the real top (`rv64_board_top`), a memory with random delays in place of the DDR4, and the ARM's real program
(`rv64host.c`) on the two AXI ports. AXI rules are checked on all three.

- **Linux from the virtio disk, both cores:** kernel, ext4 root on `/dev/vda`, console in both directions, ping over virtio-net, clean power-off. The disk image
  passes `e2fsck`, and a file of random bytes written by the processor reads back the same on the outside.
- **Restart** (in-order): a file written before `reboot` is there after it. **`attach`** (out-of-order): the ARM's program leaves in the middle of
  300 disk reads and comes back 300,000 clocks later; all are answered.
- **Ubuntu 24.04 with systemd**, image of `ubuntu-disk.sh`, 512 MiB of RAM, one run each. First boot to the login prompt:

  | Core | RTL | L2 | Clocks | At 100 MHz |
  |---|---|---|---:|---:|
  | Out-of-order, two wide | 89e2430 | 256 KiB | 1,868,503,604 | 18.7 s |
  | Out-of-order, three wide | e25f897 | 512 KiB | 1,691,863,292 | 16.9 s |
  | Out-of-order, second set of cuts for the clock | 4872a82 | 512 KiB | 1,691,355,061 | 16.9 s |
  | In-order | 8319d7a | 512 KiB | 2,384,859,079 | 23.8 s |

  Logged in on the console: no failed unit, perl, ping, a file of random bytes that reads back the same directly from the disk, checksums of 45 programs, a copy of them
  packed with `tar` and compared one by one, four processes at once: all results as in QEMU, and the disk is in order when looked at from outside.
  For 4872a82 only the login prompt is through so far, this list is still running.
  The out-of-order runs had a check in every clock for an atomic access beside a table walk (a bug fixed in 89e2430); it never fired.
  Only in QEMU, not on our processor: ssh, `apt-get`, gcc and python3, reboot, use of the swap file.
- **Block tests:** `tests/unit/test_board.py`, on both cores. Injected bugs: `python3 scripts/mutation_check.py -k board_`.
- **Yosys** accepts the top with both cores, with and without F and D.
- **The ARM's program outside simulation:** compiles for the ARM; copies and terminal tested on a PC with a file as memory. The real network interface
  (`net_open`, `net.sh`) and `load.py` have not run.
- **Interrupt and DMA:** the interrupt with the real RTL in simulation, working and dead (out-of-order; Linux with disk, ping, power-off; `dd` from the disk 66 MB/s both ways); on a PC with a socket in place of UIO. The DMA engine only
  as a stand-in (`tests/unit/zdma_standin.c`), with five kinds of faults: the data was always right. **Only the board can show:** whether the engine works as the manual
  says and reaches the window, whether PYNQ's Linux has the driver, the 2 MiB page and the UIO entry, whether cleaning the caches by hand is enough, and every speed.
- **The Vivado scripts** only with stand-ins (`tests/unit/test_vivado_scripts.py`): names, connections, addresses. Not whether AMD's blocks
  accept their settings.

**Not tested at all:** AMD's blocks (SmartConnect, DDR4 controller, PS), clocks and resets on the chip, clock speed with this top, more than 512 MiB of RAM,
Icarus with the new files.
