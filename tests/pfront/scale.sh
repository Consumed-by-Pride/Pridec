#!/usr/bin/env bash
# Scale regression: a file with more than 16384 distinct names must compile.
# The name table once had 16384 buckets for up to 65536 names; past 16384 names
# the probe found no empty bucket and the lookup returned 0 silently, so the
# prelude import was lost and the front end reported E3001 at 0:0. The file
# fails with exit 2 on that build and passes (warnings only, exit 3) now.
set -u
cd "$(dirname "$0")/../.." || exit 1
PF="${PFRONTC:-./pfrontc}"
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
{
    echo 'fn main(_) -> i64 { return 0; }'
    for i in $(seq 0 16999); do echo "fn n$i(x : i64) -> i64 { return x; }"; done
} > "$W/names.pie"
out=$("$PF" "$W/names.pie" -o /dev/null 2>&1)
rc=$?
if [ "$rc" -eq 2 ] || printf '%s\n' "$out" | grep -q "E3001\|error\["; then
    printf '%s\n' "$out" | grep "error\[" | head -3
    echo "scale: FAIL — 17000 names produced errors (rc $rc)"; exit 1
fi
echo "scale: 17000 distinct names compile without errors (rc $rc)"
