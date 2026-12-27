#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
tool=build/air4
w=$(mktemp -d)
trap 'rm -rf "$w"' EXIT
for f in examples/*.air ../LAIR/examples/*.lair; do
    "$tool" check "$f"
    "$tool" fmt "$f" | diff -u "$f" -
done
for f in examples/*.air; do
    "$tool" lower "$f" > "$w/out"
    "$tool" check "$w/out"
    "$tool" fmt - < "$w/out" | cmp "$w/out" -
done
# LAIR-dialect optimizer fixtures: checked-in .lair files whose optimized
# form must lose the foldable, threadable and dead bindings.
for f in ../LAIR/tests/*.lair; do
    "$tool" check "$f"
    "$tool" fmt "$f" | diff -u "$f" -
    "$tool" optimize "$f" | "$tool" check -
done
"$tool" optimize ../LAIR/tests/fold.lair | grep -Fq 'ret 5;'
if "$tool" optimize ../LAIR/tests/fold.lair | grep -Fq 'add 2, 3'; then false; fi
"$tool" optimize ../LAIR/tests/thread.lair | grep -Fq 'ret %x;'
if "$tool" optimize ../LAIR/tests/thread.lair | grep -Fq '^mid'; then false; fi
if "$tool" optimize ../LAIR/tests/dead.lair | grep -Fq '%dead'; then false; fi
"$tool" optimize ../LAIR/tests/bits.lair | grep -Fq 'ret 8;'
"$tool" optimize ../LAIR/tests/bits.lair | grep -Fq 'ret 254;'
"$tool" optimize ../LAIR/tests/bits.lair | grep -Fq 'ret 0;'
if "$tool" optimize ../LAIR/tests/bits.lair | grep -Fq 'and 12, 10'; then false; fi
# C12 cost report: per-function histogram on both dialects, and the
# module line must equal the hand-rolled grep table for the file.
"$tool" stats ../LAIR/tests/fold.lair | grep -Fq '@fold_constants: ops=1 {add=1}'
"$tool" stats examples/tick.air | grep -Fq 'module: ops=2 {add=1,eq=1}'
if "$tool" stats ../LAIR/tests/fold.lair | grep -Fq 'helpers=1'; then false; fi
# -o writes the named file instead of stdout, byte for byte.
"$tool" lower examples/tick.air -o "$w/tick.lair"
"$tool" check "$w/tick.lair"
"$tool" lower examples/tick.air | cmp - "$w/tick.lair"
"$tool" optimize ../LAIR/tests/fold.lair -o "$w/folded.lair"
"$tool" check "$w/folded.lair"
grep -Fq 'ret 5;' "$w/folded.lair"
"$tool" optimize - -o "$w/stdin_opt.lair" < ../LAIR/tests/thread.lair
grep -Fq 'ret %x;' "$w/stdin_opt.lair"
sed 's/⟨/</g;s/⟩/>/g' examples/tick.air | "$tool" fmt - | cmp examples/tick.air -

reject() {
    local rc=0
    "$tool" "${2:-fmt}" - > "$w/out" 2> "$w/err" || rc=$?
    if [[ $rc != 1 || -s $w/out ]] || ! grep -Fq "$1" "$w/err"; then
        echo "Expected rejection: $1, got $rc" >&2
        cat "$w/err" "$w/out" >&2
        exit 1
    fi
}
sed 's/4.0;/4.0 low;/' examples/tick.air | reject "expected ';'"
sed 's/255:i8/256:i8/' examples/tick.air | reject 'out of range' lower
sed 's/if %full/if %x/' examples/tick.air | reject 'expected i1,'
sed 's/jump \^loop(%n/jump ^loop(%i/' examples/sum.air | reject 'non-dominating value %i'
sed 's/call @square(%y)/call @square()/' examples/guard.air | reject 'argument count'
sed 's/trap;//' ../LAIR/examples/guard.lair | reject 'terminator'
sed 's/ret %acc;/ret %total;/' ../LAIR/examples/sum.lair | reject 'non-dominating value %total'
sed 's/%next, %total/%next/' ../LAIR/examples/sum.lair | reject 'argument count'
sed 's/255 : i8/255 : i16/' ../LAIR/examples/tick.lair | reject 'expected i16'
reject '4.0' <<< 'air 4.00; module @M {}'
reject 'requires AIR' lower <../LAIR/examples/tick.lair
reject 'unsigned decimal' <<< 'lair 4.0; module @M {fn @f() -> i8 {^entry: ret 01;}}'
reject 'out of range' <<< 'lair 4.0; module @M {fn @f() -> i64 {^entry: ret 18446744073709551616;}}'
reject 'duplicate definition' <<< 'air 4.0; module @M {def @f(%x:i8) -> i8 as ^r {let %x = add(%x,%x); trap;}}'
reject 'out-of-scope' <<< 'air 4.0; module @M {def @f() -> i8 as ^r {jump ^r(3:i8);}}'
reject 'unknown function' <<< 'air 4.0; module @M {def @f() -> i8 as ^r {if 0:i1 {let %x = call @bad(); trap;} else {trap;}}}'
reject 'cannot jump' <<< 'lair 4.0; module @M {fn @f() -> i8 {^entry: jump ^entry();}}'
reject 'non-dominating' <<< 'lair 4.0; module @M {fn @f() -> i8 {^entry: %x = add 1, 1 : i8; ret %x; ^dead(): ret %x;}}'
reject 'non-dominating' <<< 'lair 4.0; module @M {fn @f() -> i8 {^entry: %x = add %x, 1 : i8; ret %x;}}'
# A join named like the generated entry, an unused capture, and nested scopes.
"$tool" lower - > "$w/nested" <<'AIR'
air 4.0; module @M {
  def @f(%if:i8) -> i8 as ^r {
    let %a = add(%if, 1:i8);
    join ^entry(%v:i8) { < %v | ^r > } in {
      join ^b1() { < %a | ^entry > } in { < %a | ^entry > }
    }
  }
}
AIR
"$tool" check "$w/nested"
[[ $(grep -c '^  \^' "$w/nested") == 2 ]]
# Block text order is not dominance order; two slots can target the same block.
"$tool" check - <<'LAIR'
lair 4.0; module @M {
  fn @f(%x: i1) -> i8 {
  ^entry: br %x, ^a(1), ^a(2);
  ^exit(): ret %v;
  ^a(%v:i8): jump ^exit();
  }
}
LAIR
# Rename resolves the declaration at the byte, rejects collisions and shape
# changes, and never touches an unrelated declaration or trivia byte.
"$tool" rename examples/sum.air 93 %due > "$w/ren"
grep -Fq '"name":"%acc"' "$w/ren"
grep -Fq '"replacement":"%due"' "$w/ren"
grep -Fq '"tokens":[45,80,121]' "$w/ren"
grep -Fq 'join ^loop(%i: i32, %due: i32)' "$w/ren"
if "$tool" rename examples/sum.air 93 %i > /dev/null 2>&1; then false; fi
if "$tool" rename examples/sum.air 93 %total > /dev/null 2>&1; then false; fi
if "$tool" rename examples/sum.air 93 acc > /dev/null 2>&1; then false; fi
if "$tool" rename examples/sum.air 93 '%due extra' > /dev/null 2>&1; then false; fi
printf 'air 4.0;\nmodule @M { def @f( -> i8 { ret < 0:i8 >; } }' > "$w/bad"
if "$tool" rename "$w/bad" 20 @g > /dev/null 2>&1; then false; fi
# A conditional destination binder renames every consumer use as one unit.
"$tool" rename examples/guard.air 85 ^accept2 > "$w/ren2"
grep -Fq '%x | ^accept2' "$w/ren2"
grep -Fq '%result | ^done' "$w/ren2"
# Block parameters, including their entry edge, follow the same scope rules.
"$tool" rename ../LAIR/examples/sum.lair 111 %total2 > "$w/ren3"
grep -Fq '^loop(%i: i32, %total2: i32)' "$w/ren3"
grep -Fq 'ret %total2;' "$w/ren3"
grep -Fq '%total = add %total2, %i : i32;' "$w/ren3"
grep -Fq 'jump ^loop(%next, %total);' "$w/ren3"
# Reindent fixes leading whitespace while keeping comments and line endings,
# and leaves canonical examples as fixed points.
"$tool" reindent examples/guard.air | diff -u examples/guard.air -
printf 'air 4.0;\r\nmodule @M {\r\n\tdef @f(%%x: i8) -> i8 as ^r {\r\nlet %%v = add(%%x, 1:i8); // keep\r\n< %%v | ^r >\r\n}\r\n}\r\n' > "$w/messy"
"$tool" reindent "$w/messy" > "$w/clean"
grep -Fq '  def @f(%x: i8) -> i8 as ^r {' "$w/clean"
grep -Fq '    let %v = add(%x, 1:i8); // keep' "$w/clean"
if "$tool" reindent examples/sum.air 99 > /dev/null 2>&1; then false; fi
# Diff is exact: the script reconstructs the target, and merge combines
# disjoint token edits.
"$tool" diff examples/sum.air examples/sum.air | grep -Fq '"distance":0'
sed 's/1:i32/1:i32 /' examples/sum.air > "$w/ours"
"$tool" diff examples/sum.air "$w/ours" | grep -Fq '"inserted":" "'
"$tool" merge examples/sum.air "$w/ours" "$w/ours" | grep -Fq '"clean":true'
if "$tool" diff examples/sum.air > /dev/null 2>&1; then false; fi
echo 'Syntax, scope, types, control flow and independent re-read: PASS'
