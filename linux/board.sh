#!/bin/bash
# Linux for the RFSoC 4x2 (docs/board.md), into build/linux/board: firmware.bin, Image, board.dtb and a disk.
#
#   linux/board.sh              kernel, firmware and a small disk with BusyBox (disk.img, 16 MB)
#   linux/board.sh ubuntu [MB]  also ubuntu.img: Ubuntu 24.04's base system, ready for the network (default 2000 MB)
#
# The same files run on the board and in simulation (make board-linux).
# Needs what build.sh needs, and e2fsprogs.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${LINUX_BUILD:-$here/../build/linux}; mkdir -p "$out/board"; out=$(cd "$out" && pwd); b=$out/board
jobs=${JOBS:-$(nproc)}
x=riscv64-linux-gnu-

[ -e "$out/initrd.cpio" ] || "$here/build.sh"                    # (sources, BusyBox)

# --- kernel
k="make -s -C $out/src/linux ARCH=riscv CROSS_COMPILE=$x O=$out/kb_board"
mkdir -p "$out/kb_board"
if [ ! -e "$out/kb_board/.config" ] || [ "$here/kernel-board.config" -nt "$out/kb_board/.config" ]; then
    $k tinyconfig
    (cd "$out/src/linux" && ./scripts/kconfig/merge_config.sh -m -O "$out/kb_board" "$out/kb_board/.config" \
        "$here/kernel.config" "$here/kernel-ubuntu.config" "$here/kernel-board.config" > /dev/null)
    $k olddefconfig
fi
$k -j"$jobs" Image
cp "$out/kb_board/arch/riscv/boot/Image" "$b/Image"

# --- firmware: gets the device tree from the start-up code (rv64host), 512 KiB above it
make -s -C "$out/src/opensbi" CROSS_COMPILE=$x PLATFORM=generic PLATFORM_RISCV_XLEN=64 \
    PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei PLATFORM_RISCV_ABI=lp64 FW_TEXT_START=0x80080000 FW_JUMP=y \
    FW_JUMP_ADDR=0x80200000 FW_JUMP_FDT_ADDR=0x82200000 O="$out/ob_board" -j"$jobs"
cp "$out/ob_board/platform/generic/firmware/fw_jump.bin" "$b/firmware.bin"

# --- device tree, with room for a longer command line
args="earlycon=sbi console=ttyS0 root=/dev/vda rw rootwait init=/init"
awk -v a="\"$args\"" '{ sub(/BOOTARGS/, a) } 1' "$here/rv64-board.dts" | dtc -q -I dts -O dtb -o "$b/board.dtb" -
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

# --- Ubuntu: as in ubuntu.sh, but bigger, ext4 with a journal, and with the network set up
u=$out/ubuntu
[ -e "$u/disk.img" ] || "$here/ubuntu.sh"
size=${2:-2000}
r=$b/ubuntu; rm -rf "$r" "$b/ubuntu.img"; mkdir -p "$r"
tar=$(ls "$u"/ubuntu-base-*-riscv64.tar.gz)
run tar xzf "$tar" -C "$r" --exclude='./dev/*' --exclude='dev/*'
run install -m 755 "$here/ubuntu-init" "$r/init"
echo "nameserver 1.1.1.1" > "$r/etc/resolv.conf"
run mke2fs -q -t ext4 -b 4096 -L ubuntu -d "$r" "$b/ubuntu.img" "${size}M"
tar tvzf "$tar" | sed -nE 's/^l.* [0-9]{2}:[0-9]{2} (\.\/)?(.*) -> (\/.*)$/\2 \3/p' | while read -r name target; do
    [ -L "$r/$name" ] || printf 'rm /%s\nsymlink /%s %s\n' "$name" "$name" "$target"
done > "$b/links.cmd"
debugfs -w -f "$b/links.cmd" "$b/ubuntu.img" > "$b/links.log" 2>&1
e2fsck -fn "$b/ubuntu.img" > /dev/null
