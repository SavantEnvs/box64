#!/usr/bin/env bash
#
# mayhem/build.sh — build box64 twice, out of tree (both build dirs are gitignored by mayhem/.gitignore):
#   1. mayhem/build-fuzz  — the fuzz targets: box64's real entry (initialize(); see the drivers), AFL-instrumented (afl-clang-fast),
#                           UBSan halting, DWARF 3, with our main() drivers (see below)
#                           → /mayhem/box64-afl, /mayhem/box64-rcfile-afl (Mayhemfiles: `afl: true`, `@@`).
#   2. mayhem/build-tests — box64 with its NORMAL flags, for upstream's ctest suite (mayhem/test.sh).
#
# Why no ASan: box64 replaces the process-global allocator and loader entry points for its guests
# (src/guestalloc.c exports malloc/free/calloc/realloc, src/libtools/libdl.c exports dlsym, custommem.c
# mmap). Under ASan every run dies in the runtime's own init ("CHECK failed: asan_posix.cpp:125
# tsd_key_inited"), so ASan is stripped from SANITIZER_FLAGS and UBSan kept, halting.
# UBSan checks relaxed (each fires on every guest program, from by-design emulator code):
#   function    — box64's exported dlsym is called by UBSan's symbolizer init and trips the indirect-call
#                 type check (elfhacks.c eh_iterate_callback), which then deadlocks in UBSan's init mutex.
#   alignment   — guest instruction fetch / guest memory accesses are unaligned by nature (x64run_private.c).
#   shift-base  — emulated x86 shifts operate on signed ints (x64primop.c, elfhash.c).
set -euo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH

: "${SANITIZER_FLAGS=-fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer}"
: "${DEBUG_FLAGS:=-g -gdwarf-3}"
: "${CC:=clang}" ; : "${CXX:=clang++}"
: "${MAYHEM_JOBS:=$(nproc)}"
: "${COVERAGE_FLAGS=}"
: "${SRC:=/mayhem}"
export SANITIZER_FLAGS DEBUG_FLAGS CC CXX MAYHEM_JOBS COVERAGE_FLAGS

cd "$SRC"

# Sanitizer set for box64: drop ASan (see above), keep everything else.
FUZZ_SAN="$SANITIZER_FLAGS"
FUZZ_SAN="${FUZZ_SAN//-fsanitize=address,undefined/-fsanitize=undefined}"
FUZZ_SAN="${FUZZ_SAN//-fsanitize=undefined,address/-fsanitize=undefined}"
FUZZ_SAN="${FUZZ_SAN//address,/}"
FUZZ_SAN="${FUZZ_SAN//,address/}"
FUZZ_SAN="${FUZZ_SAN//-fsanitize=address/}"
if [[ "$FUZZ_SAN" == *-fsanitize=* ]]; then
  FUZZ_SAN="$FUZZ_SAN -fno-sanitize=function,alignment,shift-base"
fi
FUZZ_LINK=""
[[ "$FUZZ_SAN" == *-fsanitize=*undefined* ]] && FUZZ_LINK="-fsanitize=undefined"

# box64's documented x86_64-host configuration (interpreter only, no dynarec); BOX32 is ON by default.
COMMON_OPTS=(-DLD80BITS=1 -DNOALIGN=1 -DCMAKE_BUILD_TYPE=RelWithDebInfo)

# 1) Fuzz build. CC is passed through the environment (never -DCMAKE_C_COMPILER, docs: re-run safety).
CC=afl-clang-fast CXX=afl-clang-fast++ cmake -S "$SRC" -B "$SRC/mayhem/build-fuzz" "${COMMON_OPTS[@]}" \
  -DCMAKE_C_FLAGS="$FUZZ_SAN $DEBUG_FLAGS" \
  -DCMAKE_CXX_FLAGS="$FUZZ_SAN $DEBUG_FLAGS" \
  -DCMAKE_EXE_LINKER_FLAGS="$FUZZ_LINK"
cmake --build "$SRC/mayhem/build-fuzz" -j"$MAYHEM_JOBS"
# The fuzz targets are box64 linked exactly as CMake links it (same objects, flags and libraries, from
# CMake's own link line), with src/main.c's object swapped for one of our drivers:
#   mayhem/box64_file_main.c   -> /mayhem/box64-afl         (guest ELF = fuzz input; elf64/elf32 targets)
#   mayhem/box64_rcfile_main.c -> /mayhem/box64-rcfile-afl  (box64rc = fuzz input; rcfile target)
FB="$SRC/mayhem/build-fuzz"
for drv in box64_file_main:box64-afl box64_rcfile_main:box64-rcfile-afl; do
  src="${drv%%:*}" out="${drv##*:}"
  # Compiled exactly like box64's own sources (mainobj's defines, includes and flags), so the driver
  # sees box64's structs (box64context_t) with the same layout (BOX32, LD80BITS, ...).
  FLAGS_MAKE="$FB/CMakeFiles/mainobj.dir/flags.make"
  C_DEFINES="$(sed -n 's/^C_DEFINES = //p' "$FLAGS_MAKE")"
  C_INCLUDES="$(sed -n 's/^C_INCLUDES = //p' "$FLAGS_MAKE")"
  C_FLAGS="$(sed -n 's/^C_FLAGS = //p' "$FLAGS_MAKE")"
  [[ "$C_DEFINES" == *-DBOX32* ]] || { echo "build.sh: unexpected mainobj flags.make" >&2; exit 1; }
  eval "afl-clang-fast $C_DEFINES $C_INCLUDES $C_FLAGS -I\"$FB\" -c \"$SRC/mayhem/$src.c\" -o \"$FB/$src.o\""
  LINK="$(cat "$FB/CMakeFiles/box64.dir/link.txt")"
  LINK="${LINK/CMakeFiles\/mainobj.dir\/src\/main.c.o/$src.o}"
  LINK="${LINK/ -o box64 / -o $out }"
  [[ "$LINK" == *"$src.o"*"-o $out "* ]] || { echo "build.sh: unexpected box64 link line" >&2; exit 1; }
  (cd "$FB" && eval "$LINK")
  install -m 0755 "$FB/$out" "/mayhem/$out"
done

# 2) Test build with box64's normal flags (functional oracle for mayhem/test.sh).
cmake -S "$SRC" -B "$SRC/mayhem/build-tests" "${COMMON_OPTS[@]}" \
  -DCMAKE_C_FLAGS="$COVERAGE_FLAGS" -DCMAKE_CXX_FLAGS="$COVERAGE_FLAGS" \
  -DCMAKE_EXE_LINKER_FLAGS="$COVERAGE_FLAGS"
cmake --build "$SRC/mayhem/build-tests" -j"$MAYHEM_JOBS"
