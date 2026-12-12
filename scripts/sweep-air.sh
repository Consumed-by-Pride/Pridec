#!/bin/bash
# Census sweep, AIR-SIDE ONLY (round 15+): every .pie in the repo through
# pfrontc --emit-air-low, then airtool verify-low + verify + lint.
# Statuses: PASS / FRONT (compile refused) / NOLOWER (air-low refusal) /
#           VERIFY (verifier or linter rejected the emission) / CRASH.
set -u
cd "$(dirname "$0")/.."
# regenerate the file list every run (new corpus files are picked up automatically)
mkdir -p tmp
find . -path ./.git -prune -o -path ./tmp -prune -o -name "*.pie" -print | sort > tmp/sweep.lst
W=/tmp/sweep-air-out; rm -rf "$W"; mkdir -p "$W"
: > "$W/rows.tsv"
while IFS= read -r f; do
    [ -f "$f" ] || { printf '%s\tGONE\n' "$f" >> "$W/rows.tsv"; continue; }
    id=$(echo "$f" | sed 's#^\./##; s#/#_#g; s#\.pie$##')
    low="$W/$id.low.air"
    out=$(PFRONT_LOW_OUT="$low" timeout 60 ./pfrontc "$f" --emit-air-low --quiet 2>&1); rc=$?
    if [ $rc -ge 3 ] || [ $rc -ge 128 ]; then st=CRASH; why=$(echo "$out" | head -1 | cut -c1-100)
    elif echo "$out" | grep -qE "errors=[1-9]|refusing to emit"; then st=FRONT; why=$(echo "$out" | grep -m1 -iE 'error|refusing' | cut -c1-100)
    elif [ ! -f "$low" ]; then st=NOLOWER; why=$(echo "$out" | grep -m1 'air-low' | cut -c1-100)
    elif ! tmp/airtool verify-low "$low" >"$W/$id.v" 2>&1; then st=VERIFY; why=$(head -1 "$W/$id.v" | cut -c1-100)
    elif ! tmp/airtool verify "$low" >"$W/$id.v" 2>&1; then st=VERIFY; why=$(head -1 "$W/$id.v" | cut -c1-100)
    elif ! tmp/airtool lint "$low" >"$W/$id.v" 2>&1; then st=VERIFY; why=$(head -c 100 "$W/$id.v")
    else st=PASS; why=""; fi
    rm -f "$low" "$W/$id.v"
    printf '%s\t%s\t%s\n' "$id" "$st" "$why" >> "$W/rows.tsv"
done < tmp/sweep.lst
cut -f2 "$W/rows.tsv" | sort | uniq -c | sort -rn
# KNOWN rifts (round-15 census, 2026-11-27): programs the front end warns-and-accepts
# (or misses) but the low verifier rightly refuses. Each is frontend-tightening work;
# the count must not GROW. These 8 rows are expected VERIFY in the census.
#   conformance_cases_38_shift_float          shl on f64 (warn-accept; no defined semantics)
#   conformance_cases_61_aggregate_cmp_warns  ordered comparison of an aggregate (warn-accept)
#   conformance_cases_62_bool_order_warns     ordered comparison of bool (warn-accept)
#   conformance_cases_77_ffi_attrs            malloc(i32): extern arg type not coerced (warn-accept)
#   legacy_experiments_stdlib_demos_demo_crypto  "callee is not a function" (front-end miss)
#   tests_pfront_fuzz_grammar_s08_0257        D1: match dense hint over a non-scalar (fuzz corpus)
#   tests_pfront_syntax_x07_meta_attrs        V5: inline and noinline together (attr conflict)
#   tests_pfront_syntax_x09_torture_scale     D1: match dense hint over a non-scalar (torture)
KNOWN="conformance_cases_38_shift_float conformance_cases_61_aggregate_cmp_warns conformance_cases_62_bool_order_warns conformance_cases_77_ffi_attrs legacy_experiments_stdlib_demos_demo_crypto tests_pfront_fuzz_grammar_s08_0257 tests_pfront_syntax_x07_meta_attrs tests_pfront_syntax_x09_torture_scale"
echo "--- VERIFY rows (expected: the 8 KNOWN rifts above):"
awk -F'\t' '$2=="VERIFY"' "$W/rows.tsv" | head -20
extra=0
for id in $KNOWN; do grep -q "^$id	VERIFY" "$W/rows.tsv" || { echo "KNOWN rift $id no longer VERIFY (fixed? remove it)"; }; done
while IFS=$'\t' read -r id st why; do
    [ "$st" = VERIFY ] || continue
    known=0; for k in $KNOWN; do [ "$k" = "$id" ] && known=1; done
    [ $known = 0 ] && { echo "NEW VERIFY rift: $id -- $why"; extra=$((extra+1)); }
done < "$W/rows.tsv"
echo "unrecognised VERIFY rows: $extra (must be 0)"
echo "--- CRASH rows (must be 0):"
awk -F'\t' '$2=="CRASH"' "$W/rows.tsv" | head -10
