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
#   FRONT    pfrontc refused the program (source errors)
#   NOLOWER  AIR 4 lowering refused a clean source
#   VERIFY   the emitted .air was rejected by `air4 check`              (bug, must be 0)
#   EMITTED  the program made it to an air4-checked FILE.air (was: CC/WRONG/SIGNAL/OK)
set -u
cd "$(dirname "$0")/../../.."
PF="${PFRONT_BIN:-./pfrontc}"; AIR4="${AIR4_BIN:-./AIR/build/air4}"
LEDGER=tests/grown/AIR4_KNOWN.tsv
known_hit() { awk -F'\t' -v s="$1" -v f="$2" '$1==s && $2==f {found=1} END {exit !found}' "$LEDGER" 2>/dev/null; }
W=/tmp/grown-hunt
rm -rf "$W"; mkdir -p "$W"
verify=0; crash=0
for f in tests/grown/hunt/B*.pie tests/grown/hunt/z*.pie; do
  [ -f "$f" ] || continue
  base=$(basename "$f" .pie)
  art="${f%.pie}.air"; rm -f "$art"
  out=$("$PF" "$f" --plain 2>&1); rc=$?
  if [ "$rc" -eq 3 ]; then
      echo "  NOLOWER $base ($(echo "$out" | grep -m1 -E 'AIR 4 lowering|refusing to emit' | cut -c1-90))"
  elif [ $rc -gt 3 ]; then
      echo "  CRASH   $base (pfrontc rc=$rc)"; crash=$((crash+1)); rm -f "$art"; continue
  elif echo "$out" | grep -qE "errors=[1-9]|refusing to emit"; then
      echo "  FRONT   $base ($(echo "$out" | grep -m1 -iE 'error|refusing' | cut -c1-90))"
  elif [ ! -f "$art" ]; then
      echo "  NOLOWER $base ($(echo "$out" | head -1 | cut -c1-90))"
  elif "$AIR4" check "$art" >"$W/$base.v" 2>&1; then
      echo "  EMITTED $base"
  elif known_hit VERIFY "$f"; then
      echo "  known   $base (AIR4_KNOWN: checker rejects the emitted text)"
  else
      echo "  VERIFY  $base ($(head -1 "$W/$base.v" | cut -c1-90))"; verify=$((verify+1))
  fi
  rm -f "$art"
done
if [ $verify -ne 0 ] || [ $crash -ne 0 ]; then exit 1; fi
exit 0
