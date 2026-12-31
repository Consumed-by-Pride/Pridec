#!/usr/bin/env bash
# Repeated pure-call merge (theory_opt merge_pure_calls, level >= 2).
#   dup.pie: sum_sq calls sq(a) twice -> the second becomes a read of the first.
#            other calls sq(a) and sq(a + 1): different operands, not merged.
#   neg.pie: caller_rd calls a readonly fn (reads a static) twice: not merged.
#            mutarg calls sq(b) before and after `b = b + 1`: not merged.
set -u
cd "$(dirname "$0")/../.." || exit 1
BIN=${PFRONTC:-./pfrontc}
AIR4=${AIR4:-./AIR/build/air4}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
fn_body() { sed -n "/def @$2(/,/^  }/p" "$1"; }

"$BIN" tests/opt/callcse/dup.pie -O2 --out "$tmp/dup.air" >/dev/null 2>&1 || { echo "dup: compile failed"; fail=1; }
"$BIN" tests/opt/callcse/neg.pie -O2 --out "$tmp/neg.air" >/dev/null 2>&1 || { echo "neg: compile failed"; fail=1; }

check() { # check NAME FILE PATTERN EXPECTED_COUNT
  local got
  got=$(fn_body "$2" "$3" | grep -c -- "$4")
  if [ "$got" -ne "$5" ]; then echo "FAIL $1: '$4' x$got in $3, expected $5"; fail=1; else echo "PASS $1"; fi
}
check "sum_sq merges the second sq(a)"   "$tmp/dup.air" sum_sq 'add(%p, %p)' 1
check "other keeps distinct operands"    "$tmp/dup.air" other 'call @sq(%air4_tmp_0)' 1
check "readonly calls not merged"        "$tmp/neg.air" caller_rd 'call @rd(%a)' 2
check "mutable operand not merged"       "$tmp/neg.air" mutarg 'call @sq(%b)' 1

for f in dup neg; do
  "$AIR4" check "$tmp/$f.air" >/dev/null 2>&1 || { echo "FAIL $f.air rejected by air4 check"; fail=1; }
done
[ $fail -eq 0 ] && echo "callcse: OK" || echo "callcse: FAILED"
exit $fail
