// SPDX-License-Identifier: MIT
//
// mayhem/box64_file_main.c — box64's own loader entry (src/main.c: initialize() from src/core.c), with
// the guest program as the fuzz input file. It fuzzes box64's ELF loader, not the guest program:
//
// initialize() is everything box64 does to a guest before running it: LoadAndCheckElfHeader() (ELF
// header, program/section headers, dynamic section, versions), CalcLoadAddr() + AllocLoadElfMemory()
// (mapping the segments), the TLS image, AddSymbols() (symbol and hash tables), LoadNeededLibs(),
// RelocateElf()/RelocateElfPlt() and RefreshElfTLS(). The driver then resolves the entry point the way
// emulate() does (GetEntryPoint()) and shuts box64 down with endBox64(), emulate()'s own exit path, but
// never starts the interpreter at the entry point (emulate()'s DynaRun()). Running the fuzzed guest's
// code would only report the guest's own faults: box64 re-raises a guest's unhandled signal, the same
// way its own emulation errors surface, so those cannot be told apart in a defect list.
//
// box64 refuses to run a guest file that lacks the exec bit (src/core.c, initialize():
// FileExist(argv[0], IS_FILE|IS_EXECUTABLE) -> "is not an executable file"), and fuzzers stage their
// input files without it. So each run copies the input to a private 0700 file under $TMPDIR (mkstemp),
// points argv[1] at it and hands over to box64 exactly as src/main.c does; the copy is removed once
// box64 has loaded it. Nothing is kept across runs.
//
// Precondition (box64's contract, src/core.c initialize()): box64 only emulates ELF guests; a file
// that is not an ELF is handed to the host instead (re-exec through bash for shell scripts, execvp()
// natively otherwise), which is not box64 code. Inputs without the ELF magic are therefore rejected
// (exit 0) so mutated inputs are never executed by the host shell.
//
// An input WITH the ELF magic that box64's own parser rejects (initialize(): LoadAndCheckElfHeader()
// returns NULL) takes the same hand-off: initialize() execvp()s the guest file natively (the host
// kernel and the host's ld.so then run a corrupt binary outside box64), or, for an i386 class, "using
// box86", which with BOX32 is box64 itself (my_context->box86path = box64path): this binary is
// re-executed on the same rejected file, again and again, until the exec times out. execvp() below
// is the libc call mocked for those hand-offs: an exec whose file or argv names the fuzz input's
// private copy fails with ENOEXEC (as on a host that cannot run it), initialize() returns its error
// and the run ends cleanly. Every other execvp() (a guest program's own exec through box64's wrapped
// libc, after the copy is gone) goes to libc unchanged.
//
// BOX32: for an i386 guest, initialize() re-executes this binary once with BOX32_PERSONA32BITS=1 to
// switch personality, passing the same argv. The re-executed process recognises its own private copy
// in argv[1] and adopts it (and its removal) instead of copying it again, so no copy is left behind.
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <errno.h>
#include <unistd.h>

#include "core.h"
#include "box64context.h"
#include "elfloader.h"

void endBox64(void); // src/core.c (not in a header)

static char guest_path[4096];

static void remove_guest(void)
{
    if (guest_path[0])
        unlink(guest_path);
}

extern char **environ;

int execvp(const char *file, char *const argv[])
{
    int handoff = guest_path[0] && file && !strcmp(file, guest_path);
    for (int i = 0; guest_path[0] && argv && argv[i] && !handoff; ++i)
        handoff = !strcmp(argv[i], guest_path);
    if (handoff) {
        fprintf(stderr, "box64 driver: not handing the rejected guest to the host\n");
        errno = ENOEXEC;
        return -1;
    }
    return execvpe(file, argv, environ);
}

static int run_box64(int argc, const char **argv, char **env)
{
    // box64 renames the process by sliding the argv strings in place (src/core.c initialize(), "change
    // the argv"), which assumes they are contiguous as the kernel lays them out. Rebuild that layout
    // with the private copy as the guest path.
    size_t len = 0;
    for (int i = 0; i < argc; ++i)
        len += strlen(i == 1 ? guest_path : argv[i]) + 1;
    char *block = calloc(1, len + 1);
    const char **nargv = calloc((size_t)argc + 1, sizeof(char *));
    if (!block || !nargv)
        return 2;
    char *p = block;
    for (int i = 0; i < argc; ++i) {
        const char *src = i == 1 ? guest_path : argv[i];
        nargv[i] = p;
        p = stpcpy(p, src) + 1;
    }

    x64emu_t *emu = NULL;
    elfheader_t *elf_header = NULL;
    int ret = initialize(argc, nargv, env, &emu, &elf_header, 1);
    remove_guest(); // loaded (mapped) by now; box64 often leaves through _exit(), skipping atexit
    guest_path[0] = 0;
    if (ret)
        return -1;
    // emulate()'s steps (src/core.c) up to, not including, running the guest: resolve the entry point,
    // then box64's own exit path (fini of the libraries it loaded, unload, free the context).
    my_context->ep = GetEntryPoint(my_context->maplib, elf_header);
    (void)emu;
    endBox64();
    return 0;
}

int main(int argc, const char **argv, char **env)
{
    if (argc < 2) {
        fprintf(stderr, "usage: %s <guest-elf> [args...]\n", argv[0]);
        return 2;
    }
    const char *tmpdir = getenv("TMPDIR");
    if (!tmpdir || !*tmpdir)
        tmpdir = "/tmp";
    snprintf(guest_path, sizeof(guest_path), "%s/box64-guest-XXXXXX", tmpdir);
    if (getenv("BOX32_PERSONA32BITS") && strlen(argv[1]) == strlen(guest_path)
        && !strncmp(argv[1], guest_path, strlen(guest_path) - 6)) {
        // BOX32 re-exec (see header): argv[1] is already our private, checked copy.
        snprintf(guest_path, sizeof(guest_path), "%s", argv[1]);
        atexit(remove_guest);
        return run_box64(argc, argv, env);
    }
    int in = open(argv[1], O_RDONLY);
    if (in < 0) {
        perror(argv[1]);
        return 2;
    }
    int out = mkstemp(guest_path);
    if (out < 0) {
        perror("mkstemp");
        return 2;
    }
    atexit(remove_guest);
    char buf[65536];
    char magic[4] = {0};
    size_t total = 0;
    ssize_t n;
    while ((n = read(in, buf, sizeof(buf))) > 0) {
        if (total < sizeof(magic))
            memcpy(magic + total, buf, (size_t)n < sizeof(magic) - total ? (size_t)n : sizeof(magic) - total);
        total += (size_t)n;
        if (write(out, buf, (size_t)n) != n) {
            perror("write");
            return 2;
        }
    }
    close(in);
    fchmod(out, 0700);
    close(out);
    if (total < sizeof(magic) || memcmp(magic, "\x7f" "ELF", 4))
        return 0; // not an ELF guest: box64 would hand it to the host (see header)
    return run_box64(argc, argv, env);
}

