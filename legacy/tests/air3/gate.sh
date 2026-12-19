#!/bin/bash
# Regression gate for the AIR 3.0 lowering, AIR-SIDE ONLY (the boundary is the
# .air emission -- nothing below it is built or executed any more):
#   1. tests/air3 corpora : every program emits a low .air that verify/lint accept
#   2. tests/exec corpus  : no VERIFY / CRASH, and PASS must not drop below the recorded floor
#   3. stdlib library sweep    : OK count must not drop below the recorded floor (and no VERIFY failures)
# Floors only go up (tests/air3/GATE_FLOORS).
set -u
cd "$(dirname "$0")/../.."
. tests/air3/GATE_FLOORS
fail=0
out=$(bash tests/air3/low_corpus.sh tests/air3/prog/*.pie 2>&1 | tail -1); echo "prog:   $out"
case "$out" in *"NOLOWER=0 VERIFY=0 CRASH=0"*) ;; *) echo "FAIL: air3 prog programs"; fail=1;; esac
ppass=$(echo "$out" | sed -n 's/.*PASS=\([0-9]*\).*/\1/p'); [ "${ppass:-0}" -ge 35 ] || { echo "FAIL: prog PASS $ppass < 35"; fail=1; }
out=$(bash tests/air3/low_corpus.sh tests/air3/prog_x86/*.pie 2>&1 | tail -1); echo "x86:    $out"
case "$out" in *"NOLOWER=0 VERIFY=0 CRASH=0"*) ;; *) echo "FAIL: air3 x86 programs"; fail=1;; esac
out=$(bash tests/air3/low_corpus.sh tests/air3/prog_native/*.pie 2>&1 | tail -1); echo "native: $out"
case "$out" in *"NOLOWER=0 VERIFY=0 CRASH=0"*) ;; *) echo "FAIL: air3 native-only programs"; fail=1;; esac
# the fiber ABI the lowering emits must match runtime/pride_fiber.c (ef01..ef08)
out=$(bash tests/air3/fiber_abi.sh tmp/airtool 2>&1 | tail -1); echo "fiber:  $out"
case "$out" in "fiber-abi: pass=8 fail=0"*) ;; *) echo "FAIL: fiber ABI gate"; fail=1;; esac
out=$(bash tests/air3/low_corpus.sh tests/air3/prog_fs/*.pie tests/air3/prog_fs32/*.pie 2>&1 | tail -1); echo "freestanding: $out"
case "$out" in *"NOLOWER=0 VERIFY=0 CRASH=0"*) ;; *) echo "FAIL: air3 freestanding programs"; fail=1;; esac
out=$(bash tests/air3/low_corpus.sh tests/air3/prog_bare/*.pie tests/air3/prog_os/*.pie 2>&1 | tail -1); echo "kernel: $out"
case "$out" in *"NOLOWER=0 VERIFY=0 CRASH=0"*) ;; *) echo "FAIL: air3 kernel-image programs"; fail=1;; esac
# the exec corpus, with a recorded PASS floor
out=$(bash tests/air3/low_corpus.sh 2>&1 | tail -1); echo "exec:   $out"
epass=$(echo "$out" | sed -n 's/.*PASS=\([0-9]*\).*/\1/p')
case "$out" in *"NOLOWER=0 VERIFY=0 CRASH=0"*) ;; *) echo "FAIL: exec corpus"; fail=1;; esac
[ "${epass:-0}" -ge "$EXEC_PASS_FLOOR" ] || { echo "FAIL: exec PASS $epass < floor $EXEC_PASS_FLOOR"; fail=1; }
# stdlib sweep (emission + verify per module); stdlib_stat prints a histogram
hist=$(bash tests/air3/stdlib_stat.sh 2>&1)
echo "stdlib: $(echo "$hist" | tail -1)"
sok=$(echo "$hist" | sed -n 's/^[[:space:]]*\([0-9][0-9]*\) OK[[:space:]]*$/\1/p')
sver=$(echo "$hist" | sed -n 's/^[[:space:]]*\([0-9][0-9]*\) VERIFY[[:space:]]*$/\1/p')
sver=${sver:-0}
[ "${sver}" = 0 ] || { echo "FAIL: stdlib sweep has $sver VERIFY rows"; fail=1; }
[ "${sok:-0}" -ge "$STDLIB_OK_FLOOR" ] || { echo "FAIL: stdlib OK ${sok:-0} < floor $STDLIB_OK_FLOOR"; fail=1; }
if [ $fail = 0 ]; then echo "air3 lowering gate: PASS"; else echo "air3 lowering gate: FAIL"; fi
exit $fail
