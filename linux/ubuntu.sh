#!/bin/bash
# Ubuntu 24.04's base system (its own binaries, rv64gc) on the simulated SoC.
#
#   linux/ubuntu.sh           fetch, build kernel, firmware and disk, make ubuntu/image.hex
#   linux/ubuntu.sh image     only build the disk and pack the image again
#
# HARTS=2: for two processors: kernel with SMP, device tree for both, ubuntu/image_smp2.hex.
#
# The disk is an ext2 file system in the upper half of 512 MiB of RAM, which Linux uses in
# place as persistent memory (/dev/pmem0): nothing has to be unpacked at boot.
# Needs a core with F and D.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${LINUX_BUILD:-$here/../build/linux}; mkdir -p "$out/ubuntu"; out=$(cd "$out" && pwd); u=$out/ubuntu
jobs=${JOBS:-$(nproc)}
x=riscv64-linux-gnu-
harts=${HARTS:-1}; [ "$harts" = 1 ] && s= || s=_smp$harts
rel=https://cdimage.ubuntu.com/ubuntu-base/releases/24.04/release
tar=ubuntu-base-24.04.5-base-riscv64.tar.gz

[ -e "$out/src/opensbi" ] && [ -e "$out/src/linux" ] || "$here/build.sh"      # (fetches the sources)

if [ ! -e "$u/$tar" ]; then
    curl -sfL --retry 3 -o "$u/$tar.part" "$rel/$tar"
    want=$(curl -sfL "$rel/SHA256SUMS" | grep "$tar" | cut -d' ' -f1)
    [ "$(sha256sum "$u/$tar.part" | cut -d' ' -f1)" = "$want" ] || { echo "$tar: wrong checksum"; exit 1; }
    mv "$u/$tar.part" "$u/$tar"
fi

if [ "${1:-all}" = all ]; then
    . "$here/kernel-src.sh"
    k="make -s -C $ksrc ARCH=riscv CROSS_COMPILE=$x O=$out/kb_ub$s"
    mkdir -p "$out/kb_ub$s"
    if [ ! -e "$out/kb_ub$s/.config" ] || { [ -n "$s" ] && [ "$here/kernel-smp.config" -nt "$out/kb_ub$s/.config" ]; }; then
        $k tinyconfig
        (cd "$ksrc" && ./scripts/kconfig/merge_config.sh -m -O "$out/kb_ub$s" "$out/kb_ub$s/.config" \
            "$here/kernel.config" "$here/kernel-ubuntu.config" ${s:+"$here/kernel-smp.config"} > /dev/null)
        $k olddefconfig
    fi
    $k -j"$jobs" Image
fi

# --- disk: owners and modes come from the tar file (fakeroot where not root)
root=$u/rootfs; rm -rf "$root" "$u/disk.img"; mkdir -p "$root"
run() { if [ "$(id -u)" = 0 ]; then "$@"; else fakeroot -i "$u/owners" -s "$u/owners" "$@"; fi; }
[ "$(id -u)" = 0 ] || : > "$u/owners"
run tar xzf "$u/$tar" -C "$root" --exclude='./dev/*' --exclude='dev/*'
run install -m 755 "$here/ubuntu-init" "$root/etc/rv64-init"
run mke2fs -q -t ext2 -b 4096 -L ubuntu -d "$root" "$u/disk.img" 160M
# Links to absolute paths: some systems' tar doesn't create them (they would point into the
# host), so whatever is missing is made inside the image, where they belong
tar tvzf "$u/$tar" | sed -nE 's/^l.* [0-9]{2}:[0-9]{2} (\.\/)?(.*) -> (\/.*)$/\2 \3/p' | while read -r name target; do
    [ -L "$root/$name" ] || printf 'rm /%s\nsymlink /%s %s\n' "$name" "$name" "$target"
done > "$u/links.cmd"
debugfs -w -f "$u/links.cmd" "$u/disk.img" > "$u/links.log" 2>&1
e2fsck -fn "$u/disk.img" > /dev/null

# --- device tree: F and D, more RAM, the disk
sed -e "s/linux,initrd-.*//" -e 's/bootargs = ".*"/bootargs = "earlycon=sbi console=ttyS0 lpj=50000 root=\/dev\/pmem0 rw init=\/etc\/rv64-init"/' \
    -e 's/rv64imac_/rv64imafdc_/' -e 's/"i", "m", "a", "c"/"i", "m", "a", "f", "d", "c"/' \
    -e 's/reg = <0x0 0x80000000 0x0 0x4000000>/reg = <0x0 0x80000000 0x0 0x10000000>/' \
    -e 's/^\tsoc {/\tdisk@90000000 {\n\t\tcompatible = "pmem-region";\n\t\treg = <0x0 0x90000000 0x0 0x10000000>;\n\t\tvolatile;\n\t};\n\n\tsoc {/' \
    <(python3 "$here/smp-dts.py" "$harts" < "$here/rv64-sim.dts") > "$u/ubuntu$s.dts"
dtc -q -I dts -O dtb -o "$u/ubuntu$s.dtb" "$u/ubuntu$s.dts"
make -s -C "$out/src/opensbi" CROSS_COMPILE=$x PLATFORM=generic PLATFORM_RISCV_XLEN=64 \
    PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei PLATFORM_RISCV_ABI=lp64 FW_TEXT_START=0x80000000 FW_JUMP=y \
    FW_JUMP_ADDR=0x80200000 FW_JUMP_FDT_ADDR=0x82200000 FW_FDT_PATH="$u/ubuntu$s.dtb" O="$out/ob_ub$s" -j"$jobs"
python3 "$here/pack.py" "$u/image$s.hex" \
    0x80000000 "$out/ob_ub$s/platform/generic/firmware/fw_jump.bin" \
    0x80200000 "$out/kb_ub$s/arch/riscv/boot/Image" \
    0x90000000 "$u/disk.img"
