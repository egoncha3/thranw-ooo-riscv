# For build.sh, ubuntu.sh and board.sh, which source it: sets $ksrc, the kernel sources for this number of processors.
# One: as released (src/linux). Two: a copy with kernel-smp.patch (src/linux_smp, hard links). SMP_PATCH=0: two without the patch.
ksrc=$out/src/linux
if [ -n "$s" ] && [ "${SMP_PATCH:-1}" = 1 ]; then
    ksrc=$out/src/linux_smp
    if ! cmp -s "$here/kernel-smp.patch" "$ksrc/.kernel-smp.patch"; then
        rm -rf "$ksrc"; cp -al "$out/src/linux" "$ksrc"
        patch -s -p1 -d "$ksrc" < "$here/kernel-smp.patch"       # (writes new files: the originals stay as they are)
        cp "$here/kernel-smp.patch" "$ksrc/.kernel-smp.patch"
    fi
fi
