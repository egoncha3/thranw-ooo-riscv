#!/bin/bash
# The Linux cross compiler with musl instead of glibc, without floating point.
link=1
for a in "$@"; do case $a in -c|-S|-E|-r|-M|-MM|-print*|--version|-v) link=;; esac; done
base=(riscv64-linux-gnu-gcc -march=rv64imac_zicsr_zifencei_zba_zbb_zbs -mabi=lp64 -nostdinc -isystem "$MUSL/include"
      -isystem "$(riscv64-linux-gnu-gcc -print-file-name=include)" -fno-pie -no-pie -fno-stack-protector -U_FORTIFY_SOURCE)
[ -z "$link" ] && exec "${base[@]}" "$@"
exec "${base[@]}" -nostdlib -static "$MUSL/lib/crt1.o" "$MUSL/lib/crti.o" "$@" \
    -L"$MUSL/lib" -L"$GCCLIB" -Wl,--start-group -lc -lgcc -Wl,--end-group "$MUSL/lib/crtn.o"
