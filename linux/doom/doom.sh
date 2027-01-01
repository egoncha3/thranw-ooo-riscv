#!/bin/bash
# How fast does Doom run on our processor? linux/doom/doom.sh -> build/doom/doom.img, a disk for the board's Linux
#
# Chocolate Doom's engine without screen and sound (headless.c), the free data of Freedoom, both from Ubuntu's archive. Nothing of them is in this
# repository: they stay in build/doom. In the Linux on that disk:
#   cd /doom; FRAMES=1000 LOG=100 ./doom -iwad freedoom1.wad -timedemo demo1 -nosound
# Needs linux/board.sh to have run, curl, dpkg-deb, riscv64-linux-gnu-gcc, e2fsprogs.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd); cd "$here/../.."
b=$PWD/build/doom; mkdir -p "$b/dl" "$b/src" "$b/data"
get() { [ -e "$b/dl/$2" ] || curl -fL --retry 3 -o "$b/dl/$2" "http://archive.ubuntu.com/ubuntu/pool/universe/$1"; echo "$3  $b/dl/$2" | sha256sum -c --quiet; }
get c/chocolate-doom/chocolate-doom_3.0.1%2Breally3.0.0%2Bgit1548.orig.tar.gz engine.tar.gz f923dfd6415dd8b5167d5d75567ee010fbdd7368541a23d1022e8e3cf09047d6
get f/freedoom/freedoom_0.13.0-1_all.deb freedoom.deb b7dd84233d088c2089f06764f2546ca68d663054799cc0df97ac1195eafa77ae
tar xzf "$b/dl/engine.tar.gz" -C "$b/src" --strip-components=1
dpkg-deb -x "$b/dl/freedoom.deb" "$b/data"

cat > "$b/src/config.h" <<'E'
#define PACKAGE_NAME "Chocolate Doom"
#define PACKAGE_TARNAME "chocolate-doom"
#define PACKAGE_VERSION "3.0.0"
#define PACKAGE_STRING "Chocolate Doom 3.0.0"
#define PROGRAM_PREFIX "chocolate-"
#define HAVE_DECL_STRCASECMP 1
#define HAVE_DECL_STRNCASECMP 1
#define HAVE_DIRENT_H 1
#define HAVE_MMAP 1
E
cd "$b/src/src"
files=$(ls ./*.c doom/*.c | grep -vE '/(i_(video|videohr|timer|input|joystick|endoom|cdmus|.*music|musicpack|pcsound|sdlsound|sound)|net_(sdl|gui|dedicated)|d_dedicated|z_native|w_file_win32|gusconf|midifallback)\.c')
riscv64-linux-gnu-gcc -static -O2 -w -march=rv64gc_zba_zbb_zbs -I.. -I"$here" -I. -Idoom $files "$here/headless.c" -lm -o "$b/doom"

root=$b/root; rm -rf "$root"; cp -a "$b/../linux/board/rootfs" "$root"; mkdir "$root/doom"
cp "$b/doom" "$b/data/usr/share/games/doom/freedoom1.wad" "$root/doom/"
mke2fs -q -F -t ext4 -O ^has_journal -b 4096 -d "$root" "$b/doom.img" 64M
echo "$b/doom.img"
