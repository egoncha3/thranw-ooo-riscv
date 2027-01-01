#!/bin/bash
# Builds everything needed to boot Linux on the simulated SoC, into build/linux:
# kernel, OpenSBI, and a BusyBox root file system (musl, no floating point).
#
#   linux/build.sh          fetch what is missing, build, make image.hex
#   linux/build.sh image    only pack image.hex again (after changing init or the device tree)
#
# HARTS=2: a system for two processors: kernel with SMP, both in the device tree, and the test program smptest. It gets names of its own
# (kb_smp2, ob_smp2, image_smp2.hex ...), beside the one for one processor.
#
# Needs: riscv64-linux-gnu-gcc, device-tree-compiler, cpio, flex, bison, bc, rsync, network the first time.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
out=${LINUX_BUILD:-$here/../build/linux}; mkdir -p "$out/src"; out=$(cd "$out" && pwd)
jobs=${JOBS:-$(nproc)}
x=riscv64-linux-gnu-
isa=rv64imac_zicsr_zifencei
harts=${HARTS:-1}; [ "$harts" = 1 ] && s= || s=_smp$harts
case $harts in 1|2) ;; *) echo "HARTS: 1 or 2"; exit 1;; esac

fetch() {                                  # name url
    [ -e "$out/src/$1" ] && return
    echo "fetching $1"
    mkdir -p "$out/src/$1.part"
    curl -sfL --retry 3 "$2" | tar xz -C "$out/src/$1.part" --strip-components=1
    mv "$out/src/$1.part" "$out/src/$1"
}

if [ "${1:-all}" = all ]; then
    fetch linux   https://codeload.github.com/gregkh/linux/tar.gz/refs/tags/v6.6.60
    grep -q "ARCH_HAS_MMIOWB" "$out/src/linux/include/asm-generic/spinlock.h" || patch -s -p1 -d "$out/src/linux" < "$here/kernel-smp.patch"
    fetch opensbi https://codeload.github.com/riscv-software-src/opensbi/tar.gz/refs/tags/v1.5.1
    fetch busybox https://codeload.github.com/mirror/busybox/tar.gz/refs/tags/1_36_1
    fetch musl    http://archive.ubuntu.com/ubuntu/pool/universe/m/musl/musl_1.2.4.orig.tar.gz

    # --- kernel
    k="make -s -C $out/src/linux ARCH=riscv CROSS_COMPILE=$x O=$out/kb$s"
    mkdir -p "$out/kb$s"
    if [ ! -e "$out/kb$s/.config" ] || [ "$here/kernel.config" -nt "$out/kb$s/.config" ] || [ "$here/kernel-smp.config" -nt "$out/kb$s/.config" ]; then
        $k tinyconfig
        (cd "$out/src/linux" && ./scripts/kconfig/merge_config.sh -m -O "$out/kb$s" "$out/kb$s/.config" "$here/kernel.config" ${s:+"$here/kernel-smp.config"} > /dev/null)
        $k olddefconfig
    fi
    # (our test driver for a device that bypasses the caches)
    misc=$out/src/linux/drivers/misc
    cmp -s "$here/copytest.c" "$misc/copytest.c" || cp "$here/copytest.c" "$misc/"
    grep -q copytest "$misc/Makefile" || echo 'obj-$(CONFIG_RISCV_ISA_ZICBOM) += copytest.o' >> "$misc/Makefile"
    $k -j"$jobs" Image

    # --- firmware (the device tree is built in)
    # --- C library and BusyBox. The kernel's exported headers go beside musl's
    if [ ! -e "$out/sysroot/lib/libc.a" ]; then
        (cd "$out/src/musl" && CROSS_COMPILE=$x CC="${x}gcc -march=$isa -mabi=lp64" ./configure \
            --target=riscv64-linux-gnu --prefix="$out/sysroot" --disable-shared > /dev/null
         make -s -j"$jobs" install)
    fi
    [ -e "$out/sysroot/include/linux" ] || $k headers_install INSTALL_HDR_PATH="$out/sysroot"
    b="make -s -C $out/src/busybox ARCH=riscv O=$out/bb CROSS_COMPILE=$x"
    mkdir -p "$out/bb"
    if [ ! -e "$out/bb/.config" ]; then
        make -s -C "$out/src/busybox" O="$out/bb" defconfig > /dev/null
        sed -i -e 's/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/' -e 's/^CONFIG_TC=y/# CONFIG_TC is not set/' \
               -e 's/^CONFIG_FEATURE_\(UTMP\|WTMP\)=y/# CONFIG_FEATURE_\1 is not set/' "$out/bb/.config"
        yes "" | $b oldconfig > /dev/null || true
    fi
    # (libgcc's soft-float routines come from the bare-metal compiler: the Linux one has only lp64d)
    gcclib=$(dirname "$(riscv64-unknown-elf-gcc -march=rv64imac -mabi=lp64 -print-libgcc-file-name)")
    $b -j"$jobs" CC="$here/musl-gcc.sh" MUSL="$out/sysroot" GCCLIB="$gcclib" busybox
    [ -z "$s" ] || MUSL="$out/sysroot" GCCLIB="$gcclib" "$here/musl-gcc.sh" -O2 -Wall -Wextra "$here/smptest.c" -o "$out/smptest"
fi

# --- root file system
r=$out/rootfs$s; rm -rf "$r"; mkdir -p "$r"/{bin,dev,proc,sys,tmp,etc}
cp "$out/bb/busybox" "$r/bin/"; cp "$here/init" "$r/init"
for a in $(cat "$here/applets"); do ln -s busybox "$r/bin/$a"; done
[ -z "$s" ] || cp "$out/smptest" "$r/bin/"
(cd "$r" && find . | cpio -o -H newc --quiet -R 0:0) > "$out/initrd$s.cpio"

# --- device tree, firmware, image
end=$(printf '0x%x' $((0x82400000 + $(stat -c %s "$out/initrd$s.cpio"))))
python3 "$here/smp-dts.py" "$harts" < "$here/rv64-sim.dts" | sed "s/INITRD_END/$end/" | dtc -I dts -O dtb -o "$out/rv64-sim$s.dtb" -
make -s -C "$out/src/opensbi" CROSS_COMPILE=$x PLATFORM=generic PLATFORM_RISCV_XLEN=64 \
    PLATFORM_RISCV_ISA=$isa PLATFORM_RISCV_ABI=lp64 FW_TEXT_START=0x80000000 FW_JUMP=y \
    FW_JUMP_ADDR=0x80200000 FW_JUMP_FDT_ADDR=0x82200000 FW_FDT_PATH="$out/rv64-sim$s.dtb" O="$out/ob$s" -j"$jobs"
python3 "$here/pack.py" "$out/image$s.hex" \
    0x80000000 "$out/ob$s/platform/generic/firmware/fw_jump.bin" \
    0x80200000 "$out/kb$s/arch/riscv/boot/Image" \
    0x82400000 "$out/initrd$s.cpio"
