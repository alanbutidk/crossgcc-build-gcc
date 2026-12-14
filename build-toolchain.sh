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
BUILD_T=x86_64-build_pc-linux-gnu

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
fetch "https://cdn.kernel.org/pub/linux/kernel/v${LINUX_VER%%.*}.x/linux-$LINUX_VER.tar.xz" "$DL/linux-$LINUX_VER.tar.xz"
if [[ "$LIBC" == glibc ]]; then
  fetch "https://ftp.gnu.org/gnu/glibc/glibc-$GLIBC_VER.tar.xz" "$DL/glibc-$GLIBC_VER.tar.xz"
  LIBC_DIR="glibc-$GLIBC_VER"
  LIBC_ARCHIVE="$DL/glibc-$GLIBC_VER.tar.xz"
else
  fetch "https://musl.libc.org/releases/musl-$MUSL_VER.tar.gz" "$DL/musl-$MUSL_VER.tar.gz"
  LIBC_DIR="musl-$MUSL_VER"
  LIBC_ARCHIVE="$DL/musl-$MUSL_VER.tar.gz"
fi

extract() { # extract <archive> <dir-name>
  [[ -d "$SRC/$2" ]] || tar -xf "$1" -C "$SRC"
}
log "Extracting sources"
extract "$DL/binutils-$BINUTILS_VER.tar.xz" "binutils-$BINUTILS_VER"
extract "$DL/gcc-$GCC_VER.tar.xz" "gcc-$GCC_VER"
extract "$DL/linux-$LINUX_VER.tar.xz" "linux-$LINUX_VER"
extract "$LIBC_ARCHIVE" "$LIBC_DIR"
if [[ ! -d "$SRC/gcc-$GCC_VER/gmp" ]]; then
  (cd "$SRC/gcc-$GCC_VER" && ./contrib/download_prerequisites)
fi
rm -rf "$DL"

export LC_ALL=C TZ=UTC MAKEINFO=true
export SOURCE_DATE_EPOCH="${SOURCE_DATE_EPOCH:-1767225600}"
export CC_FOR_BUILD=gcc CXX_FOR_BUILD=g++

MINGW_CC=x86_64-w64-mingw32-gcc-posix
MINGW_CXX=x86_64-w64-mingw32-g++-posix
if ! command -v "$MINGW_CC" >/dev/null; then
  MINGW_CC=x86_64-w64-mingw32-gcc
  MINGW_CXX=x86_64-w64-mingw32-g++
fi

GCC_COMMON=(
  --target="$TARGET" --prefix="$PREFIX" --with-sysroot="$SYSROOT"
  --disable-multilib --disable-nls --disable-bootstrap
  "${GCC_ARCH_ARGS[@]}"
)
if [[ "$LIBC" == glibc ]]; then
  GCC_COMMON+=(--with-glibc-version="$GLIBC_VER")
fi
GXX_INC="$PREFIX/$TARGET/include/c++/$GCC_VER"

fix_links() { # fix_links <root>: make absolute symlinks relative to <root>, drop dangling ones
  local root="$1" l t
  while IFS= read -r -d '' l; do
    t="$(readlink "$l")"
    if [[ "$t" == /* ]]; then
      ln -sfn "$(realpath -m --relative-to="$(dirname "$l")" "$root$t")" "$l"
    fi
    [[ -e "$l" ]] || rm -f "$l"
  done < <(find "$root" -type l -print0)
}

mkdir -p "$SYSROOT/usr"
df -h / | tail -1

# ---------------------------------------------------------------- A: Linux-hosted cross toolchain
log "A1: binutils (Linux host)"
mkdir -p "$BLD/binutils-linux"
cd "$BLD/binutils-linux"
CC=gcc CXX=g++ "$SRC/binutils-$BINUTILS_VER/configure" \
  --build="$BUILD_T" --host="$BUILD_T" --target="$TARGET" \
  --prefix="$PREFIX" --with-sysroot="$SYSROOT" \
  --disable-nls --disable-werror --disable-multilib --disable-gprofng \
  --enable-deterministic-archives
make -j"$JOBS"
make install
cd "$TOP"
rm -rf "$BLD/binutils-linux"

log "A2: kernel headers"
make -C "$SRC/linux-$LINUX_VER" ARCH="$KARCH" HOSTCC=gcc INSTALL_HDR_PATH="$SYSROOT/usr" headers_install

log "A3: gcc stage 1"
mkdir -p "$BLD/gcc-stage1"
cd "$BLD/gcc-stage1"
CC=gcc CXX=g++ CFLAGS_FOR_TARGET="-O2 -g0 -Dinhibit_libc" \
"$SRC/gcc-$GCC_VER/configure" \
  --build="$BUILD_T" --host="$BUILD_T" "${GCC_COMMON[@]}" \
  --enable-languages=c --with-newlib --without-headers \
  --disable-shared --disable-threads --disable-decimal-float \
  --disable-libatomic --disable-libgomp --disable-libquadmath --disable-libssp \
  --disable-libsanitizer --disable-libitm --disable-libvtv --disable-libstdcxx
make -j"$JOBS" all-gcc
make -j"$JOBS" all-target-libgcc
make install-gcc install-target-libgcc
cd "$TOP"
rm -rf "$BLD/gcc-stage1"

log "A4: $LIBC"
if [[ "$LIBC" == glibc ]]; then
  mkdir -p "$BLD/glibc"
  cd "$BLD/glibc"
  echo "rootsbindir=/usr/sbin" > configparms
  CXX=false "$SRC/glibc-$GLIBC_VER/configure" \
    --prefix=/usr --libdir=/usr/lib --build="$BUILD_T" --host="$TARGET" \
    --with-headers="$SYSROOT/usr/include" \
    --disable-werror --disable-nscd --disable-profile --without-gd --without-selinux \
    libc_cv_slibdir=/usr/lib libc_cv_cxx_link_ok=no
  make -j"$JOBS"
  make DESTDIR="$SYSROOT" install
  cd "$TOP"
  rm -rf "$BLD/glibc"
else
  mkdir -p "$BLD/musl"
  cd "$BLD/musl"
  CROSS_COMPILE="$TARGET-" "$SRC/musl-$MUSL_VER/configure" \
    --prefix=/usr --syslibdir=/lib --target="$TARGET"
  make -j"$JOBS"
  make DESTDIR="$SYSROOT" install
  cd "$TOP"
  rm -rf "$BLD/musl"
  case "$ARCH" in
    x86_64|aarch64|riscv64)
      ln -sfn lib "$SYSROOT/usr/lib64"
      ln -sfn lib "$SYSROOT/lib64"
      ;;
  esac
  if [[ "$ARCH" == riscv64 ]]; then
    ln -sfn . "$SYSROOT/usr/lib/lp64d"
  fi
fi
fix_links "$SYSROOT"
df -h / | tail -1

log "A5: gcc final (Linux host, target libraries)"
mkdir -p "$BLD/gcc-final"
cd "$BLD/gcc-final"
FINAL_ARGS=(--disable-libsanitizer)
if [[ "$LIBC" == musl ]]; then
  FINAL_ARGS+=(--disable-libitm --disable-libvtv --disable-libssp --disable-libquadmath)
fi
CC=gcc CXX=g++ CFLAGS_FOR_TARGET="-O2 -g0" CXXFLAGS_FOR_TARGET="-O2 -g0" \
"$SRC/gcc-$GCC_VER/configure" \
  --build="$BUILD_T" --host="$BUILD_T" "${GCC_COMMON[@]}" \
  --enable-languages=c,c++ --enable-shared --enable-threads=posix \
  --with-gxx-include-dir="$GXX_INC" "${FINAL_ARGS[@]}"
make -j"$JOBS"
make install
cd "$TOP"
rm -rf "$BLD/gcc-final"
fix_links "$SYSROOT"

rm -rf "${SYSROOT:?}/usr/share" "${SYSROOT:?}/usr/bin" "${SYSROOT:?}/usr/sbin" "${SYSROOT:?}/usr/libexec" \
       "${SYSROOT:?}/sbin" "${SYSROOT:?}/var" "${SYSROOT:?}/etc" "${SYSROOT:?}/usr/lib/locale" \
       "$SYSROOT"/usr/lib*/gconv "$SYSROOT"/lib*/gconv
df -h / | tail -1

# ---------------------------------------------------------------- B: Windows-hosted tools
log "B1: binutils (Windows host)"
mkdir -p "$BLD/binutils-win" "$STAGE"
cd "$BLD/binutils-win"
CC="$MINGW_CC" CXX="$MINGW_CXX" LDFLAGS="-static" "$SRC/binutils-$BINUTILS_VER/configure" \
  --build="$BUILD_T" --host="$HOST" --target="$TARGET" \
  --prefix="$PREFIX" --with-sysroot="$SYSROOT" \
  --disable-nls --disable-werror --disable-multilib --disable-gprofng \
  --enable-deterministic-archives
make -j"$JOBS"
make DESTDIR="$STAGE" install-strip
cd "$TOP"
rm -rf "$BLD/binutils-win"

log "B2: gcc driver and compilers (Windows host)"
mkdir -p "$BLD/gcc-win"
cd "$BLD/gcc-win"
CC="$MINGW_CC" CXX="$MINGW_CXX" LDFLAGS="-static" \
"$SRC/gcc-$GCC_VER/configure" \
  --build="$BUILD_T" --host="$HOST" "${GCC_COMMON[@]}" \
  --with-build-time-tools="$PREFIX/$TARGET/bin" --with-build-sysroot="$SYSROOT" \
  --enable-languages=c,c++ --with-gxx-include-dir="$GXX_INC"
make -j"$JOBS" all-gcc
make DESTDIR="$STAGE" install-strip-gcc
cd "$TOP"
rm -rf "$BLD/gcc-win"

# ---------------------------------------------------------------- C: overlay target files
log "C: overlay target-side files"
rsync -a --ignore-existing \
  --exclude='/bin/' --exclude='/libexec/' --exclude='/share/' --exclude="/$TARGET/bin/" \
  --exclude='/lib/gcc/*/*/install-tools/' --exclude='/lib/gcc/*/*/plugin/' \
  --include='/lib/gcc/***' --exclude='/lib/*' --exclude='/lib64/' \
  "$PREFIX/" "$STAGE$PREFIX/"

OUT="${GITHUB_WORKSPACE:-$PWD}/tc-$ARCH-$LIBC.tar.gz"
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@$SOURCE_DATE_EPOCH" \
  -C "$STAGE$PREFIX" -czf "$OUT" .
ls -lh "$OUT"