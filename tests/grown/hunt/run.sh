#!/usr/bin/env bash
# tests/grown/hunt/run.sh -- classify every bug repro, AIR-SIDE ONLY.
#
# Each B*.pie is a minimal repro of one confirmed compiler bug (BUGS.md has
# the ledger); each z*.pie is a regression guard for a shape that works.
# The repros' original failure modes were execution-level (WRONG/SIGNAL/CC:
# wrong values, traps, gcc refusing the generated C) -- those stages live
# BELOW the .air boundary now and are suspended until the backend is
# rebuilt. What is pinned here is the frontier the boundary can see:
#
#   FRONT    pfrontc refused the program (front end / lowering refusal)
#   NOLOWER  pfrontc hit a construct it does not lower yet
#   VERIFY   the emitted .air was rejected by verify-low/verify/lint   (bug, must be 0)
#   EMITTED  the program made it to a verified low .air (was: CC/WRONG/SIGNAL/OK)
set -u
cd "$(dirname "$0")/../../.."
PF="${PFRONT_BIN:-./pfrontc}"; AT="${AIRTOOL_BIN:-./tmp/airtool}"
W=/tmp/grown-hunt
rm -rf "$W"; mkdir -p "$W"
verify=0; crash=0
for f in tests/grown/hunt/B*.pie tests/grown/hunt/z*.pie; do
  [ -f "$f" ] || continue
  base=$(basename "$f" .pie)
  low="$W/$base.low.air"; rm -f "$low"
  out=$(PFRONT_LOW_OUT="$low" "$PF" "$f" --emit-air-low --plain 2>&1); rc=$?
  if [ $rc -ge 3 ]; then echo "  CRASH   $base (pfrontc rc=$rc)"; crash=$((crash+1)); continue; fi
  if echo "$out" | grep -qE "errors=[1-9]|refusing to emit|air-low: error"; then
      echo "  FRONT   $base ($(echo "$out" | grep -m1 -iE 'error|refusing' | cut -c1-90))"
  elif [ ! -f "$low" ]; then
      echo "  NOLOWER $base ($(echo "$out" | head -1 | cut -c1-90))"
  elif "$AT" verify-low "$low" >"$W/$base.v" 2>&1 \
    && "$AT" verify "$low" >"$W/$base.v2" 2>&1 \
    && "$AT" lint "$low" >"$W/$base.l" 2>&1; then
      echo "  EMITTED $base"
  else
      echo "  VERIFY  $base ($(head -1 "$W/$base.v" | cut -c1-90))"; verify=$((verify+1))
  fi
  rm -f "$low"
done
if [ $verify -ne 0 ] || [ $crash -ne 0 ]; then exit 1; fi
exit 0
