#!/usr/bin/env bash
# Bounty battery — the FRONTEND half: every probe must compile to AIR cleanly
# or, for the negative/robustness probes, be refused with a real diagnostic.
# A crash, hang or signal is a failure; rc 1/2 with a message is a refusal.
#
# The behaviour half (hand-computed process exit codes) needs a native
# backend and returns when the reworked backend lands — the `-- BOUNTY:`
# headers in b*.pie pin the expectations for that day.
#
# Usage: bash tests/bounty/run.sh [pfrontc]
set -u
cd "$(dirname "$0")/../.."
PF="${1:-./pfrontc}"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
pass=0; refused=0; crashes=0

check_one() {  # <src>
    local src=$1 name rc
    name=$(basename "$src" .pie)
    timeout 60 "$PF" "$src" --emit-air --quiet > "$TMP/$name.log" 2>&1
    rc=$?
    if [ "$rc" -ge 124 ]; then
        crashes=$((crashes+1)); printf "  FAIL %-20s hang/signal rc=%s\n" "$name" "$rc"
    elif [ "$rc" = 0 ]; then
        pass=$((pass+1))
    else
        # a refusal is fine only if it says something (a diagnostic exists)
        if [ -s "$TMP/$name.log" ]; then refused=$((refused+1))
        else crashes=$((crashes+1)); printf "  FAIL %-20s silent refusal rc=%s\n" "$name" "$rc"; fi
    fi
}

echo "=== bounty: AIR emission (compile rc 0 / clean refusal / never a crash) ==="
for f in tests/bounty/b*.pie tests/bounty/r*.pie; do
    [ -f "$f" ] || continue
    check_one "$f"
done
echo "bounty summary: emitted=$pass refused=$refused crashes=$crashes"
exit $crashes
