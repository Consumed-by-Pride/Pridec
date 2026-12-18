#!/bin/bash
# Fiber-ABI gate: the AIR 3.1 low profile emits the four __pride_fiber_*
# symbols that runtime/pride_fiber.c implements (docs/specs/RUNTIME_ABI.md).
#
# For every tests/air3/prog_native/ef*.pie fixture the emitted low .air is
# checked for:
#   - verify-low / verify / lint accept it (the normal contract), and
#   - the EXACT set of `extern declare __pride_fiber_*` declarations:
#       ef02_return_arm            : 0  (every arm resumes in tail position)
#       ef01, ef03..ef08           : the four spawn/resume/yield/release
# The table below is the expected count per fixture; a fixture not listed must
# emit 0 (a new effect fixture needs a row here, so the ABI cannot drift
# silently). Exits 1 on any mismatch.
#
# Usage: tests/air3/fiber_abi.sh [airtool]   (run from the repo root; needs ./pfrontc)
set -u
cd "$(dirname "$0")/../.."
AT="${1:-tmp/airtool}"
PF="./pfrontc"
[ -x "$PF" ] || { echo "fiber-abi: ./pfrontc not built"; exit 1; }
[ -x "$AT" ] || { echo "fiber-abi: $AT not built"; exit 1; }

declare -A want=( [ef01_nontail_resume]=4 [ef02_return_arm]=0 [ef03_nested_nontail]=4
                  [ef04_generator_sum]=4 [ef05_many_handles_abort]=4 [ef06_resume_forms]=4
                  [ef07_resume_twice_traps]=4 [ef08_one_shot_behind_answer]=4 )
W=tmp/fiber-abi; rm -rf "$W"; mkdir -p "$W"
pass=0; fail=0; total=0; with=0
for f in tests/air3/prog_native/ef*.pie; do
    [ -f "$f" ] || continue
    n=$(basename "$f" .pie); total=$((total+1))
    low="$W/$n.air"
    out=$(PFRONT_LOW_OUT="$low" "$PF" "$f" --emit-air-low --quiet 2>&1)
    if [ ! -f "$low" ]; then echo "FAIL $n: no low .air ($(echo "$out" | head -1))"; fail=$((fail+1)); continue; fi
    if ! "$AT" verify-low "$low" >"$W/$n.vl" 2>&1; then echo "FAIL $n: verify-low: $(head -1 "$W/$n.vl")"; fail=$((fail+1)); continue; fi
    if ! "$AT" verify "$low" >"$W/$n.v" 2>&1; then echo "FAIL $n: verify: $(head -1 "$W/$n.v")"; fail=$((fail+1)); continue; fi
    if ! "$AT" lint "$low" >"$W/$n.l" 2>&1; then echo "FAIL $n: lint: $(head -c 120 "$W/$n.l")"; fail=$((fail+1)); continue; fi
    got=$(grep -c '^extern declare __pride_fiber_' "$low")
    exp=${want[$n]:-0}
    # the four names must be exactly spawn/resume/yield/release when expected
    names=$(grep -o '^extern declare __pride_fiber_[a-z]*' "$low" | sed 's/.*__//' | sort | tr '\n' ' ')
    if [ "$got" != "$exp" ]; then
        echo "FAIL $n: $got __pride_fiber_* declarations, expected $exp ($names)"
        fail=$((fail+1)); continue
    fi
    if [ "$exp" = 4 ]; then
        with=$((with+1))
        for sym in __pride_fiber_spawn __pride_fiber_resume __pride_fiber_yield __pride_fiber_release; do
            if ! grep -q "^extern declare $sym(" "$low"; then echo "FAIL $n: missing $sym"; fail=$((fail+1)); continue 2; fi
        done
    fi
    pass=$((pass+1))
done
echo "fiber-abi: pass=$pass fail=$fail fixtures=$total with-fiber=$with"
[ $fail -eq 0 ]
