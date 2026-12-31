#!/usr/bin/env bash
# Float accumulators are never reassociated (theory_crdt acc_is_float).
#   float_vs_int.pie: fsum accumulates an f64 (IEEE + is not associative) and
#                     must be classed ordered; isum accumulates an i64 and
#                     must stay a commutative reduction.
set -u
cd "$(dirname "$0")/../.." || exit 1
BIN=${PFRONTC:-./pfrontc}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
out=$("$BIN" tests/opt/fred/float_vs_int.pie -O3 --out "$tmp/f.air" 2>&1) || { echo "fred: compile failed"; fail=1; }
line=$(printf '%s\n' "$out" | grep "crdt-loops")
if printf '%s' "$line" | grep -q "1 commutative reductions, 0 counting, 1 ordered"; then
  echo "PASS float loop ordered, integer loop commutative"
else
  echo "FAIL expected 1 commutative + 1 ordered; got: $line"; fail=1
fi
[ $fail -eq 0 ] && echo "fred: OK" || echo "fred: FAILED"
exit $fail
