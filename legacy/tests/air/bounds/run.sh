#!/usr/bin/env bash
# Proofs are attached to accesses; their AIR representation is independently
# verifiable. A missing proof must retain the runtime check.
set -euo pipefail
cd "$(dirname "$0")/../../.."
PF=${1:-./pfrontc}; AT=${2:-./tmp/airtool}
W=tmp/bounds-test
mkdir -p "$W"
cp tests/lowering/bounds_proven.pie tests/lowering/bounds_checked.pie tests/air/bounds/{nested,loop,unchecked}.pie "$W/"
compile() { "$PF" "$W/$1.pie" -I stdlib -I . --emit-air-low --plain --no-opt "${@:2}" >"$W/$1.log" 2>&1; }
compile bounds_proven
compile bounds_checked
compile nested
compile loop
compile unchecked
p="$W/bounds_proven.low.air"; c="$W/bounds_checked.low.air"; n="$W/nested.low.air"; l="$W/loop.low.air"; u="$W/unchecked.low.air"
[ "$(grep -c 'gep bounds_proven\[' "$p")" = 1 ]
! grep -q 'bnd.fail' "$p"
! grep -q 'gep bounds_proven\[' "$c"
grep -q 'bnd.fail' "$c"
# An inner proof does not authorize the outer access.
[ "$(grep -c 'gep bounds_proven\[' "$n")" = 1 ]
grep -q 'bnd.fail' "$n"
# A loop's first iteration cannot certify all later iterations.
! grep -q 'gep bounds_proven\[' "$l"
grep -q 'bnd.fail' "$l"
# `unchecked` suppresses checks by programmer choice, not by a proof.
! grep -q 'gep bounds_proven\[' "$u"
! grep -q 'bnd.fail' "$u"
for f in "$p" "$c" "$n" "$l" "$u"; do
    "$AT" verify-low "$f" > /dev/null
    "$AT" roundtrip "$f" | grep 'structure identical'
done
# Remove theory: the same literal access must now have a check, not a claim.
cp "$p" "$W/with-theory.air"
sed 's/gep bounds_proven\[/gep[/' "$p" > "$W/unmarked.air"
marked_hash=$("$AT" roundtrip "$W/with-theory.air")
unmarked_hash=$("$AT" roundtrip "$W/unmarked.air")
[ "$marked_hash" != "$unmarked_hash" ]
compile bounds_proven --no-theory
! grep -q 'gep bounds_proven\[' "$p"
grep -q 'bnd.fail' "$p"
# Re-screen forged claims instead of treating the marker as an authority.
for cmd in verify verify-low; do
    if "$AT" "$cmd" tests/air/bounds/forged.air >"$W/negative.log" 2>&1; then echo "forged fixture accepted by $cmd" >&2; exit 1; fi
    grep -F 'bounds_proven requires a literal in-range i64 array index:' "$W/negative.log" >/dev/null
done
python3 - "$W" <<'PY'
import pathlib, sys
w = pathlib.Path(sys.argv[1]); s = (w / 'with-theory.air').read_text()
old = '0 : i64, 1 : i64)'
assert old in s
for name, replacement in [('out-of-range', '0 : i64, 3 : i64)'),
                          ('negative', '0 : i64, -1 : i64)'),
                          ('nonzero-base', '1 : i64, 1 : i64)'),
                          ('wrong-index-type', '0 : i64, 1 : i8)'),
                          ('dynamic-index', '0 : i64, dynamic : i64)')]:
    (w / (name + '.air')).write_text(s.replace(old, replacement, 1))
PY
for f in "$W/out-of-range.air" "$W/negative.air" "$W/nonzero-base.air" "$W/wrong-index-type.air" "$W/dynamic-index.air"; do
    if "$AT" verify-low "$f" >"$W/negative.log" 2>&1; then echo "forged proof accepted: $f" >&2; exit 1; fi
    grep -F 'bounds_proven requires a literal in-range i64 array index:' "$W/negative.log" >/dev/null
done
echo 'bounds proof contract: PASS'
