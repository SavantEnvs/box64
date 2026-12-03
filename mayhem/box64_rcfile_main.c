// SPDX-License-Identifier: MIT
//
// mayhem/box64_rcfile_main.c — box64's own entry (src/main.c: initialize() + emulate() from src/core.c)
// with the fuzz input as box64's rcfile: `box64-rcfile <rcfile> <guest> [args...]` runs
// `BOX64_RCFILE=<rcfile> box64 <guest> [args...]`. The rcfile is parsed by src/tools/env.c
// (InitializeEnvFiles -> initializeEnvFile: [name]/[*]/[*wild*] sections, per-variable value parsers)
// and its entries are applied to the guest named by the section (ApplyEnvFileEntry).
// The guest is a fixed, upstream test program; nothing is kept across runs.
#define _GNU_SOURCE
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "core.h"

extern char **environ;

int main(int argc, const char **argv, char **env)
{
    (void)env;
    if (argc < 3) {
        fprintf(stderr, "usage: %s <box64rc> <guest-elf> [args...]\n", argv[0]);
        return 2;
    }
    if (setenv("BOX64_RCFILE", argv[1], 1))
        return 2;

    // box64 renames the process by sliding the argv strings in place (src/core.c initialize()), which
    // assumes they are contiguous as the kernel lays them out: rebuild that layout without the rcfile.
    int nargc = argc - 1;
    size_t len = 0;
    for (int i = 0; i < argc; ++i)
        if (i != 1)
            len += strlen(argv[i]) + 1;
    char *block = calloc(1, len + 1);
    const char **nargv = calloc((size_t)nargc + 1, sizeof(char *));
    if (!block || !nargv)
        return 2;
    char *p = block;
    for (int i = 0, j = 0; i < argc; ++i) {
        if (i == 1)
            continue;
        nargv[j++] = p;
        p = stpcpy(p, argv[i]) + 1;
    }

    x64emu_t *emu = NULL;
    elfheader_t *elf_header = NULL;
    if (initialize(nargc, nargv, environ, &emu, &elf_header, 1))
        return -1;
    return emulate(emu, elf_header);
}
