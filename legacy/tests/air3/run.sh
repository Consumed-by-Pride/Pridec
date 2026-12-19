#!/bin/bash
# AIR 3.0 (low profile) fixture contract, AIR-SIDE ONLY (the boundary is the
# .air emission -- nothing below it is built or executed any more):
#   good/*.air : verify-low must accept the module (and verify + lint must stay clean)
#   bad/*.air  : `// ERROR: text` first line. verify-low (or the reader) must FAIL and mention the text.
# The good fixtures' `// EXIT:` headers stay for the future backend rebuild; nothing reads them here.
set -u
cd "$(dirname "$0")/../.."
AT="${1:-tmp/airtool}"
W=tmp/air3-test; rm -rf "$W"; mkdir -p "$W"
pass=0; fail=0
ok()  { pass=$((pass+1)); }
bad() { fail=$((fail+1)); echo "FAIL $*"; }
for f in tests/air3/good/*.air; do
    n=$(basename "$f" .air)
    if ! "$AT" verify-low "$f" >"$W/$n.v" 2>&1; then bad "good/$n: verify-low: $(head -1 "$W/$n.v")"; continue; fi
    "$AT" verify "$f" >"$W/$n.v2" 2>&1 || { bad "good/$n: verify: $(head -1 "$W/$n.v2")"; continue; }
    "$AT" lint "$f" >"$W/$n.l" 2>&1 || { bad "good/$n: lint: $(head -c 100 "$W/$n.l")"; continue; }
    ok
done
for f in tests/air3/bad/*.air; do
    n=$(basename "$f" .air); want=$(head -1 "$f" | sed 's#^// ERROR: ##')
    if "$AT" verify-low "$f" >"$W/$n.log" 2>&1; then bad "bad/$n: accepted"; continue; fi
    grep -qF -- "$want" "$W/$n.log" || { bad "bad/$n: error does not mention '$want': $(head -1 "$W/$n.log")"; continue; }
    ok
done
# bad_verify/*.air: `airtool verify` (the AIR-level V5 rules) must fail and mention the text
for f in tests/air3/bad_verify/*.air; do
    [ -f "$f" ] || continue
    n=$(basename "$f" .air); want=$(head -1 "$f" | sed 's#^// ERROR: ##')
    if "$AT" verify "$f" >"$W/v_$n.log" 2>&1; then bad "bad_verify/$n: accepted"; continue; fi
    grep -qF -- "$want" "$W/v_$n.log" || { bad "bad_verify/$n: error does not mention '$want': $(head -1 "$W/v_$n.log")"; continue; }
    ok
done
echo "air3 fixtures: pass=$pass fail=$fail"
[ $fail -eq 0 ]
