# The first day with the RFSoC 4x2

From the unopened box to Linux on our processor, in small steps. Each says what to type, what should appear, and
what to check if it doesn't. Don't skip: every step relies on the one before. How it works inside: `docs/board.md`.

**Nothing here has been on a real board yet.** The processor, the ARM's program and Linux run in simulation. Vivado has been through step 2a (on
another chip, a ZU7EV: 100.8 MHz, 91,389 LUTs, 73 block RAMs), but not through `build.tcl`, which was only tried with stand-ins for
Vivado's commands. Expect its first run to complain about something.

Three places: **[Windows]** the computer with Vivado, **[Linux]** any Linux (WSL on the same computer will do), **[board]** a
terminal on the board.

## The checklist

Tick off from top to bottom; go on only when the middle column is on the screen. The steps below say what to type and what to do if it isn't there.

**Weeks or days before** (the computer needs hours for this, you only minutes)

| | Done when | Step |
|---|---|---|
| [ ] | Vivado 2025.1 lists the chip `xczu48dr-ffvg1517-2-e`, and the licence is installed | 1 |
| [ ] | `The block design is complete and valid.` | 2b |
| [ ] | `rv64.bit` and `rv64.hwh` are there, without a warning about timing | 2c |
| [ ] | two spare bitstreams: `mhz=50`, and `core=inorder` (to find out later *what* is wrong, if something is) | 2d |
| [ ] | `rv64board.tar.gz` is there | 3 |
| [ ] | on the table: the board with its own power supply, SD card (16 GB or more, with PYNQ's image for the RFSoC 4x2), USB 3.0 micro-B cable, a second micro USB cable, if possible a network cable to the router | 4 |

**The day itself** (about two hours if all goes well; don't start with Ubuntu)

| | Done when | Step | Without it, stop: |
|---|---|---|---|
| [ ] | PYNQ's web page opens, one of its own notebooks runs | 4 | the board itself isn't working yet |
| [ ] | `rv64host` is built on the board | 5 | |
| [ ] | `rv64.bit is loaded`; LED 0 blinks, LED 1 is on | 6 | LED 0 dark: no further command, it would hang the board |
| [ ] | `processor: out-of-order ... measured 100.0 MHz`, `memory: calibrated` | 7 | |
| [ ] | five times `good` | 8 | Linux can't work on a memory with errors |
| [ ] | what you type comes back | 9 | |
| [ ] | a prompt `~ #` from Linux on our processor. **Take a picture!** | 10 | |
| [ ] | `3 packets transmitted, 3 packets received` | 11 | |
| [ ] | `speed` has printed its three results: write them down | 12 | (Linux works without) |
| [ ] | `rv64 login:` | 13 | |

**Three habits that help:**
- Keep everything that is printed: on the board start with `script -a day1.log`, `exit` ends the recording.
- Change one thing at a time, and write down which bitstream is loaded.
- If a command hangs so that not even Ctrl-C works, the ARM itself waits for an answer that doesn't come. Nothing is broken: power off, wait ten
  seconds, power on, go back to step 6. Files that were being written may be lost, so shut down with `sudo poweroff` whenever the board still listens.

## Before the board arrives

**1. Vivado [Windows].** Version 2025.1 with the devices "Zynq UltraScale+ RFSoC". The ZU48DR needs a **licence** (the free edition
doesn't include it): AMD's University Program, or a trial licence from AMD's licence site. Without one, only step 2a works.

**2. The repository [Windows]** goes near the root of the drive, for example `C:\rv64`: Vivado can't handle paths over 260 characters. In
"Vivado 2025.1 Tcl Shell":

```
cd C:/rv64
```

a) Without the licence: does the whole design fit and reach its clock, apart from DDR4 and pins? (about as long as earlier runs, 1 to 2 hours)
```
vivado -mode batch -source fpga/vivado/timing.tcl -tclargs top=board mhz=100
```
Expected at the end: a line with the clock in MHz, at least 100, and the size.

b) With the licence, first only the block design (minutes). This is where mistakes in the script show up:
```
vivado -mode batch -source fpga/rfsoc4x2/build.tcl -tclargs stop=bd
```
Expected: `The block design is complete and valid.`

c) The bitstream (2 to 4 hours, a guess):
```
vivado -mode batch -source fpga/rfsoc4x2/build.tcl
```
Expected: `Copy these two to the board: .../rv64.bit, .../rv64.hwh`, and no `WARNING: timing is NOT met`.

If it stops with an error: send `vivado.log`, and `runme.log` from the folder it names. If timing isn't met: `mhz=80`.
The smaller in-order core (`core=inorder`) is a good second bitstream: if one works and the other doesn't, we know where to look.

d) Two spares, for the day when something doesn't work (each as long as c; they go into folders of their own):
```
vivado -mode batch -source fpga/rfsoc4x2/build.tcl -tclargs mhz=50
vivado -mode batch -source fpga/rfsoc4x2/build.tcl -tclargs core=inorder
```
If the 50 MHz one works and the 100 MHz one doesn't, it is timing. If the in-order one works and the other doesn't, it is the core. If none
works, it is what they share: clock, memory, pins, the ARM's ports.

**3. Linux [Linux].** `make board-files` builds kernel, firmware, a small disk, and packs them with the ARM's program into `build/rv64board.tar.gz`.
Needs `gcc-riscv64-linux-gnu device-tree-compiler e2fsprogs flex bison bc libssl-dev` and about 4 GB. 10 to 30 minutes.

## Day one

**4. The board by itself.** Fan and power supply on, SD card with RealDigital's PYNQ image in, boot switch at `SD`, USB cable
from the port for the network (USB 3.0 micro) to the computer. Touch something metal that is earthed first,
and touch the board only at its edges. Nothing else is plugged in: no antennas, no extension boards. Power on.
- Expected: after a minute or two `http://192.168.3.1/lab` opens in a browser; password `xilinx`.
- If not: a second cable to the other micro USB port (UART/JTAG), a serial terminal at 115200 8N1: the ARM's boot messages. No
  messages: SD card (rewrite it with the image from www.rfsoc-pynq.io), boot switch.
- Try one of the notebooks that come with it. If those don't work, ours won't either.

**5. Copy our files [Windows].**
```
scp rv64board.tar.gz rv64.bit rv64.hwh xilinx@192.168.3.1:
ssh xilinx@192.168.3.1
```
and then, **[board]**:
```
tar xzf rv64board.tar.gz && mv rv64.bit rv64.hwh rv64board/ && cd rv64board && make
```
Expected: a program `rv64host`, no errors.

**6. Load the bitstream [board].**
```
sudo bash -c 'source /etc/profile.d/pynq_venv.sh; python3 load.py rv64.bit'
```
- Expected: `rv64.bit is loaded`. White LED 0 blinks (about 1.5 times a second), LED 1 is on.
- LED 0 dark: our clock doesn't run. **Then don't go on**: the ARM would hang at its first access (power off and on helps).
  It means the 200 MHz clock of the DDR4 or the clock wizard: check the reports for the clock `sys_clk_ddr4`.
- LED 0 blinks, LED 1 dark: the DDR4 didn't calibrate. Step 7 still works, step 8 doesn't.
- An error from Python: `dmesg | tail`.

**7. A register [board].** `sudo ./rv64host status`
- Expected:
  ```
  processor: out-of-order, F and D, L2 512 KiB, built for 100.0 MHz, measured 100.0 MHz
  memory: calibrated
    running no, ...
  ```
- `no processor at the control registers`: wrong bitstream, or the addresses in the block design. The terminal hangs: no clock, or the
  ARM's port isn't connected; switch off and on.
- Measured differs from built: the clock wizard's settings. Linux's clock would be wrong, nothing else.

**8. Memory, hello [board].** `sudo ./rv64host test`
- Expected, in this order, a line each: `registers: good`, `memory from the ARM: good`, `hello from the RISC-V processor`, `hello: good`,
  `memory from the processor: good`. A minute or less.
- Memory from the ARM fails: it doesn't involve the core. Always the same bits: a pin of the DDR4. Random: timing (is it met?) or calibration.
  Only above some address: size or address map. Try `test 16`.
- Hello fails, memory was good: the line beneath says how many instructions ran and the last PC. 0 instructions: core still in reset or
  its first fetch never returned. Around `0x80000000`: it runs, but the console or `TOHOST` doesn't answer.
- Memory from the processor fails: it prints the address. Try the in-order bitstream, and `mhz=50`.

**9. The console [board].** `sudo ./rv64host hello`, type something: it comes back. `q` ends it.

**10. Linux [board].** `sudo ./rv64host boot -v`
- Expected: OpenSBI's banner at once, kernel messages, and after a few seconds a prompt `~ #`. (In simulation it takes 0.35 s of the
  processor's time.) `poweroff -f` ends it, `Ctrl-]` leaves it running (`sudo ./rv64host attach` to come back: nobody
  serves its disk in between). `-v` also counts interrupts at the end: more than 0 means that the ARM sleeps while there is nothing to do.
- Nothing at all: `sudo ./rv64host status` in a second terminal, twice. PC moves: it runs, look for the address in the kernel's `System.map`.
- Stops after OpenSBI: device tree or kernel address. `--append "earlycon=sbi console=ttyS0 loglevel=8 root=/dev/vda rw init=/init"`.
- `VFS: Unable to mount root`: the disk. `-v` counts its requests at the end. 
- Try in it: `cat /proc/cpuinfo`, `cat /proc/interrupts`, `dd if=/dev/vda of=/dev/null bs=1M count=16`.

**11. Network [board].** `sudo ./net.sh`, then `sudo ./rv64host boot --net rv0`, and in our Linux:
```
ifconfig eth0 10.0.0.2 up; ping -c 3 10.0.0.1
```
To the internet as well: `route add default gw 10.0.0.1; ping -c 3 1.1.1.1` (needs the board's own network connection).

**12. How fast are copies, does the interrupt come? [board]** End our Linux first (`poweroff -f`), then `sudo ./rv64host speed`
- Expected, with other numbers:
  ```
  one register access: 0.20 us
  ARM  4 MiB: write 40.0 MB/s, read 30.0 MB/s; 4 KiB written in 100.0 us
  DMA  4 MiB: write 250.0 MB/s, read 250.0 MB/s; 4 KiB written in 20.0 us
  interrupt: arrives, 50.0 us after the processor's start
  ```
  These numbers are guesses; finding the real ones is the purpose. The window itself can't do more than about 365 MB/s at 100 MHz (simulation).
- **DMA good:** from now on `--dma` after every `boot`: big copies for disk and network are then done by the ARM's DMA engine. It compares its first
  copies with what the ARM sees, and gives up by itself if something is wrong (`no DMA: ... The ARM copies by itself`): slower, but right.
- `no DMA: Linux has no free channel`: `ls /sys/bus/platform/drivers/xilinx-zynqmp-dma/` is empty: PYNQ's Linux doesn't run the engine. Go on without.
- `no DMA: no 2 MiB page`: right after the board's start there is one. Go on without, or restart the board.
- The terminal hangs at the line `DMA`: the engine's registers don't answer. Power off and on, and don't use `--dma`. Please report it.
- `interrupt: no UIO device for it`: `cat /sys/class/uio/uio*/name` should show `fabric`. If not: `cat /proc/cmdline` lacks `uio_pdrv_genirq.of_id=generic-uio`, or PYNQ's
  device tree has no such entry. Not needed: `rv64host` then looks for work every 200 us by itself. The same with `doesn't arrive`.
- Compare in our Linux, with and without `--dma`: `dd if=/dev/vda of=/dev/null bs=1M count=16` (the second time, when the file is in the ARM's memory. The
  first time the SD card is the limit).

**13. Ubuntu.** A complete one: systemd, ssh, sudo, `apt`. Do steps 10 and 11 first.

a) **[Linux]** `linux/board.sh ubuntu` makes `build/linux/board/ubuntu.img` (4 GB, 650 MB of it used). About 5 minutes; also needs
`qemu-system-misc` and `fakeroot`, but no root. Packages you want from the start: `PACKAGES="gcc make" linux/board.sh ubuntu`. Try it without
the board: `linux/qemu.sh build/linux/board/ubuntu.img`.

b) To the board, without copying 4 GB: `zstd build/linux/board/ubuntu.img`, copy `ubuntu.img.zst`, and there `zstd -d --sparse ubuntu.img.zst`.

c) **[board]** `sudo ./net.sh`, then `sudo ./rv64host boot -v --net rv0 --disk ubuntu.img` (and `--dma`, if step 12 was good)
- Expected: kernel messages, then many lines with a green `OK`, then `rv64 login:`. User `ubuntu`, password `ubuntu`: change it with `passwd`.
- Patience: about 2.5 billion instructions to the login, **19 seconds at 100 MHz in simulation (the real memory may differ)**. The first boot
  also makes the ssh key and a swap file of 512 MB.
- Then: `systemctl --failed` (nothing), `date` (the ARM's), `ping -c 3 10.0.0.1`, `sudo apt update` (needs the board's own network connection).
- ssh from the board: `ssh ubuntu@10.0.0.2`; from your computer through the board: `ssh -J xilinx@<board> ubuntu@10.0.0.2`.
- The end: `sudo poweroff`. The disk is the file `ubuntu.img`: don't unload the processor before Ubuntu is down, and keep a copy.
- `A start job is running for ...` is only slowness: the limits are set to minutes. A red `FAILED`: `systemctl status <name>`, `journalctl -b -p warning`.

**14. Faster than 100 MHz.** `mhz=` of `build.tcl` sets the clock; the ARM's program reads it back and tells Linux. For the default bitstream first look
at `summary.txt`: what Vivado has left over at 100 MHz says what to try next. `mhz=110 effort=high`, and further in steps of 10. Vivado's result
for the board top on another chip (ZU7EV; `fpga/README.md` on main): 119.7 MHz with the second memory port, 126.8 without, one run each. So 110 is likely, 120 is the edge. A bitstream
with `WARNING: timing is NOT met` may well seem to work and then calculate wrongly: not for use. Boot times shrink a little less than the clock
grows, because the DDR4 doesn't get faster.

## If you're stuck

Send: `vivado.log`, the reports beside `rv64.bit` (`summary.txt`, `timing.txt`, `drc.txt`), the output of `sudo ./rv64host status` (twice), and what
the terminal showed. `sudo ./rv64host stop` puts the processor back into reset; loading the bitstream again resets everything of ours.

## Files

| | |
|---|---|
| `build.tcl` | Vivado: block design, bitstream, reports. Options in its header |
| `rfsoc4x2.xdc` | pins, with their sources |
| `rv64_board.v` | the processor as Vivado's block design sees it (inside: `rtl/rv64_board_top.sv`) |
| `host/rv64host.c`, `platform_arm.c` | the ARM's program |
| `host/load.py`, `net.sh` | loads the bitstream; the network interface |
| `host/programs/` | hello, memory test, start-up code (`pack.py` makes `programs.h`) |

**Not found, or not certain:**
- Which DDR4 chips the boards on sale have: the schematic says MT40A512M16LY-062E, PYNQ's design uses the setting MT40A1G16RC-062E. We take
  PYNQ's, which runs on real boards, and use only addresses below 4 GB. Look at the chips beside the FPGA if memory fails.
- Whether the trial licence covers the ZU48DR.
