#!/usr/bin/env bash
#
# mayhem/test.sh — RUN box64's own ctest suite (built by mayhem/build.sh in mayhem/build-tests).
# Each upstream test runs box64 on a prebuilt guest program (tests/testNN, tests32/testNN) and compares
# its stdout byte-for-byte with the committed reference output (tests/refNN.txt) via runTest.cmake —
# a golden-output oracle, so a no-op box64 fails it.
set -uo pipefail
[ -n "${SOURCE_DATE_EPOCH:-}" ] || unset SOURCE_DATE_EPOCH
: "${MAYHEM_JOBS:=$(nproc)}"
: "${SRC:=/mayhem}"
cd "$SRC"

emit_ctrf() {
  local tool="$1" passed="$2" failed="$3" skipped="${4:-0}" pending="${5:-0}" other="${6:-0}"
  local tests=$(( passed + failed + skipped + pending + other ))
  cat > "${CTRF_REPORT:-$SRC/ctrf-report.json}" <<JSON
{
  "results": {
    "tool": { "name": "$tool" },
    "summary": {
      "tests": $tests,
      "passed": $passed,
      "failed": $failed,
      "pending": $pending,
      "skipped": $skipped,
      "other": $other
    }
  }
}
JSON
  printf 'CTRF {"results":{"tool":{"name":"%s"},"summary":{"tests":%d,"passed":%d,"failed":%d,"pending":%d,"skipped":%d,"other":%d}}}\n' \
    "$tool" "$tests" "$passed" "$failed" "$pending" "$skipped" "$other"
  [ "$failed" -eq 0 ]
}

B="$SRC/mayhem/build-tests"
if [ ! -x "$B/box64" ] || [ ! -f "$B/CTestTestfile.cmake" ]; then
  echo "test.sh: $B/box64 or its ctest files missing — mayhem/build.sh did not build the test tree" >&2
  emit_ctrf cmake-ctest 0 1 0
  exit 1
fi

EXCLUDE="${BOX64_TEST_EXCLUDE:-}"
log="$(mktemp)"
(cd "$B" && ctest -j"$MAYHEM_JOBS" --timeout 120 --output-on-failure ${EXCLUDE:+-E "$EXCLUDE"}) 2>&1 | tee "$log"

total=$(sed -nE 's/.*tests passed, ([0-9]+) tests? failed out of ([0-9]+).*/\2/p' "$log" | tail -1)
failed=$(sed -nE 's/.*tests passed, ([0-9]+) tests? failed out of ([0-9]+).*/\1/p' "$log" | tail -1)
rm -f "$log"
if [ -z "$total" ] || [ "$total" -eq 0 ]; then
  echo "test.sh: could not parse a ctest summary" >&2
  emit_ctrf cmake-ctest 0 1 0
  exit 1
fi
emit_ctrf cmake-ctest $(( total - failed )) "$failed" 0
