#!/usr/bin/env bash
# tests/pfront/audit_instrument.sh -- the lowering audit must not lie.
#
# The audit works by having the lowerer MARK each PNode it consumes, then walking
# the tree and reporting anything unmarked. That design has one dangerous failure
# mode: if a routine emits AIR but forgets to mark its source node, the audit
# reports the node as UNLOWERED and the number is not a gap, it is a bug in the
# instrument. It is also a bug that makes the emitter look worse than it is, so
# it survives review: "yes, 60 structs unlowered" reads like a finding.
#
# The property tested here is mechanical and needs no knowledge of the emitter:
#   if a file's emitted .air contains N `data` declarations, the audit must NOT
#   report more than (N + dead) UNLOWERED struct/union/enum notes, where dead is
#   the number of such declarations the program never references.
#
# The cheap, decisive version: on a file whose AIR has data decls, the count of
# UNLOWERED struct notes must be 0 for any struct that IS emitted. We test that
# directly by name on a purpose-built fixture.
set -u
cd "$(dirname "$0")/../.." || exit 1
BIN=./pfrontc
[ -x "$BIN" ] || { echo "build ./pfrontc first" >&2; exit 2; }
W=tmp/audit-instrument; rm -rf "$W"; mkdir -p "$W"

cat > "$W/used_types.pie" <<'PIE'
struct Used
  x : i64
  y : i64

enum Tagged
  | A(i64)
  | B

union Either
  v : i64
  w : i64

fn main : () -> i64 ! [Alloc]
  | () ->
      let u = Used { x: 1i64, y: 2i64 }
      let e = Tagged.A(u.x)
      let w : Either = Either { w: 3i64 }
      u.x + w.w
PIE

out=$("$BIN" "$W/used_types.pie" -I stdlib -I . --emit-air-low --air-audit --plain 2>&1)
air="$W/used_types.low.air"
ok=1; why=""
[ -s "$air" ] || { ok=0; why="no .air emitted"; }

# The three declarations ARE emitted, so none of them may be reported unlowered.
for kind in struct enum union; do
    if printf '%s\n' "$out" | grep -q "UNLOWERED $kind"; then
        ok=0; why="$why false-unlowered[$kind]"
    fi
done

# And the converse, so this cannot pass by the audit being switched off: a type
# that is genuinely never used must still be reported.
cat > "$W/dead_type.pie" <<'PIE'
struct NeverUsed
  z : i64

fn main : () -> i64
  | () -> 7i64
PIE
out2=$("$BIN" "$W/dead_type.pie" -I stdlib -I . --emit-air-low --air-audit --plain 2>&1)
printf '%s\n' "$out2" | grep -q "UNLOWERED struct" || { ok=0; why="$why audit-blind[dead struct not reported]"; }

rm -f "$W"/*.low.air
if [ "$ok" = 1 ]; then
    echo "PASS  the audit reports emitted declarations as lowered, and dead ones as not"
else
    echo "FAIL  audit instrument:$why"
fi
[ "$ok" = 1 ]
