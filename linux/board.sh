#!/bin/bash
# Linux for the RFSoC 4x2 (docs/board.md), into build/linux/board: firmware.bin, Image, board.dtb and a disk.
#
#   linux/board.sh              kernel, firmware and a small disk with BusyBox (disk.img, 16 MB)
#   linux/board.sh ubuntu [MB]  also ubuntu.img: a complete Ubuntu 24.04 with systemd (ubuntu-disk.sh; default 4000 MB)
#
# HARTS=2: for two processors: kernel with SMP, device tree for both; the files go to build/linux/board_smp2.
#
# The same files run on the board and in simulation (make board-linux).
# Needs what build.sh needs, and e2fsprogs.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${LINUX_BUILD:-$here/../build/linux}; mkdir -p "$out"; out=$(cd "$out" && pwd)
harts=${HARTS:-1}; [ "$harts" = 1 ] && s= || s=_smp$harts
b=$out/board$s; mkdir -p "$b"
jobs=${JOBS:-$(nproc)}
x=riscv64-linux-gnu-

[ -e "$out/initrd.cpio" ] || "$here/build.sh"                    # (sources, BusyBox)

# --- kernel
. "$here/kernel-src.sh"
k="make -s -C $ksrc ARCH=riscv CROSS_COMPILE=$x O=$out/kb_board$s"
mkdir -p "$out/kb_board$s"
if [ ! -e "$out/kb_board$s/.config" ] || [ "$here/kernel-board.config" -nt "$out/kb_board$s/.config" ] ||
   { [ -n "$s" ] && [ "$here/kernel-smp.config" -nt "$out/kb_board$s/.config" ]; }; then
    $k tinyconfig
    (cd "$ksrc" && ./scripts/kconfig/merge_config.sh -m -O "$out/kb_board$s" "$out/kb_board$s/.config" \
        "$here/kernel.config" "$here/kernel-ubuntu.config" "$here/kernel-board.config" ${s:+"$here/kernel-smp.config"} > /dev/null)
    $k olddefconfig
fi
$k -j"$jobs" Image
cp "$out/kb_board$s/arch/riscv/boot/Image" "$b/Image"

# --- firmware: gets the device tree from the start-up code (rv64host), 512 KiB above it
make -s -C "$out/src/opensbi" CROSS_COMPILE=$x PLATFORM=generic PLATFORM_RISCV_XLEN=64 \
    PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei PLATFORM_RISCV_ABI=lp64 FW_TEXT_START=0x80080000 FW_JUMP=y \
    FW_JUMP_ADDR=0x80200000 FW_JUMP_FDT_ADDR=0x82200000 O="$out/ob_board$s" -j"$jobs"
cp "$out/ob_board$s/platform/generic/firmware/fw_jump.bin" "$b/firmware.bin"

# --- device tree, with room for a longer command line
args="earlycon=sbi console=ttyS0 root=/dev/vda rw rootwait init=/init"
awk -v a="\"$args\"" '{ sub(/BOOTARGS/, a) } 1' <(python3 "$here/smp-dts.py" "$harts" < "$here/rv64-board.dts") | dtc -q -I dts -O dtb -o "$b/board.dtb" -
python3 - "$b/board.dtb" <<'PY'
import subprocess, sys
f = sys.argv[1]                                  # (dtc can't pad a string: fdtput can write any bytes)
args = subprocess.run(["fdtget", f, "/chosen", "bootargs"], capture_output=True, text=True, check=True).stdout.strip()
data = args.encode() + bytes(512 - len(args))
subprocess.run(["fdtput", "-t", "bx", f, "/chosen", "bootargs", *(f"{c:x}" for c in data)], check=True)
PY

# --- the small disk
run() { if [ "$(id -u)" = 0 ]; then "$@"; else fakeroot -i "$b/owners" -s "$b/owners" "$@"; fi; }
[ "$(id -u)" = 0 ] || : > "$b/owners"
r=$b/rootfs; rm -rf "$r" "$b/disk.img"; cp -a "$out/rootfs" "$r"
for a in ifconfig route ping dd sync mount umount reboot wget nc httpd udhcpc hostname cmp; do [ -L "$r/bin/$a" ] || ln -s busybox "$r/bin/$a"; done
run mke2fs -q -t ext4 -O ^has_journal -b 4096 -L busybox -d "$r" "$b/disk.img" 16M
[ "${1:-}" = ubuntu ] || exit 0

# --- Ubuntu
"$here/ubuntu-disk.sh" "$b/ubuntu.img" "${2:-4000}"
