#!/usr/bin/env bash
# Build a Windows-hosted GCC cross toolchain that targets Linux (glibc or musl).
#
#   usage: build-toolchain.sh <arch> <libc>
#          arch: x86_64 | i686 | aarch64 | arm | riscv64
#          libc: glibc | musl
#
# Runs on an Ubuntu runner. Pipeline ("canadian cross": build=Linux, host=Windows, target=Linux):
#   A. Linux-hosted cross toolchain: binutils -> kernel headers -> gcc stage1 -> libc -> gcc final
#      (this is where glibc/musl and libgcc/libstdc++ for the target get built)
#   B. Windows-hosted binutils + gcc driver/cc1/cc1plus (x86_64-w64-mingw32, statically linked)
#   C. Overlay the target-side files (sysroot, libgcc, libstdc++, headers) from A onto B
#
# Output: $GITHUB_WORKSPACE/tc-<arch>-<libc>.tar.gz  (a Windows-runnable tree rooted at the install prefix)
set -euo pipefail

ARCH="${1:?arch missing}"
LIBC="${2:?libc missing (glibc|musl)}"
: "${GCC_VER:?}" "${BINUTILS_VER:?}" "${GLIBC_VER:?}" "${MUSL_VER:?}" "${LINUX_VER:?}"
JOBS="${JOBS:-$(nproc)}"

declare -a GCC_ARCH_ARGS=()
case "$ARCH" in
  x86_64)  KARCH=x86;   GNU_T=x86_64-linux-gnu;      MUSL_T=x86_64-linux-musl ;;
  i686)    KARCH=x86;   GNU_T=i686-linux-gnu;        MUSL_T=i686-linux-musl
           GCC_ARCH_ARGS=(--with-arch=i686 --with-tune=generic) ;;
  aarch64) KARCH=arm64; GNU_T=aarch64-linux-gnu;     MUSL_T=aarch64-linux-musl ;;
  arm)     KARCH=arm;   GNU_T=arm-linux-gnueabihf;   MUSL_T=arm-linux-musleabihf
           GCC_ARCH_ARGS=(--with-arch=armv7-a --with-fpu=vfpv3-d16 --with-float=hard) ;;
  riscv64) KARCH=riscv; GNU_T=riscv64-linux-gnu;     MUSL_T=riscv64-linux-musl
           GCC_ARCH_ARGS=(--with-arch=rv64gc --with-abi=lp64d) ;;
  *) echo "unsupported arch: $ARCH" >&2; exit 2 ;;
esac

case "$LIBC" in
  glibc) TARGET="$GNU_T" ;;
  musl)  TARGET="$MUSL_T" ;;
  *) echo "unsupported libc: $LIBC" >&2; exit 2 ;;
esac

HOST=x86_64-w64-mingw32
BUILD_T="$(gcc -dumpmachine)"

TOP="${WORK_DIR:-$PWD/work}"
DL="${DL_DIR:-$TOP/dl}"
SRC="$TOP/src"
BLD="$TOP/build"
STAGE="$TOP/stage"
# Fixed prefix: both the Linux-hosted and the Windows-hosted compilers are configured with the
# same prefix/sysroot, and GCC/binutils relocate relative to the executable at run time.
PREFIX=/opt/tc
SYSROOT="$PREFIX/$TARGET/sysroot"

mkdir -p "$DL" "$SRC" "$BLD"
sudo mkdir -p "$PREFIX"
sudo chown "$(id -u):$(id -g)" "$PREFIX"
export PATH="$PREFIX/bin:$PATH"

log() { printf '\n==== %s ====\n' "$*"; }

fetch() { # fetch <url> <dest> [mirror-url]
  local url="$1" dest="$2" mirror="${3:-}"
  [[ -s "$dest" ]] && return 0
  if ! curl -fL --retry 5 --retry-delay 5 -o "$dest.part" "$url"; then
    [[ -n "$mirror" ]] || return 1
    curl -fL --retry 5 --retry-delay 5 -o "$dest.part" "$mirror"
  fi
  mv "$dest.part" "$dest"
}

# ---------------------------------------------------------------- sources
log "Fetching sources"
fetch "https://ftp.gnu.org/gnu/binutils/binutils-$BINUTILS_VER.tar.xz" "$DL/binutils-$BINUTILS_VER.tar.xz"
fetch "https://ftp.gnu.org/gnu/gcc/gcc-$GCC_VER/gcc-$GCC_VER.tar.xz" "$DL/gcc-$GCC_VER.tar.xz" \
      "https://sourceware.org/pub/gcc/releases/gcc-$GCC_VER/gcc-$GCC_VER.tar.xz"