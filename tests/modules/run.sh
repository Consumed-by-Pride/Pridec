#!/usr/bin/env bash
# ============================================================================
# tests/modules/run.sh — RUNTIME module-pipeline suite (multi-file).
#
# tests/pfront/63_modsys proves mod/use RESOLVES; this suite proves the
# resolved calls EXECUTE. Each case directory is one program: every .pie in
# it is compiled on one pfrontc command line, the emitted C is built with
# the same crt gcc uses for tests/exec verification, and stdout must equal
# the case's EXPECT file.
#
# The basic case is the regression test for the module-qualified-call fix
# (recv.resolved = N_MODULE root): before it, every dotted call died with
# "wrong number of arguments" in the lowerer.
# ============================================================================
set -u
cd "$(dirname "$0")/../.." || exit 2
PF=./pfrontc
CC=gcc
CRT=runtime
W=/tmp/modules-suite; rm -rf "$W"; mkdir -p "$W"
CRT_LANG=$(ls $CRT/compiler_rt*.c 2>/dev/null)
[ -x "$PF" ] || { echo "build ./pfrontc first (make)"; exit 2; }
pass=0; fail=0
for d in tests/modules/*/; do
    name=$(basename "$d")
    [ -f "$d/EXPECT" ] || continue
    rm -f "$W/$name" "$W/$name.c"
    # pfrontc names the emitted .c after the LAST input, so main.pie goes
    # last: one command line compiles the whole case, one .c comes out, and
    # it is the one with main().
    srcs=""
    for f in "$d"*.pie; do b=$(basename "$f"); [ "$b" != "main.pie" ] && srcs="$srcs $b"; done
    srcs="$srcs main.pie"
    ( cd "$d" && timeout 120 "$OLDPWD/$PF" $srcs -I "$OLDPWD/stdlib" -I . --emit-c --quiet > /dev/null 2>&1 )
    if [ -f "$d/main.c" ]; then produced="$d/main.c"; else produced=""; fi
    if [ -z "$produced" ]; then echo "FAIL [emit] $name"; fail=$((fail+1)); continue; fi
    mv "$produced" "$W/$name.c"
    if ! $CC -O0 "$W/$name.c" $CRT/compiler_rt*.c -o "$W/$name" -w -msse4.1 -pthread 2>/dev/null; then
        echo "FAIL [cc] $name"; fail=$((fail+1)); continue
    fi
    got=$(timeout 5 "$W/$name" 2>/dev/null); rc=$?
    if [ $rc -eq 124 ]; then echo "FAIL [timeout] $name"; fail=$((fail+1)); continue; fi
    if [ $rc -ne 0 ]; then echo "FAIL [exit:$rc] $name"; fail=$((fail+1)); continue; fi
    want=$(cat "$d/EXPECT")
    if [ "$got" = "$want" ]; then
        echo "PASS $name"; pass=$((pass+1))
    else
        echo "FAIL [output] $name"; echo "  expected: $(echo "$want" | head -2)"; echo "  got:      $(echo "$got" | head -2)"; fail=$((fail+1))
    fi
done
echo ""
echo "=== Module runtime tests: pass=$pass fail=$fail ==="
[ $fail -eq 0 ]
