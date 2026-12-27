#!/usr/bin/env bash
# tests/aireval.sh — the evaluator's command contract.
#
# `aireval` is what turns an emitted program into a number, so its two shapes
# are a gate in their own right:
#
#   aireval FILE FN LO HI      sweep one integer parameter (what pride-run uses)
#   aireval FILE FN --at A,B   one evaluation with the arguments written out
#
# The sweep's checksum is asserted because `make test-run` pins it for fib: if
# this test moves, that one must be re-derived rather than assumed.
set -euo pipefail
cd "$(dirname "$0")/.."

EVAL=${AIRVAL:-./build/aireval}
[[ -x "$EVAL" ]] || { echo "missing executable: $EVAL" >&2; exit 2; }

fail() { echo "aireval: $*" >&2; exit 1; }

# Every declared function must be reachable by name, so a typo in a value table
# surfaces here rather than as an empty sweep.
version=$("$EVAL" --version | head -1)
case "$version" in
  "aireval (Pridec) "*|*[0-9]) : ;;
  *) fail "unexpected --version line: $version" ;;
esac
"$EVAL" --version | tail -1 | grep -q -- "--at" || fail "--version does not mention --at"

# Sweep: AIR's own example, whose sum is the closed form.
sweep=$("$EVAL" examples/sum.air @sum 0 10)
[[ "$(printf '%s\n' "$sweep" | grep -c ') = ')" -eq 11 ]] || fail "sweep did not print 11 values"
[[ "$(printf '%s\n' "$sweep" | tail -1)" == "steps 143 checksum 0x84ff1f1ccf58a86f" ]] \
  || fail "sweep summary changed: $(printf '%s\n' "$sweep" | tail -1)"
[[ "$(printf '%s\n' "$sweep" | sed -n '11p')" == "@sum(10) = 55" ]] || fail "sum(10) is not 55"

# --at: zero, two and three arguments, including a negative.
[[ "$("$EVAL" tests/fixtures/arity.air @add2 --at 3,4 | head -1)" == "@add2(3, 4) = 7" ]] \
  || fail "--at with two arguments"
[[ "$("$EVAL" tests/fixtures/arity.air @sum3 --at -1,2,3 | head -1)" == "@sum3(-1, 2, 3) = 4" ]] \
  || fail "--at with three arguments"
[[ "$("$EVAL" tests/fixtures/arity.air @zero --at "" | head -1)" == "@zero() = 42" ]] \
  || fail "--at with no arguments"

# Arity is checked, and the message says both numbers.
out=$("$EVAL" tests/fixtures/arity.air @add2 --at 3 2>&1) && fail "--at accepted the wrong arity"
case "$out" in *"takes 2 parameters"*"given 1"*) : ;; *) fail "arity message: $out" ;; esac

# A sweep over a two-parameter function refuses and points at --at.
out=$("$EVAL" tests/fixtures/arity.air @add2 0 3 2>&1) && fail "sweep accepted a two-parameter function"
case "$out" in *"--at"*) : ;; *) fail "sweep refusal does not mention --at: $out" ;; esac

# A name that is not in the module lists what is.
out=$("$EVAL" tests/fixtures/arity.air @nope --at 1 2>&1) && fail "unknown name accepted"
case "$out" in *"@add2"*) : ;; *) fail "unknown-name message does not list the module: $out" ;; esac

echo "aireval: sweep + --at contract holds (0/1/2/3 arguments, arity and name refusals): PASS"
