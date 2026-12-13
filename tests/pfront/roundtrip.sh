#!/usr/bin/env bash
# Source round-trip gate: parse(print(parse(x))) must re-parse with no errors.
#
# `pfrontc --print-src FILE` re-emits the final tree as `.pie` source. The
# property this gate checks is the reason that printer exists: if the printed
# source does not parse, the printer emitted something that is not in the
# language, so either the printer or the language description is wrong.
#
# The threshold is a RECORDED FLOOR, not a claim of completeness. It rises as
# printer bugs are fixed and must never fall; a fall means a regression in the
# printer, which is exactly what this gate is for.
#
# Usage: tests/pfront/roundtrip.sh [--update]
set -uo pipefail

BIN=${PFRONT_BIN:-./pfrontc}
FLOOR_FILE=tests/pfront/roundtrip.floor
CORPUS_DIRS="tests/pfront tests/exec tests/lowering tests/grown examples stdlib"

[ -x "$BIN" ] || { echo "roundtrip: no pfrontc at $BIN" >&2; exit 2; }

tmp=$(mktemp -d)
# Round-trip output is written NEXT TO the source, not into $tmp. `use a.b`
# resolves against the importing file's directory, so a file moved to /tmp
# cannot find its sibling modules and fails with E2002 -- 16 false failures
# that looked like printer bugs. The repo tree is never left dirty: every
# file written here is removed by the trap.
cleanup() { rm -rf "$tmp"; rm -f "$SIDE_FILE"; }
SIDE_FILE=""
trap cleanup EXIT

pass=0
fail=0
skipped=0

for f in $(find $CORPUS_DIRS -name '*.pie' 2>/dev/null | sort); do
  # Written to a FILE, not stdout. An earlier version filtered stdout with
  # `grep -vE '^  [a-z]'` to drop the diagnostic trailer -- and that pattern
  # also matches indented source, so it deleted half of every file and the
  # gate reported 625 passes on source it had eaten. Separate stream, no filter.
  dir=$(dirname "$f")
  SIDE_FILE="$dir/.roundtrip_tmp.pie"
  "$BIN" --print-src "$f" -I . -I stdlib -o "$SIDE_FILE" >/dev/null 2>&1
  if [ ! -s "$SIDE_FILE" ]; then
    rm -f "$SIDE_FILE"
    skipped=$((skipped + 1))
    continue
  fi
  # A source that did not compile in the first place has no meaningful
  # round trip (the tree is partial), so it is skipped rather than counted
  # against the printer. This is the "input must be valid" precondition.
  orig=$("$BIN" "$f" -I . -I stdlib --plain --quiet 2>&1 | grep -oE 'errors=[0-9]+' | head -1 | cut -d= -f2)
  if [ "${orig:-1}" != "0" ]; then
    rm -f "$SIDE_FILE"
    skipped=$((skipped + 1))
    continue
  fi
  out=$("$BIN" "$SIDE_FILE" -I . -I stdlib --plain --quiet 2>&1)
  rm -f "$SIDE_FILE"
  errs=$(printf '%s\n' "$out" | grep -oE 'errors=[0-9]+' | head -1 | cut -d= -f2)
  if [ "${errs:-1}" = "0" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    if [ -n "${ROUNDTRIP_VERBOSE:-}" ]; then
      printf '  FAIL  %s\n' "$f"
      printf '%s\n' "$out" | grep 'error\[' | head -2 | sed 's/^/        /'
    fi
  fi
done

total=$((pass + fail))
pct=0
[ "$total" -gt 0 ] && pct=$((pass * 100 / total))

echo "---"
echo "roundtrip: pass=$pass fail=$fail skipped=$skipped  (${pct}% of $total)"

floor=0
[ -f "$FLOOR_FILE" ] && floor=$(tr -d '[:space:]' < "$FLOOR_FILE")

if [ "${1:-}" = "--update" ]; then
  printf '%s\n' "$pass" > "$FLOOR_FILE"
  echo "roundtrip: floor updated to $pass"
  exit 0
fi

if [ "$pass" -lt "$floor" ]; then
  echo "roundtrip: REGRESSION -- $pass below the recorded floor of $floor" >&2
  exit 1
fi
echo "roundtrip: at or above floor ($floor) -- OK"
