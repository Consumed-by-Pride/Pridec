#!/usr/bin/env bash
# Stage-1 gate: the TypeTable subtype procedure (theory_subtype_tt) must agree
# with the existing engine on every query the bridge asks, and with the flat
# relation on every decided query. Two pools are checked:
#   set    primitives, closed records, nominal types, and set operators
#          (the engine decides these; the flat relation is the second oracle)
#   shape  tuples, arrays, slices, functions, references, and nominal types
#          (the bridge refuses these; only the flat relation is an oracle)
#
# The compiler runs with --subtype-tt-diff, which prints one
# "SUBTYPE-<TT|FLAT> CMP <agree|unknown>" line per comparison and a
# "... MISMATCH" line for each disagreement. The gate fails on any mismatch, on
# any error, and when a leg sees no comparisons (a vacuous pass would hide a
# bridge that stopped asking).
set -u
cd "$(dirname "$0")/../.." || exit 1
PF="${PFRONTC:-./pfrontc}"
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
fail=0
for pool in set shape; do
    python3 tests/subtype_tt/gen.py 5 "$pool" > "$W/$pool.pie" || { fail=1; continue; }
    out=$("$PF" "$W/$pool.pie" -o /dev/null --subtype-tt-diff 2>/dev/null)
    rc=$?
    # Exit 2 is errors; 1 and 3 are warnings only.
    if [ "$rc" -eq 2 ] || printf '%s\n' "$out" | grep -q "error\["; then
        echo "subtype-tt [$pool]: the stress file reports errors (rc $rc)"; fail=1; continue
    fi
    tmis=$(printf '%s\n' "$out" | grep -c "SUBTYPE-TT MISMATCH")
    tcmp=$(printf '%s\n' "$out" | grep -c "SUBTYPE-TT CMP")
    tunk=$(printf '%s\n' "$out" | grep -c "SUBTYPE-TT CMP unknown")
    fmis=$(printf '%s\n' "$out" | grep -c "SUBTYPE-FLAT MISMATCH")
    fcmp=$(printf '%s\n' "$out" | grep -c "SUBTYPE-FLAT CMP")
    funk=$(printf '%s\n' "$out" | grep -c "SUBTYPE-FLAT CMP unknown")
    if [ "$tmis" -ne 0 ] || [ "$fmis" -ne 0 ]; then
        printf '%s\n' "$out" | grep "MISMATCH" | head -20
        echo "subtype-tt [$pool]: FAIL — $tmis engine disagreement(s), $fmis flat disagreement(s)"
        fail=1; continue
    fi
    if [ "$fcmp" -eq 0 ]; then
        echo "subtype-tt [$pool]: FAIL — no flat-relation comparisons ran"; fail=1; continue
    fi
    if [ "$pool" = set ] && [ "$tcmp" -eq 0 ]; then
        echo "subtype-tt [$pool]: FAIL — no bridge comparisons ran (the bridge stopped asking)"; fail=1; continue
    fi
    echo "subtype-tt [$pool]: engine $((tcmp - tunk))/$tcmp decided and agreeing ($tunk unknown); flat $((fcmp - funk))/$fcmp decided and agreeing ($funk unknown) (stride 5)"
done
exit $fail
