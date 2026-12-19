#!/usr/bin/env bash
# tests/grown/regress/run.sh -- the grown regression corpus runner, AIR-SIDE
# ONLY (the boundary is the .air emission; the backend that executed these
# programs is being rebuilt, and the `-- EXIT:` pins stay in the headers for
# it).
#
#   pfrontc case.pie            # front end -> FILE.air (AIR 4, the default)
#   AIR/build/air4 check        # the module must be accepted
#
# A case can fail at distinct stages, and the runner keeps them apart:
#   FRONT    -- pfrontc reported source errors
#   NOLOWER  -- AIR 4 lowering refused a clean source (first diagnostic shown)
#   VERIFY   -- the emitted .air was rejected by `air4 check` (a bug, must be 0)
#   CRASH    -- a tool died                                              (must be 0)
#
# Usage: bash tests/grown/regress/run.sh [case ...]   (default: all cases)
set -u
cd "$(dirname "$0")/../../.." || exit 2
BIN="${PFRONT_BIN:-./pfrontc}"
BIN_ABS=$(cd "$(dirname "$BIN")" && pwd)/$(basename "$BIN")
AIR4="${AIR4_BIN:-./AIR/build/air4}"
LEDGER=tests/grown/AIR4_KNOWN.tsv
known_hit() { awk -F'\t' -v s="$1" -v f="$2" '$1==s && $2==f {found=1} END {exit !found}' "$LEDGER" 2>/dev/null; }
W=tmp/grown-regress
rm -rf "$W"; mkdir -p "$W"

pass=0; known=0; front=0; nolower=0; verify=0; crash=0
failed=""

run_one() {
    local f="$1"
    local n
    n=$(basename "$f" .pie)
    local art="${f%.pie}.air"
    rm -f "$art"
    "$BIN_ABS" "$f" --plain >"$W/$n.front.log" 2>&1
    local rc=$?
    # rc=3 is exactly the AIR 4 lowering refusal (source errors exit 2; a
    # dying tool exits higher). The refusal prints either pfront_main's
    # "refusing to emit AIR 4" (source-error path) or air4_emit's own
    # "no AIR 4 file written" diagnostic (clean-source path).
    if [ "$rc" -eq 3 ]; then
        if known_hit NOLOWER "$f"; then
            printf '  known  %-24s (AIR4_KNOWN: AIR 4 subset gap)\n' "$n"
            known=$((known+1)); rm -f "$art"; return
        fi
        printf '  NOLOWER %-24s (%s)\n' "$n" "$(grep -m1 -E 'AIR 4 lowering|refusing to emit' "$W/$n.front.log" | cut -c1-90)"
        nolower=$((nolower+1)); failed="$failed $n"; rm -f "$art"; return
    fi
    if [ $rc -gt 3 ]; then
        printf '  CRASH  %-24s (pfrontc rc=%s)\n' "$n" "$rc"
        crash=$((crash+1)); failed="$failed $n"; return
    fi
    if echo "$(cat "$W/$n.front.log")" | grep -qE "errors=[1-9]|refusing to emit"; then
        printf '  FRONT  %-24s (%s)\n' "$n" "$(grep -m1 -iE 'error|refusing' "$W/$n.front.log" | cut -c1-90)"
        front=$((front+1)); failed="$failed $n"; rm -f "$art"; return
    fi
    if [ ! -f "$art" ]; then
        printf '  NOLOWER %-24s (%s)\n' "$n" "$(head -1 "$W/$n.front.log" | cut -c1-90)"
        nolower=$((nolower+1)); failed="$failed $n"; return
    fi
    if ! "$AIR4" check "$art" >"$W/$n.v" 2>&1; then
        if known_hit VERIFY "$f"; then
            printf '  known  %-24s (AIR4_KNOWN: checker rejects the emitted text)\n' "$n"
            known=$((known+1)); rm -f "$art"; return
        fi
        printf '  VERIFY %-24s (%s)\n' "$n" "$(head -1 "$W/$n.v" 2>/dev/null | cut -c1-90)"
        verify=$((verify+1)); failed="$failed $n"; rm -f "$art"; return
    fi
    printf '  ok     %-24s (emitted + checked)\n' "$n"
    pass=$((pass+1))
    rm -f "$art"
}

cases=("$@")
if [ ${#cases[@]} -eq 0 ]; then
    cases=(tests/grown/regress/*.pie)
fi

for f in "${cases[@]}"; do
    run_one "$f"
done

echo "---"
echo "grown regress (emission+verify): pass=$pass known=$known front=$front nolower=$nolower verify=$verify crash=$crash"
# keep the tree clean: the emitted .air artifacts are scratch
rm -f tests/grown/regress/*.air
if [ $((front+nolower+verify+crash)) -gt 0 ]; then
    echo "failed:$failed"
    exit 1
fi
exit 0
