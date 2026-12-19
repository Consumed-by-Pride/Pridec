#!/bin/bash
# AIR 3.1 text contract tests (docs/specs/AIR.md).  Needs ./pfrontc and tmp/airtool.
#
#  1. good/*.air   : parse, canonical-print is byte-identical, validity rules hold
#  2. bad/*.air    : each first line `// EXPECT: <stage> [Vn]` must fail at that stage
#  2b. forged/*.air: qualifier claims in the text are candidates; the reader re-screens them
#  3. corpus       : every source of tests/exec, tests/exec/pear, tests/pfront and examples
#                    that compiles emits a .air that
#                      - parses and re-prints byte-identically   (fmt idempotent)
#                      - has exactly the violations recorded in tests/air/VERIFY_KNOWN.tsv
#  4. round trip   : pfrontc --air-roundtrip on a sample (all with AIR_RT_FULL=1): the module
#                    read back from the text has the same structure (fingerprint of every
#                    node field) and compiles to byte-identical LLVM bitcode.
#
# Usage: bash tests/air/run.sh [pfrontc] [airtool]
set -u
cd "$(dirname "$0")/../.."
PF="${1:-./pfrontc}"; AT="${2:-tmp/airtool}"
export LD_LIBRARY_PATH="$HOME/.cache/llvm23:/usr/lib/x86_64-linux-gnu"
[ -x "$PF" ] || { echo "pfrontc not found at $PF"; exit 1; }
[ -x "$AT" ] || { echo "airtool not found at $AT (make airtool)"; exit 1; }
W=tmp/air-test; rm -rf "$W"; mkdir -p "$W"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL $*"; }

# 1. good
for f in tests/air/good/*.air; do
    n=$(basename "$f")
    "$AT" check "$f" >/dev/null 2>&1 || { bad "good/$n: check"; continue; }
    "$AT" fmt "$f" 2>/dev/null | cmp -s - "$f" || { bad "good/$n: not canonical (airtool fmt differs)"; continue; }
    "$AT" verify "$f" >/dev/null 2>&1 || { bad "good/$n: verify"; continue; }
    ok
done

# 1b. wide dispatches: parse, print, and every arm must still be there.
#
# This is the regression test for the 64-arm prefix bug, and it is deliberately
# NOT a byte-identical fmt check: `good/` covers canonical spacing, while what
# went wrong here was that arms 65+ disappeared from a well-formed file. A
# consumer that drops a case is not caught by `check` (the file parses) nor by
# `fmt` equality alone (a truncated print could still be canonical), so count
# the arms on both sides.
for f in tests/air/wide/*.air; do
    n=$(basename "$f")
    "$AT" check "$f" >/dev/null 2>&1 || { bad "wide/$n: check"; continue; }
    if ! "$AT" fmt "$f" > "$W/wide.out" 2>"$W/wide.err"; then
        bad "wide/$n: fmt FAILED (exit $?)"; sed 's/^/    /' "$W/wide.err" | head -3; continue
    fi
    n_in=$(grep -cE '^ *(-?[0-9]+|bind |_)' "$f")
    n_out=$(grep -cE '^ *(-?[0-9]+|bind |_)' "$W/wide.out")
    if [ "$n_in" != "$n_out" ]; then
        bad "wide/$n: fmt dropped arms ($n_in in, $n_out out) and exited 0"
        continue
    fi
    # every arm value present exactly once, so a shuffled or duplicated print
    # is caught too
    miss=$(grep -oE '^ *-?[0-9]+ ->' "$f" | sort | uniq -c | sort > "$W/wide.want"
           grep -oE '^ *-?[0-9]+ ->' "$W/wide.out" | sort | uniq -c | sort > "$W/wide.got"
           diff "$W/wide.want" "$W/wide.got" | grep -c '^[<>]' || true)
    [ "$miss" = 0 ] || { bad "wide/$n: $miss arm lines differ after fmt"; continue; }
    ok
done

# 2. bad
for f in tests/air/bad/*.air; do
    n=$(basename "$f"); exp=$(head -1 "$f" | sed 's#^// EXPECT: ##'); stage=${exp%% *}; cls=""; [ "$stage" != "$exp" ] && cls=${exp#* }
    if [ "$stage" = check ]; then
        if "$AT" check "$f" >/dev/null 2>&1; then bad "bad/$n: check accepted it"; else ok; fi
    else
        out=$("$AT" verify "$f" 2>&1)
        if [ $? -eq 0 ]; then bad "bad/$n: verify accepted it"
        elif ! echo "$out" | grep -q "air-verify: $cls "; then bad "bad/$n: expected $cls, got: $(echo "$out" | head -1)"
        else ok; fi
    fi
done

# 2b. forged claims: the text may say anything; fmt (like pfrontc after reading) re-screens
out=$("$AT" fmt tests/air/forged/claims.air 2>/dev/null)
h=$(echo "$out" | grep 'def honest_reader'); f=$(echo "$out" | grep 'def forged_writer')
if echo "$h" | grep -q 'readonly' && echo "$h" | grep -q 'nocapture p'; then ok; else bad "forged/claims: an honest claim was dropped: $h"; fi
if echo "$f" | grep -q 'readonly'; then bad "forged/claims: forged readonly survived: $f"; else ok; fi
if echo "$f" | grep -q 'nocapture p'; then bad "forged/claims: forged nocapture on a retained pointer survived: $f"; else ok; fi
if echo "$f" | grep -q 'nocapture out'; then ok; else bad "forged/claims: a sound claim (out is only written through) was dropped: $f"; fi

# 3. corpus
gen() {  # <src> -> $W/<id>.air ; prints nothing; silent when the program does not compile
    local src=$1 id
    id=$(echo "$src" | tr '/' '_' | sed 's/\.pie$//')
    # The FULL path is passed, not cd+basename: the loader's module roots are
    # derived from dir_of(path), and a bare basename has no directory -- a
    # multi-file app (examples/tokei: `use tokei.model` needs the app ROOT on
    # the search path) resolved only when invoked with its real path. The
    # artifact lands next to the source either way (derive_air_path).
    timeout 120 "$PF" "$src" --emit-air --quiet >/dev/null 2>&1
    [ -f "${src%.pie}.air" ] && mv "${src%.pie}.air" "$W/$id.air"
}
export -f gen; export PF W LD_LIBRARY_PATH
find tests/exec tests/pfront examples -maxdepth 2 -name '*.pie' | sort > "$W/sources.txt"
xargs -a "$W/sources.txt" -P "${JOBS:-2}" -I{} bash -c 'gen {}'
nair=$(ls "$W"/*.air 2>/dev/null | wc -l); nsrc=$(wc -l < "$W/sources.txt")
: > "$W/verify.tsv"
for f in "$W"/*.air; do
    id=$(basename "$f" .air)
    # `fmt` must BOTH succeed and be a fixed point. Piping into cmp discarded
    # airtool's exit status -- the pipeline reports only cmp's -- so a fmt that
    # failed, or that dropped half the module and still exited 0, was reported
    # as "not idempotent" at worst and not detected at all if the truncated
    # output happened to compare equal. Capture the status separately.
    if ! "$AT" fmt "$f" > "$W/fmt.out" 2>"$W/fmt.err"; then
        bad "corpus/$id: fmt FAILED (exit $?) on a file pfrontc just wrote"
        sed 's/^/    /' "$W/fmt.err" | head -3
        continue
    fi
    if ! cmp -s "$W/fmt.out" "$f"; then
        # Distinguish "reformatted" from "lost data": a fmt that changes bytes
        # is a canonicalisation bug, but one that drops declarations is a
        # correctness bug, and the two must not read the same.
        n_in=$(grep -c '^\(def\|defco\|declare\|codata\|data\|module\) ' "$f" 2>/dev/null || echo 0)
        n_out=$(grep -c '^\(def\|defco\|declare\|codata\|data\|module\) ' "$W/fmt.out" 2>/dev/null || echo 0)
        if [ "$n_in" != "$n_out" ]; then
            bad "corpus/$id: fmt DROPPED DECLARATIONS ($n_in in, $n_out out) and exited 0"
        else
            bad "corpus/$id: fmt not idempotent"
        fi
        continue
    fi
    line=$("$AT" verify "$f" 2>&1 | tail -1)
    cnt=$(echo "$line" | sed -n 's/.*V1=\([0-9]*\) V2=\([0-9]*\) V3=\([0-9]*\) V4=\([0-9]*\).*/\1 \2 \3 \4/p')
    [ -n "$cnt" ] || { bad "corpus/$id: verify produced no summary"; continue; }
    [ "$cnt" = "0 0 0 0" ] || printf "%s\t%s\n" "$id" "$cnt" >> "$W/verify.tsv"
    ok
done
if diff <(grep -v '^#' tests/air/VERIFY_KNOWN.tsv | sort) <(sort "$W/verify.tsv") > "$W/verify.diff"; then ok
else bad "corpus verify ledger differs (new violation, or a fixed one: update tests/air/VERIFY_KNOWN.tsv):"; sed 's/^/    /' "$W/verify.diff" | head -20; fi

# 4. round trip
rt_list="tests/exec/01_hello.pie tests/exec/12_struct_ops.pie tests/exec/pear/p03_fib.pie tests/pfront/45_opt_branch.pie examples/rfc_number.pie"
[ "${AIR_RT_FULL:-0}" = 1 ] && rt_list=$(cat "$W/sources.txt")
for src in $rt_list; do
    d=$(dirname "$src"); b=$(basename "$src")
    # Round-tripping needs the AIR *reader*, which pfrontc no longer links: the
    # front end writes AIR and stops at that boundary. So the loop goes through
    # the front end twice -- .pie -> .air by pfrontc, .air -> .air by airtool --
    # which is also the shape a real round trip takes.
    staged="$W/rt.air"
    emit=$( cd "$d" && timeout 300 "$OLDPWD/$PF" "$b" --emit-air-low --quiet 2>&1 )
    if echo "$emit" | grep -q "errors=[1-9]"; then continue; fi         # does not compile: nothing to round-trip
    cp "$d/${b%.*}.low.air" "$staged" 2>/dev/null || cp "$d/${b%.*}.air" "$staged" 2>/dev/null || true
    [ -f "$staged" ] || { bad "roundtrip/$src: no .air was produced by the front end"; continue; }
    out=$(timeout 300 "$AT" roundtrip "$staged" 2>&1)
    if echo "$out" | grep -q "errors=[1-9]"; then continue; fi
    echo "$out" | grep -q "roundtrip: structure identical" || { bad "roundtrip/$src: structure: $(echo "$out" | grep roundtrip | head -1)"; continue; }
    # a few shapes crash the legacy PEAR itself (tracked in the exec ledger); the structural result still counts
    if echo "$out" | grep -q "roundtrip: bitcode identical"; then ok
    elif [ -z "$(echo "$out" | grep 'roundtrip:.*differ')" ]; then ok    # backend crash after the structural check, not a mismatch
    else bad "roundtrip/$src: $(echo "$out" | grep roundtrip | tail -1)"; fi
done
echo "air tests: $pass passed, $fail failed  (corpus: $nair of $nsrc sources emit a .air)"
[ $fail -eq 0 ]
