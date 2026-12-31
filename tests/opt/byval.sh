#!/usr/bin/env bash
# By-value scalar parameters and scalar locals (air4_emit: sc_* / sl_*).
#   cases.pie: dot, scaled     non-pub, small scalar aggregate -> one param per field
#              pdot                                      -> keeps the pointer (pub)
#              echo, wide_sum, outer_n                        -> keep the pointer
#              mutated, whole_use                             -> keep the slot
#              local_use, branchy                             -> local kept as values
set -u
cd "$(dirname "$0")/../.." || exit 1
BIN=${PFRONTC:-./pfrontc}
AIR4=${AIR4:-./AIR/build/air4}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
"$BIN" tests/opt/byval/cases.pie -O3 --out "$tmp/c.air" >/dev/null 2>&1 || { echo "byval: compile failed"; fail=1; }
fn_body() { sed -n "/def @$1(/,/^  }/p" "$tmp/c.air"; }
check() { # check NAME FN PATTERN EXPECTED_COUNT
  local got
  got=$(fn_body "$2" | grep -c -- "$3")
  if [ "$got" -ne "$4" ]; then echo "FAIL $1: '$3' x$got in $2, expected $4"; fail=1; else echo "PASS $1"; fi
}
check "dot takes one param per field"       dot   'def @dot(%a: i64, %a_1: i64, %b: i64, %b_1: i64)' 1
check "dot body has no slot loads"          dot   'addr(' 0
check "scaled: bool and f64 fields"         scaled 'def @scaled(%m: i1, %m_1: f64, %m_2: i64)' 1
check "pdot keeps the pointer (pub)"        pdot  'pub def @pdot(%a: ptr, %b: ptr)' 1
check "pdot body has no field scalars"      pdot  'pub def @pdot(%a: i64' 0
check "echo keeps the pointer (returned)"   echo  'pub def @echo(%v: ptr)' 1
check "wide_sum keeps the pointer (5 fields)" wide_sum 'pub def @wide_sum(%w: ptr)' 1
check "outer_n keeps the pointer (nested)"  outer_n 'pub def @outer_n(%o: ptr)' 1
check "mutated keeps its slot"              mutated 'stack(16:i64)' 1
check "whole_use passes the slot"           whole_use 'call @echo(%p)' 1
check "local_use: no slot for p or q"       local_use 'stack(' 0
check "local_use: dot takes the field values" local_use 'call @dot(%k, 2:i64, 3:i64, %k)' 1
check "branchy: loop and branch use values" branchy 'call @dot(%k, 1:i64, %k, 1:i64)' 1
check "branchy: no slot"                    branchy 'stack(' 0
"$AIR4" check "$tmp/c.air" >/dev/null 2>&1 || { echo "FAIL c.air rejected by air4 check"; fail=1; }
[ $fail -eq 0 ] && echo "byval: OK" || echo "byval: FAILED"
exit $fail
