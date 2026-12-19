#!/usr/bin/env bash
# Hardening tests for the pfront compiler: failure paths that must produce a
# diagnostic instead of a crash, a silent success, or a truncated program.
#
# Each test drives a real failure through the real binary. None of them needs a
# large input or a machine with little memory: AIR_TEST_SLABS lowers the AIR
# arena ceiling so exhaustion happens in milliseconds on a small file.
#
# Run with `bash tests/pfront/hardening.sh` (needs ./pfrontc built).
set -u
cd "$(dirname "$0")/../.." || exit 1
BIN=./pfrontc
[ -x "$BIN" ] || { echo "build ./pfront first"; exit 2; }

W=tmp/pfront-hardening
rm -rf "$W"; mkdir -p "$W"
pass=0; fail=0
ok()  { pass=$((pass+1)); printf '  PASS  %s\n' "$1"; }
bad() { fail=$((fail+1)); printf '  FAIL  %s\n' "$1"; }

# 200 small functions: enough nodes to overflow one 1 MiB slab, small enough
# that a correct run finishes instantly and writes a .air.
big="$W/many.pie"
: > "$big"
for i in $(seq 1 200); do printf 'fn f%s : i64 -> i64\n  | x -> x + %s\n' "$i" "$i" >> "$big"; done

# ── 1. A healthy input lowers and publishes FILE.air ─────────────────────────
# (The old arena-exhaustion probe drove AIR_TEST_SLABS in air_ir's slab
# allocator. AIR 4 emission does not allocate from that arena -- it never
# imports air_ir -- so the probe retired to legacy/ with the 3.1 writer. The
# control below is what remains meaningful: the same input must lower.)
rm -f "$W/many.air"
if timeout 120 "$BIN" "$big" --quiet >/dev/null 2>&1 && [ -f "$W/many.air" ]; then
    ok "the input lowers cleanly and publishes FILE.air"
else
    bad "the input does not lower at all"
fi

# ── 2. An AIR 4 lowering refusal is loud, not a silent success ────────────────
# A function type with more than 64 parameters is outside the AIR 4 subset:
# air4_emit refuses it ("too many parameters"), pfrontc exits 3 (the lowering
# refusal code, distinct from source errors' 2), and NO .air is published --
# a stale artifact from an earlier run is removed instead. The summary keeps
# errors=0 by design (no source diagnostic exists); loudness is the message,
# the exit code and the absent file.
arms="$W/arms.pie"
{ printf 'fn pick : ('
  for i in $(seq 1 70); do printf 'i64'; [ "$i" -lt 70 ] && printf ', '; done
  printf ') -> i64\n  | ('
  for i in $(seq 0 69); do printf 'p%d' "$i"; [ "$i" -lt 69 ] && printf ', '; done
  printf ') -> p0\n\nfn main : () -> i64\n  | () -> pick('
  for i in $(seq 0 69); do printf '%di64' "$i"; [ "$i" -lt 69 ] && printf ', '; done
  printf ')\n'; } > "$arms"
printf 'stale artifact\n' > "$W/arms.air"
out=$("$BIN" "$arms" --quiet 2>&1); rc=$?
if [ "$rc" -ne 3 ]; then
    bad "a refused lowering exited $rc (want 3): $(printf '%s' "$out" | tail -1)"
elif ! printf '%s' "$out" | grep -q "too many parameters"; then
    bad "a refused lowering gave no explanation: $(printf '%s' "$out" | tail -1)"
elif [ -e "$W/arms.air" ]; then
    bad "a refused lowering left the stale .air behind"
else
    ok "a refused lowering exits 3, explains itself, and publishes nothing"
fi

# ── 3. Compiler failures are not silently counted as clean ───────────────────
# Covered in depth by tests/pfront/selftest.sh; this is the single check that the
# harness hooks are present, so a future edit to run.sh cannot quietly drop them.
# Behaviour, not wording: a crashing compiler must not be scored healthy. This
# runs the real harness against a stub that always dies, and asserts the harness
# reports failures -- the guard can be rewritten, but it cannot be removed.
stub="$W/crashbin"
printf '#!/bin/sh\nexit 139\n' > "$stub"; chmod +x "$stub"
verdict=$(PFRONT_BIN="$PWD/$stub" PF_BIN="$PWD/$stub" bash tests/pfront/run.sh 2>&1 | sed -n 's/^pfront regression: //p')
case "$verdict" in
    *"fail=0"*) bad "the regression harness scored a crashing compiler as healthy: $verdict" ;;
    "")         bad "the regression harness produced no verdict against a crashing compiler" ;;
    *)          ok "the regression harness rejects a crashing compiler: $verdict" ;;
esac

rm -rf "$W"
echo "---"
printf 'pfront hardening: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
