#!/usr/bin/env bash
# ============================================================================
# tests/modules/run.sh — module-pipeline suite (multi-file), AIR-SIDE ONLY.
#
# tests/pfront/63_modsys proves mod/use RESOLVES; this suite proves the
# resolved multi-file program makes it through the whole front end: every
# .pie in a case directory is compiled on ONE pfrontc command line (main.pie
# last, mirroring the old --emit-c ordering), the emitted low .air must pass
# verify-low, verify and lint, and nothing is executed (the boundary is the
# .air emission; the backend that ran these programs is being rebuilt).
#
# The basic case is the regression test for the module-qualified-call fix
# (recv.resolved = N_MODULE root): before it, every dotted call died with
# "wrong number of arguments" in the lowerer.
#
# PASS   emitted a low .air that the verifier and the linter accept
# FRONT  pfrontc refused the case (front end / lowering refusal)
# VERIFY the emitted .air was rejected                                  (bug, must be 0)
# CRASH  a tool died                                                    (must be 0)
# The case EXPECT files stay unread for the reworked backend.
# ============================================================================
set -u
cd "$(dirname "$0")/../.." || exit 2
PF=./pfrontc
AT=./tmp/airtool
W=/tmp/modules-suite; rm -rf "$W"; mkdir -p "$W"
[ -x "$PF" ] || { echo "build ./pfrontc first (make)"; exit 2; }
[ -x "$AT" ] || { echo "build ./tmp/airtool first (make airtool)"; exit 2; }
pass=0; front=0; verify=0; crash=0
for d in tests/modules/*/; do
    name=$(basename "$d")
    [ -f "$d/EXPECT" ] || continue
    # pfrontc names the emitted .air after the LAST input, so main.pie goes
    # last: one command line compiles the whole case.
    srcs=""
    for f in "$d"*.pie; do b=$(basename "$f"); [ "$b" != "main.pie" ] && srcs="$srcs $b"; done
    srcs="$srcs main.pie"
    low="$W/$name.low.air"; rm -f "$low"
    out=$( cd "$d" && PFRONT_LOW_OUT="$low" timeout 120 "$OLDPWD/$PF" $srcs -I "$OLDPWD/stdlib" -I . --emit-air-low --quiet 2>&1 ); rc=$?
    if [ $rc -ge 3 ]; then echo "FAIL [crash:$rc] $name"; crash=$((crash+1)); continue; fi
    if echo "$out" | grep -qE "errors=[1-9]|refusing to emit|air-low: error"; then
        echo "FAIL [front] $name: $(echo "$out" | grep -m1 -iE 'error|refusing' | cut -c1-100)"
        front=$((front+1)); continue
    fi
    if [ ! -f "$low" ]; then echo "FAIL [front] $name: no .air produced"; front=$((front+1)); continue; fi
    if ! "$AT" verify-low "$low" >"$W/$name.v" 2>&1 \
       || ! "$AT" verify "$low" >"$W/$name.v2" 2>&1 \
       || ! "$AT" lint "$low" >"$W/$name.l" 2>&1; then
        echo "FAIL [verify] $name: $(head -1 "$W/$name.v" "$W/$name.v2" 2>/dev/null | head -1 | cut -c1-100)"
        verify=$((verify+1)); continue
    fi
    pass=$((pass+1))
done
echo "modules (emission+verify): pass=$pass front=$front verify=$verify crash=$crash"
[ $verify -eq 0 ] && [ $crash -eq 0 ]
