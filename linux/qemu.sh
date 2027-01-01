#!/bin/bash
# The board's kernel and a disk in QEMU, set up like our processor: linux/qemu.sh DISK.img [QEMU options]
# The quick way to tell a mistake in the image from one in the processor. ssh: port 2222 here (SSH_PORT=). Ctrl-A X ends it.
# HARTS=2: two processors, with the kernel of HARTS=2 linux/board.sh. APPEND= more kernel command line.
set -euo pipefail
b=$(cd "$(dirname "$0")/.." && pwd)/build/linux/board; harts=${HARTS:-1}; [ "$harts" = 1 ] || b=${b}_smp$harts
disk=$1; shift
cpu=rv64,sstc=off,svadu=off,h=off,v=off,zicboz=off,zicbom=on,svpbmt=on,zawrs=off,zfa=off,zicond=off,zihintntl=off,zihintpause=off,zba=on,zbb=on,zbs=on,zbc=off
exec qemu-system-riscv64 -machine virt -smp "$harts" -cpu "$cpu" -m "${MEM:-1792}" -nographic -no-reboot -kernel "$b/Image" \
    -append "earlycon=sbi console=ttyS0 root=/dev/vda rw rootwait init=/init riscv_isa_fallback systemd.clock_usec=$(date +%s)000000 ${APPEND:-}" -global virtio-mmio.force-legacy=false \
    -drive "file=$disk,format=raw,if=none,id=d,cache=unsafe" -device virtio-blk-device,drive=d,iommu_platform=on \
    -netdev user,id=n,net=10.0.0.0/24,host=10.0.0.1,dns=10.0.0.3,dhcpstart=10.0.0.9,hostfwd=tcp:127.0.0.1:${SSH_PORT:-2222}-10.0.0.2:22 \
    -device virtio-net-device,netdev=n,iommu_platform=on -device virtio-rng-device,iommu_platform=on "$@"
