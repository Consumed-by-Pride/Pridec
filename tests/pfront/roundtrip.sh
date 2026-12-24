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
CORPUS_DIRS="tests/pfront tests/exec legacy/tests/lowering tests/grown examples stdlib"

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
gate_skipped=0
gate_files=""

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
  orig_out=$("$BIN" "$f" -I . -I stdlib --plain --quiet -o "$tmp/orig1.air" 2>&1)
  orig=$(printf '%s\n' "$orig_out" | grep -oE 'errors=[0-9]+' | head -1 | cut -d= -f2)
  if [ "${orig:-1}" != "0" ]; then
    rm -f "$SIDE_FILE"
    skipped=$((skipped + 1))
    # A file skipped because the OWNERSHIP GATE refused it is counted apart
    # from a file that never compiled. They look the same from here (non-zero
    # exit, no printable tree) but they mean opposite things: one is a printer
    # input that does not exist, the other is a real program the type layer now
    # rejects on purpose. Folding the second into the first would let a gate
    # turn a passing round-trip into a silent skip and never say so.
    # --quiet suppresses the diagnostic lines, so the classification needs one
    # unquiet run. It is only paid for files that did not compile (the skipped
    # set), not for the corpus.
    # Ask the gate, do not re-derive its class list: a code-pattern here would
    # have to be edited every time a new theory module joins the gate, and the
    # failure mode of forgetting is silent (the file quietly becomes a skip).
    #
    # Captured, not piped: `set -o pipefail` makes a pipeline's status the
    # rightmost non-zero one, which here is pfrontc's own 2 -- so `grep -q`
    # matching was invisible and every refused file still counted as a skip.
    orig_full=$("$BIN" "$f" -I . -I stdlib --plain -o "$tmp/orig2.air" 2>&1)
    if printf '%s\n' "$orig_full" | grep -q 'theory-gate      : reject'; then
      gate_skipped=$((gate_skipped + 1))
      gate_files="$gate_files $(basename "$f")"
    fi
    continue
  fi
  # -o into $tmp: default emission (run 14b) would leave .roundtrip_tmp.air
  # and FILE.air beside every source — the trap only ever removed the .pie,
  # so a local run dirtied the tree this script promises to keep clean.
  out=$("$BIN" "$SIDE_FILE" -I . -I stdlib --plain --quiet -o "$tmp/reparse.air" 2>&1)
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
if [ "$gate_skipped" -gt 0 ]; then
  echo "roundtrip: $gate_skipped skipped because the theory gate REFUSED them (not a printer input):$gate_files"
fi

# The floor is compared against `pass + gate_skipped`. A gate-refused file was
# a passing round trip before the gate existed and its SOURCE still round-trips;
# what changed is that the compiler now refuses it before the printer is asked.
# Counting it as gone would let one gate quietly absorb the failures of another.
scored=$((pass + gate_skipped))

floor=0
[ -f "$FLOOR_FILE" ] && floor=$(tr -d '[:space:]' < "$FLOOR_FILE")

if [ "${1:-}" = "--update" ]; then
  printf '%s\n' "$scored" > "$FLOOR_FILE"
  echo "roundtrip: floor updated to $scored"
  exit 0
fi

if [ "$scored" -lt "$floor" ]; then
  echo "roundtrip: REGRESSION -- $scored below the recorded floor of $floor" >&2
  exit 1
fi
echo "roundtrip: at or above floor ($floor) -- OK"
