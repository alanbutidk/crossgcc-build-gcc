#!/usr/bin/env bash
# Merge the glibc and musl toolchains of one arch into a single Windows zip and add the
# libc-selecting front ends (gcc.exe, gcc-glibc-<arch>.exe, gcc-musl-<arch>.exe, ...).
#
#   usage: package.sh <arch> <tc-arch-glibc.tar.gz> <tc-arch-musl.tar.gz> <gccshim.c> <outdir>
set -euo pipefail

ARCH="${1:?arch}"; GLIBC_TGZ="${2:?glibc tarball}"; MUSL_TGZ="${3:?musl tarball}"
SHIM_C="${4:?gccshim.c}"; OUTDIR="${5:?outdir}"

NAME="gcc-linux-$ARCH"
ROOT="$OUTDIR/$NAME"
rm -rf "$ROOT"; mkdir -p "$ROOT"
tar --no-same-owner -xzf "$GLIBC_TGZ" -C "$ROOT"
tar --no-same-owner -xzf "$MUSL_TGZ"  -C "$ROOT"

MINGW_CC=x86_64-w64-mingw32-gcc-posix
command -v "$MINGW_CC" >/dev/null || MINGW_CC=x86_64-w64-mingw32-gcc
"$MINGW_CC" -O2 -s -municode -static -DDEFAULT_ARCH="\"$ARCH\"" -o "$OUTDIR/shim-$ARCH.exe" "$SHIM_C"

BIN="$ROOT/bin"
for t in gcc g++ cc c++; do
  cp "$OUTDIR/shim-$ARCH.exe" "$BIN/$t.exe"
done
for t in gcc g++; do
  for l in glibc musl; do
    cp "$OUTDIR/shim-$ARCH.exe" "$BIN/$t-$l-$ARCH.exe"
  done
done

cat > "$ROOT/README.txt" <<EOF
GCC Linux cross toolchain for Windows - target arch: $ARCH

Add bin\\ to PATH, then:

  gcc hello.c -o hello                    glibc (default)
  gcc -flibc=musl hello.c -o hello        musl
  gcc -flibc=none -c kernel.c             freestanding (-ffreestanding -nostdlib, no libc headers/libs)
  gcc -nolibc -c kernel.c                 same as -flibc=none
  gcc-glibc-$ARCH.exe / gcc-musl-$ARCH.exe   pin the libc by name (g++-* likewise)
  gcc -c foo.c -o foo.o                   Linux ELF relocatable objects

Direct drivers: <triple>-gcc.exe / <triple>-g++.exe, plus <triple>-ld/as/ar/objdump/readelf/...
Outputs are Linux ELF files; run them on Linux (or WSL / qemu-user).
Sysroots: <triple>\\sysroot
EOF

( cd "$OUTDIR" && rm -f "$NAME-windows-x64.zip" && zip -qr -9 "$NAME-windows-x64.zip" "$NAME" )
ls -lh "$OUTDIR/$NAME-windows-x64.zip"