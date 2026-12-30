#!/usr/bin/env bash
# Stage-1 gate: the TypeTable subtype procedure (theory_subtype_tt) must agree
# with the existing engine on every query the bridge asks, and with the flat
# relation on every decided query.
#
# The compiler runs with --subtype-tt-diff, which prints one
# "SUBTYPE-TT CMP <agree|unknown>" line per comparison and a
# "SUBTYPE-TT MISMATCH" line for each disagreement. The gate fails on any
# mismatch, on any error, and when it sees no comparisons at all (a vacuous
# pass would hide a bridge that stopped asking).
set -u
cd "$(dirname "$0")/../.." || exit 1
PF="${PFRONTC:-./pfrontc}"
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
python3 tests/subtype_tt/gen.py 5 > "$W/stress.pie" || exit 1
out=$("$PF" "$W/stress.pie" -o /dev/null --subtype-tt-diff 2>/dev/null)
rc=$?
# Exit 2 is errors; 1 and 3 are warnings only (the stress file is all warnings).
if [ "$rc" -eq 2 ] || printf '%s\n' "$out" | grep -q "error\["; then
    echo "subtype-tt: the stress file reports errors (rc $rc)"; exit 1
fi
mism=$(printf '%s\n' "$out" | grep -c "SUBTYPE-TT MISMATCH")
cmp=$(printf '%s\n' "$out" | grep -c "SUBTYPE-TT CMP")
unk=$(printf '%s\n' "$out" | grep -c "SUBTYPE-TT CMP unknown")
if [ "$mism" -ne 0 ]; then
    printf '%s\n' "$out" | grep "SUBTYPE-TT MISMATCH" | head -20
    echo "subtype-tt: FAIL — $mism disagreement(s) between the engine and theory_subtype_tt"
    exit 1
fi
# The flat relation (TypeTable.subtype, which the solver consults for every shaped
# type) is the second oracle: it must agree with the procedure on every decided pair.
fmism=$(printf '%s\n' "$out" | grep -c "SUBTYPE-FLAT MISMATCH")
fcmp=$(printf '%s\n' "$out" | grep -c "SUBTYPE-FLAT CMP")
if [ "$fmism" -ne 0 ]; then
    printf '%s\n' "$out" | grep "SUBTYPE-FLAT MISMATCH" | head -20
    echo "subtype-tt: FAIL — $fmism disagreement(s) between the flat relation and theory_subtype_tt"
    exit 1
fi
if [ "$fcmp" -eq 0 ]; then
    echo "subtype-tt: FAIL — no flat-relation comparisons ran"
    exit 1
fi
if [ "$cmp" -eq 0 ]; then
    echo "subtype-tt: FAIL — no bridge comparisons ran (the bridge stopped asking)"
    exit 1
fi
echo "subtype-tt: engine and theory_subtype_tt agree on all $cmp bridge comparisons ($unk unknown); flat relation agrees on all $fcmp comparisons (stride 5)"
