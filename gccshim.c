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

static const wchar_t *lookup_arch(const wchar_t *name)
{
    size_t i;
    for (i = 0; i < sizeof ARCHS / sizeof ARCHS[0]; i++)
        if (!_wcsicmp(name, ARCHS[i].arch)) return ARCHS[i].arch;
    for (i = 0; i < sizeof ALIASES / sizeof ALIASES[0]; i++)
        if (!_wcsicmp(name, ALIASES[i].alias)) return ALIASES[i].arch;
    return NULL;
}

static const ArchEntry *arch_entry(const wchar_t *arch)
{
    size_t i;
    for (i = 0; i < sizeof ARCHS / sizeof ARCHS[0]; i++)
        if (!wcscmp(arch, ARCHS[i].arch)) return &ARCHS[i];
    die(L"unknown arch", arch);
    return NULL;
}

static int has_prefix(const wchar_t *s, const wchar_t *prefix, const wchar_t **rest)
{
    size_t n = wcslen(prefix);
    if (_wcsnicmp(s, prefix, n)) return 0;
    *rest = s + n;
    return 1;
}

static void parse_identity(const wchar_t *base, const wchar_t **tool, int *libc, const wchar_t **arch)
{
    static const struct { const wchar_t *prefix, *tool; } TOOLS[] = {
        { L"gcc", L"gcc" }, { L"g++", L"g++" }, { L"cc", L"gcc" }, { L"c++", L"g++" },
    };
    const wchar_t *rest = NULL, *a = NULL;
    size_t i;

    *tool = NULL;
    for (i = 0; i < sizeof TOOLS / sizeof TOOLS[0]; i++) {
        if (has_prefix(base, TOOLS[i].prefix, &rest)) { *tool = TOOLS[i].tool; break; }
    }
    if (!*tool) die(L"unrecognized program name", base);

    *libc = LIBC_GLIBC;
    *arch = lookup_arch(WIDEN(DEFAULT_ARCH));
    if (!*arch) die(L"bad DEFAULT_ARCH", WIDEN(DEFAULT_ARCH));

    if (!*rest) return;
    if (has_prefix(rest, L"-glibc-", &a)) *libc = LIBC_GLIBC;
    else if (has_prefix(rest, L"-musl-", &a)) *libc = LIBC_MUSL;
    else die(L"unrecognized program name", base);

    *arch = lookup_arch(a);
    if (!*arch) die(L"unknown arch in program name", a);
}

int wmain(int argc, wchar_t **argv)
{
    static wchar_t self[32768];
    wchar_t *slash, *dot, *base;
    const wchar_t *tool, *arch, *value;
    const ArchEntry *entry;
    int libc, base_libc, i;
    DWORD len, code = 1;
    Buf drv = {0}, cmd = {0}, tmp = {0};
    STARTUPINFOW si;
    PROCESS_INFORMATION pi;

    len = GetModuleFileNameW(NULL, self, (DWORD)(sizeof self / sizeof self[0]));
    if (!len || len >= sizeof self / sizeof self[0]) die(L"cannot locate own path", NULL);

    slash = wcsrchr(self, L'\\');
    if (!slash) die(L"cannot locate own directory", self);
    *slash = 0;
    base = slash + 1;
    dot = wcsrchr(base, L'.');
    if (dot && !_wcsicmp(dot, L".exe")) *dot = 0;

    parse_identity(base, &tool, &libc, &arch);
    base_libc = libc;

    for (i = 1; i < argc; i++) {
        if (has_prefix(argv[i], L"-flibc=", &value)) {
            if (!_wcsicmp(value, L"glibc") || !_wcsicmp(value, L"gnu")) libc = base_libc = LIBC_GLIBC;
            else if (!_wcsicmp(value, L"musl")) libc = base_libc = LIBC_MUSL;
            else if (!_wcsicmp(value, L"none") || !_wcsicmp(value, L"nolibc")) libc = LIBC_NONE;
            else die(L"unknown -flibc value", value);
        } else if (!wcscmp(argv[i], L"-nolibc")) {
            libc = LIBC_NONE;
        }
    }

    entry = arch_entry(arch);
    value = base_libc == LIBC_MUSL ? entry->musl : entry->gnu;

    bputs(&drv, self);
    bput(&drv, L'\\');
    bputs(&drv, value);
    bput(&drv, L'-');
    bputs(&drv, tool);
    bputs(&drv, L".exe");

    quote_arg(&cmd, drv.p);

    if (libc == LIBC_NONE) {
        bputs(&cmd, L" -ffreestanding -nostdlib ");
        bputs(&tmp, L"--sysroot=");
        bputs(&tmp, self);
        bputs(&tmp, L"\\..\\");
        bputs(&tmp, value);
        bputs(&tmp, L"\\no-libc-sysroot");
        quote_arg(&cmd, tmp.p);
    }

    for (i = 1; i < argc; i++) {
        if (has_prefix(argv[i], L"-flibc=", &value) || !wcscmp(argv[i], L"-nolibc")) continue;
        bput(&cmd, L' ');
        quote_arg(&cmd, argv[i]);
    }

    ZeroMemory(&si, sizeof si);
    si.cb = sizeof si;
    ZeroMemory(&pi, sizeof pi);
    if (!CreateProcessW(drv.p, cmd.p, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi))
        die(L"cannot start", drv.p);

    WaitForSingleObject(pi.hProcess, INFINITE);
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hProcess);
    CloseHandle(pi.hThread);
    return (int)code;
}