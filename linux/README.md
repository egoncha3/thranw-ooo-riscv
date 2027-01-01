# Linux on the simulated SoC

Two systems, on either core, in simulation, with the console on the UART:
- **BusyBox**: Linux 6.6 with a small root file system built here, without floating point, in
  64 MiB of RAM. The quick one.
- **Ubuntu 24.04**: the same kernel version with Ubuntu's own base system (`bash`, `perl`, `dpkg`,
  `apt`, ...), as published for rv64gc. Needs a core with F and D.

```
make linux                        # fetch and build kernel, firmware, root file system
make linux-boot                   # boot it on the in-order core, type into it, power off
CORE=ooo make linux-boot          # the same on the out-of-order core
L2_KB=256 make linux-boot         # with a second-level cache
```

The first build needs the network and `riscv64-linux-gnu-gcc`, `device-tree-compiler`,
`cpio`, `flex`, `bison`, `bc` and `rsync` (Ubuntu: `gcc-riscv64-linux-gnu` and packages of the
same names). Everything goes to `build/linux` (`LINUX_BUILD=` to change that).

A boot is about 60 million cycles to the prompt. The whole run below, on one CPU core each:

| | Cycles | Instructions | IPC | Time |
|---|---:|---:|---:|---:|
| In-order | 110.0 M | 89.4 M | 0.81 | 3.5 min |
| Out-of-order | 96.2 M | 88.1 M | 0.92 | 5.5 min |

(boot, `grep`, `ps`, `ls`, `md5sum` of a 1 MB program, `poweroff`; memory without wait
states. The two don't execute the same number of instructions: timer interrupts fall
differently.) Much of the boot is the kernel setting up its random numbers (BLAKE2s, ChaCha).

## Ubuntu

```
make linux                        # once: the sources and the cross compiler are used here too
make ubuntu                       # fetch Ubuntu's base system, build kernel, firmware and disk
make ubuntu-boot                  # CORE=ooo for the out-of-order core
```

- `ubuntu.sh` downloads `ubuntu-base-24.04.5-base-riscv64.tar.gz` from cdimage.ubuntu.com, checks its
  SHA-256 and turns it into an ext2 disk image of 160 MB. Nothing in it is rebuilt.
- The simulated machine has 512 MiB of RAM. Linux uses the lower half; the disk sits in the upper
  half as persistent memory (`/dev/pmem0`, used in place), so nothing has to be unpacked at boot. It
  is writable, but forgets everything at the end.
- There are no services: the base system has no `systemd`. The first process is `ubuntu-init`,
  which mounts `/proc` and friends and starts `bash`.
- To the prompt it takes 5.6 simulated seconds (56 million cycles). A session with `ls`, `perl`
  (floating point), `dpkg -l`, `apt --version` and `sha256sum` of `bash`: 320 million cycles on the
  in-order core.

## The board, and a complete Ubuntu

For the RFSoC 4x2 (`docs/board.md`): kernel with virtio devices, disks as image files, and the ARM's real program at work also in simulation.

```
linux/board.sh                                    # kernel, firmware, small BusyBox disk
linux/board.sh ubuntu                             # and Ubuntu 24.04 with systemd: 4 GB image, no root needed
linux/qemu.sh build/linux/board/ubuntu.img        # the same kernel and disk in QEMU (ssh: port 2222)
linux/qemu_talk.py build/linux/board/ubuntu.img --icount 'login: ' ubuntu ...    # types by itself; counts instructions
RAM_ADDR_WIDTH=26 linux/board_sim.sh ooo          # the board's simulator, with 512 MiB
```

- `ubuntu-disk.sh` unpacks Ubuntu's base system; its packages (systemd, udev, ssh, sudo, ...) are installed by that system itself, running in
  QEMU. First boot: ssh key and swap file.
- QEMU first, our core second: whatever works in QEMU and not here is our fault. One known difference: QEMU offers the kernel Sv57, our core Sv39.
- To the login prompt Ubuntu executes about 2.5 billion instructions (counted by QEMU, `--icount`). It was 5.0 until the kernel stopped making 256
  old-style terminals (`CONFIG_LEGACY_PTYS`), each of which systemd registered. Systemd's system call filters are about 0.3 of it, the network
  services 0.65. The first login adds 0.2 (2.7 with those terminals): systemd starts a manager for the user.
- Measured on the out-of-order core (RTL of commit 89e2430, board simulation, 256 KiB L2): 1.87 billion clocks to the login prompt, 19 s at 100 MHz; 3.20 billion
  before the terminals went.
- The simulator can save itself with the disk and go on from there (`+save=`, `+load=`, header of `board_sim.cpp`), and type a script (`+talk=`).
- The processor has no clock that knows the date. `rv64host` puts it on the kernel's command line (`systemd.clock_usec=`).

## Two processors

```
HARTS=2 linux/build.sh            # build/linux/image_smp2.hex; the system for one stays as it is
linux/qemu_smp.py                 # boots it in QEMU and runs smptest (6 s); --scale 10: more of it; --harts 1
HARTS=2 linux/board.sh            # the board's files: build/linux/board_smp2    (HARTS=2 linux/qemu.sh DISK.img)
HARTS=2 linux/ubuntu.sh           # build/linux/ubuntu/image_smp2.hex
```

- **No RTL with two cores exists yet.** What is proved: kernel, OpenSBI and our device tree start both processors in QEMU, with interrupts, timers and IPIs on both.
  `qemu_smp.py` uses our device tree with only UART, PLIC and power switch moved to QEMU's addresses.
- `kernel-smp.config` goes on top of the others. `smp-dts.py` makes the device tree for two out of the one for one: the second `cpu` node, CLINT and PLIC with
  the interrupts of both (PLIC contexts: M and S of hart 0, M and S of hart 1). For one hart the output is the input.
- `smptest.c` tests what two processors can get wrong: atomics and a lock, message passing and fences, futexes, processes with shared memory and copy on write, threads that
  move all the time, `mprotect` and `mmap` under another processor's feet (TLB shootdown), code written on one and run on the other, signals. Lines with `#` depend on timing,
  the others must be `smptest.expected`. With one processor the output is the same.
- `smptest` 9 turns the second processor off and on (as root; `CONFIG_HOTPLUG_CPU`), and runs new code from files on both, in pages that had other code before. QEMU has no I$ that could be
  out of date, so there it only shows that off and on works; the I$ is tried once two cores run in RTL.
- **`kernel-smp.patch`** is for `HARTS=2` only: it goes into a copy of the sources (`src/linux_smp`, `kernel-src.sh`). `SMP_PATCH=0 HARTS=2 linux/build.sh`: without it. The kernel for one differs from
  the one before only in its build time and build ID. It changes three things:
  1. No count of device writes in every lock (`MMIOWB`); the fence at the unlock names O instead.
  2. With one processor online, a FENCE.I for the others is skipped.
  3. A processor that comes up does a FENCE.I after it is marked online (`smp_callin()`). Linux 6.6 does only the SFENCE.VMA there, and tells only processors that are online, with or without 2.
     OpenSBI does a FENCE.I when a hart starts (`_reset_regs` in `fw_base.S`), but that is before it is marked online, and no specification promises it. The full fences before the FENCE.I in `smp_callin()` and before
     the count in `flush_icache_all()` make sure that one of the two notices the other.
- The SMP kernel with one hart also runs on our in-order core, `smptest` included.
- **What the SMP kernel costs when there is only one processor** (in-order core, one run each, from the first process to power-off; both kernels are otherwise configured the same):

  | | Kernel for one | SMP kernel | |
  |---|---:|---:|---:|
  | Ubuntu, 512 KiB L2: `ls -lR`, `dpkg -l`, `perl`, `sha256sum` (million cycles) | 215.4 | 232.8 | +8% |
  | `smptest`, no L2: hardly anything but system calls and locks | 39.9 | 59.7 | +50% |

  Measured before `kernel-smp.patch`. Why, in another Ubuntu session (`/bin/true` ten times, `ls -lR` twice, `sort`, `md5sum`; one processor, 512 KiB L2; million cycles from the first
  process on, one run each; `scripts/profile/kernel.sh`):

  | | In-order | | Out-of-order | |
  |---|---:|---:|---:|---:|
  | Kernel for one | 155.8 | | 117.4 | |
  | SMP kernel | 175.1 | +12% | 133.9 | +14% |
  | SMP kernel with `kernel-smp.patch` (its first version: without 3. and without `HOTPLUG_CPU`) | 166.3 | +7% | 128.0 | +9% |

  The kernel for one happened to spend about 3 million more on random numbers at boot; without those the patched kernel costs +9% and +12%, the unpatched one +15% and +18%.
  User programs cost the same. Extra cycles by cause, in-order / out-of-order:

  | Cause | Before | With the patch | What cuts it |
  |---|---:|---:|---|
  | Spin locks: nothing on one processor, now a call, an atomic, a fence, and a count of device writes (`MMIOWB`) longer than the lock itself | 7.5 / 7.4 | 3.9 / 4.7 | the patch drops the count; a faster atomic |
  | Scheduler: load per task and queue, for spreading tasks | 4.8 / 4.0 | 5.0 / 4.2 | nothing found |
  | Firmware: FENCE.I for the other processor goes through OpenSBI, at each new page of code (1,742 times) | 4.3 / 3.7 | 0.1 / 0.1 | the patch, **only while one processor is online** |
  | RCU for several processors | 2.1 / 1.2 | 1.9 / 1.2 | nothing found |

  By instruction: atomics, LR/SC and fences cost the kernel 2.0 / 2.7 million more than in the kernel for one. All of them together are 5.5 / 6.7 million, 3% and 5% of the
  time: the most that faster ones could give here. An atomic takes about 7 cycles on both cores, waiting for older instructions included.

## What runs

This is the BusyBox system. Ubuntu differs in the device tree (F and D, more RAM, the disk), the
kernel's configuration (`kernel-ubuntu.config` on top) and the root file system.


| Address | What | File |
|---|---|---|
| `0x8000_0000` | OpenSBI 1.5.1, `fw_jump`: machine-mode firmware, with the device tree built in | |
| `0x8020_0000` | Linux 6.6.60, `tinyconfig` plus `kernel.config` | `kernel.config` |
| `0x8220_0000` | the device tree, copied there by OpenSBI | `rv64-sim.dts` |
| `0x8240_0000` | root file system (initramfs): BusyBox 1.36.1, static, with musl 1.2.4 | `init`, `applets` |
| `0x0200_0000` | CLINT: timer and software interrupt, used by OpenSBI | `rtl/rv64_clint.sv` |
| `0xF000_1000` | UART, 16550 register set, 8 bytes per register | `rtl/rv64_uart.sv` |
| `0xF400_0000` | PLIC: UART interrupts to supervisor mode | `rtl/rv64_plic.sv` |
| `0xF000_0000` | TOHOST: `poweroff` writes 1 here, which ends the simulation | |

- `build.sh` builds it all, `build.sh image` only packs `image.hex` again (after a change
  to `init`, `applets` or the device tree).
- `sim.sh` builds the simulator: Verilator with a C++ main program (`sim_main.cpp`), no cocotb.
  300-700 kHz. It has no commit checker: a wrong result would show as a crash, a hang or wrong output.
- Simulator options: `+hex=`, `+max=` cycles, `+type='ls\npoweroff -f\n'` types a line at each
  prompt. `kill -USR1` prints the cycle count and the last 16 PCs.

## Devices that access memory themselves

The simulated system has one: it copies doublewords behind the caches (`0xF000_2000`). At boot, our
driver `copytest.c` uses it through Linux's DMA functions, with cached buffers (the kernel
cleans and invalidates them: Zicbom) and with an uncached one (Svpbmt), and then once without any of that:

    copytest f0002000.copy: 8 rounds of 64 words. Wrong words: 0 with cached buffers, 0 with uncached
    ones (512 if the kernel ignores the caches)

The second-level cache changes none of this: devices go through it, and Linux needn't know about it.

A device needs `dma-noncoherent;` in the device tree, and the CPU node `riscv,cbom-block-size = <32>`,
`zicbom` and `svpbmt`: OpenSBI then allows S mode to use them (`menvcfg`).

## For the board: disk and network

`make board-linux` builds the images for the RFSoC 4x2 (kernel with virtio, firmware, device tree, a small ext4 disk), and
`make board-boot` boots them on the board's top (`rv64_board_top`) in simulation, on either core (`CORE=`). The ARM's
program (`fpga/rfsoc4x2/host/rv64host.c`) is compiled into the simulator, so the files, the program and the RTL are the ones the board will get. The root is
`/dev/vda`, a file on the ARM's side, and the simulator answers pings at 10.0.0.1. Design: `docs/board.md`.

## Doom, as a measurement

`linux/doom/doom.sh` builds Chocolate Doom's engine without a screen (`linux/doom/headless.c`) and a disk with it and the free data of Freedoom; engine
and data come from Ubuntu's archive and stay in `build/doom`. Out-of-order core with 256 KiB L2 in the board simulation, `-timedemo demo1`, 320x200,
each frame also converted to 32-bit colours:

| | |
|---|---|
| frames 51 to 250 | 2.37 million clocks, 2.32 million instructions each, IPC 0.98 |
| at 100 MHz | 42 frames per second (groups of 10 frames: 38 to 49) |
| at 130 MHz | at most 55: calculated from the same clocks, but memory doesn't get faster with the clock |
| the first 40 frames | the screen wipe; Doom's own timer paces it, so it measures nothing |

The last picture is the same as in QEMU, bit for bit. Doom itself moves at 35 steps per second. Without sound, and nothing has shown the picture yet.

**A picture on the real board**, the simplest way (planned, not built): reserve 1 MiB of the shared memory in the device tree and describe it as a
`simple-framebuffer`; Linux on our core then has `/dev/fb0` (the kernel needs `CONFIG_FB_SIMPLE`), and Doom copies each frame there, 256 KB. The ARM reads
memory through the L2 but doesn't see the L1 data cache, so the area must be mapped uncached or cleaned after each frame (Zicbom, as for the disk). On the
ARM side a small program copies it, enlarged, to the ARM's own screen on the DisplayPort output, or sends it over the network to a browser: at 35 frames
per second that is 9 MB/s uncompressed. The network way needs no screen driver and is the better first step. Keys go the other way through the console.

## Not there yet

- Storage and network in `rv64_soc`. The top for the board has them (below).
- More than about 1.75 GB of address space for RAM.
- `systemd` and services: untried. The kernel here is a small one (`tinyconfig` plus what is listed).
