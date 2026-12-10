#!/usr/bin/env bash
# tests/grown/regress/run.sh -- the grown regression corpus runner, AIR-SIDE
# ONLY (the boundary is the .air emission; the backend that executed these
# programs is being rebuilt, and the `-- EXIT:` pins stay in the headers for
# it).
#
#   pfrontc case.pie --emit-air-low      # front end -> LOW AIR
#   airtool verify-low / verify / lint   # the module must be accepted
#
# A case can fail at distinct stages, and the runner keeps them apart:
#   FRONT    -- pfrontc reported errors (front end or lowering refusal)
#   NOLOWER  -- pfrontc hit a construct it does not lower yet (first diagnostic shown)
#   VERIFY   -- the emitted .air was rejected by verify-low/verify/lint (a bug, must be 0)
#   CRASH    -- a tool died                                              (must be 0)
#
# Usage: bash tests/grown/regress/run.sh [case ...]   (default: all cases)
set -u
cd "$(dirname "$0")/../../.." || exit 2
BIN="${PFRONT_BIN:-./pfrontc}"
BIN_ABS=$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")
AT="${AIRTOOL_BIN:-./tmp/airtool}"
W=tmp/grown-regress
rm -rf "$W"; mkdir -p "$W"

pass=0; front=0; nolower=0; verify=0; crash=0
failed=""

run_one() {
    local f="$1"
    local n
    n=$(basename "$f" .pie)
    local low="$W/$n.low.air"
    rm -f "$low"
    PFRONT_LOW_OUT="$low" "$BIN_ABS" "$f" --emit-air-low --plain >"$W/$n.front.log" 2>&1
    local rc=$?
    if [ $rc -ge 3 ]; then
        printf '  CRASH  %-24s (pfrontc rc=%s)\n' "$n" "$rc"
        crash=$((crash+1)); failed="$failed $n"; return
    fi
    if echo "$(cat "$W/$n.front.log")" | grep -qE "errors=[1-9]|refusing to emit|air-low: error"; then
        printf '  FRONT  %-24s (%s)\n' "$n" "$(grep -m1 -iE 'error|refusing' "$W/$n.front.log" | cut -c1-90)"
        front=$((front+1)); failed="$failed $n"; return
    fi
    if [ ! -f "$low" ]; then
        printf '  NOLOWER %-24s (%s)\n' "$n" "$(head -1 "$W/$n.front.log" | cut -c1-90)"
        nolower=$((nolower+1)); failed="$failed $n"; return
    fi
    if ! "$AT" verify-low "$low" >"$W/$n.v" 2>&1 \
       || ! "$AT" verify "$low" >"$W/$n.v2" 2>&1 \
       || ! "$AT" lint "$low" >"$W/$n.l" 2>&1; then
        printf '  VERIFY %-24s (%s)\n' "$n" "$(head -1 "$W/$n.v" 2>/dev/null | cut -c1-90)"
        verify=$((verify+1)); failed="$failed $n"; return
    fi
    printf '  ok     %-24s (emitted + verified)\n' "$n"
    pass=$((pass+1))
}

cases=("$@")
if [ ${#cases[@]} -eq 0 ]; then
    cases=(tests/grown/regress/*.pie)
fi

for f in "${cases[@]}"; do
    run_one "$f"
done

echo "---"
echo "grown regress (emission+verify): pass=$pass front=$front nolower=$nolower verify=$verify crash=$crash"
# keep the tree clean: the emitted .air artifacts are scratch
rm -f tests/grown/regress/*.air
if [ $((front+nolower+verify+crash)) -gt 0 ]; then
    echo "failed:$failed"
    exit 1
fi
exit 0
