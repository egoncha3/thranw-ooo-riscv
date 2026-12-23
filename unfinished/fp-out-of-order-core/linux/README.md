# Linux on the simulated SoC

Boots Linux 6.6 to a BusyBox shell on either core, in simulation. No floating point,
64 MiB of RAM, the console on the UART.

```
make linux                        # fetch and build kernel, firmware, root file system
make linux-boot                   # boot it on the in-order core, type into it, power off
CORE=ooo make linux-boot          # the same on the out-of-order core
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

## What runs

| Address | What | File |
|---|---|---|
| `0x8000_0000` | OpenSBI 1.5.1, `fw_jump`: machine-mode firmware, with the device tree built in | |
| `0x8020_0000` | Linux 6.6.60, `tinyconfig` plus `kernel.config` | `kernel.config` |
| `0x8220_0000` | the device tree, copied there by OpenSBI | `rv64-sim.dts` |
| `0x8240_0000` | root file system (initramfs): BusyBox 1.36.1, static, with musl 1.2.4 | `init`, `applets` |
| `0x0200_0000` | CLINT: timer and software interrupt, used by OpenSBI | `rtl/rv64_clint.sv` |
| `0xF000_1000` | UART, 16550 register set, 8 bytes per register | `rtl/rv64_uart.sv` |
| `0xF000_0000` | TOHOST: `poweroff` writes 1 here, which ends the simulation | |

- `build.sh` builds it all, `build.sh image` only packs `image.hex` again (after a change
  to `init`, `applets` or the device tree).
- `sim.sh` builds the simulator: Verilator with a C++ main program (`sim_main.cpp`), no cocotb.
  300-700 kHz. It has no commit checker: a wrong result would show as a crash, a hang or wrong output.
- Simulator options: `+hex=`, `+max=` cycles, `+type='ls\npoweroff -f\n'` types a line at each
  prompt. `kill -USR1` prints the cycle count and the last 16 PCs.

## Not there yet

- **Interrupt controller.** Linux polls the UART from its timer, 100 times a second. That needs
  no interrupt, but the 16-byte receive FIFO overflows if more arrives in between.
- **Floating point.** The C library and BusyBox are built without. Ready-made distributions
  need F and D.
- Storage, network, more than about 1.75 GB of address space for RAM.
