/*
 * gccshim.c - libc-selecting front end for the Linux cross toolchains (Windows host).
 *
 * One tiny exe, installed under several names. The name picks tool/libc/arch:
 *
 *   gcc.exe, g++.exe, cc.exe, c++.exe     default libc = glibc, default arch = DEFAULT_ARCH
 *   gcc-glibc-<arch>.exe, g++-glibc-<arch>.exe
 *   gcc-musl-<arch>.exe,  g++-musl-<arch>.exe
 *
 * Flags (removed before the real compiler sees them; last one wins):
 *   -flibc=glibc | -flibc=gnu          use <arch>-linux-gnu*   (default)
 *   -flibc=musl                        use <arch>-linux-musl*
 *   -flibc=none | -flibc=nolibc | -nolibc
 *                                      freestanding: -ffreestanding -nostdlib, libc headers/libs
 *                                      hidden (sysroot pointed at a non-existent directory)
 *
 * The real drivers live next to this exe as <triple>-gcc.exe / <triple>-g++.exe.
 *
 * Build: x86_64-w64-mingw32-gcc -O2 -s -municode -static -DDEFAULT_ARCH='"x86_64"' gccshim.c
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#define WIDEN2(x) L##x
#define WIDEN(x) WIDEN2(x)
#ifndef DEFAULT_ARCH
#define DEFAULT_ARCH "x86_64"
#endif

enum { LIBC_GLIBC, LIBC_MUSL, LIBC_NONE };

typedef struct { const wchar_t *arch, *gnu, *musl; } ArchEntry;
static const ArchEntry ARCHS[] = {
    { L"x86_64",  L"x86_64-linux-gnu",    L"x86_64-linux-musl"    },
    { L"i686",    L"i686-linux-gnu",      L"i686-linux-musl"      },
    { L"aarch64", L"aarch64-linux-gnu",   L"aarch64-linux-musl"   },
    { L"arm",     L"arm-linux-gnueabihf", L"arm-linux-musleabihf" },
    { L"riscv64", L"riscv64-linux-gnu",   L"riscv64-linux-musl"   },
};
static const struct { const wchar_t *alias, *arch; } ALIASES[] = {
    { L"amd64", L"x86_64" }, { L"x64", L"x86_64" }, { L"i386", L"i686" }, { L"x86", L"i686" },
    { L"arm64", L"aarch64" }, { L"armhf", L"arm" }, { L"armv7", L"arm" },
};

typedef struct { wchar_t *p; size_t n, cap; } Buf;

static void die(const wchar_t *msg, const wchar_t *detail)
{
    fwprintf(stderr, L"gcc shim: %ls%ls%ls\n", msg, detail ? L": " : L"", detail ? detail : L"");
    exit(2);
}

static void bput(Buf *b, wchar_t c)
{
    if (b->n + 2 > b->cap) {
        b->cap = b->cap ? b->cap * 2 : 1024;
        b->p = (wchar_t *)realloc(b->p, b->cap * sizeof(wchar_t));
        if (!b->p) die(L"out of memory", NULL);
    }
    b->p[b->n++] = c;
    b->p[b->n] = 0;
}
static void bputs(Buf *b, const wchar_t *s) { while (*s) bput(b, *s++); }

/* Quote one argument following the MSVCRT/CommandLineToArgvW rules. */
static void quote_arg(Buf *b, const wchar_t *a)
{
    if (*a && !wcspbrk(a, L" \t\n\v\"")) { bputs(b, a); return; }
    bput(b, L'"');
    for (;; a++) {
        size_t bs = 0;
        while (*a == L'\\') { a++; bs++; }
        if (!*a) { while (bs--) { bput(b, L'\\'); bput(b, L'\\'); } break; }
        if (*a == L'"') { size_t i; for (i = 0; i < bs * 2 + 1; i++) bput(b, L'\\'); bput(b, L'"'); }
        else            { while (bs--) bput(b, L'\\'); bput(b, *a); }
    }
    bput(b, L'"');
}
