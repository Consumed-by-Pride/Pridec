#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
PIEPARSER=${PIEPARSER:-./pieparser}
PFRONTC=${PFRONTC:-./pfrontc}
AIR4=${AIR4:-./AIR/build/air4}
AIRVAL=${AIRVAL:-./AIR/build/aireval}   # evaluates emitted AIR (tests/aireval.cpp)
for tool in "$PFRONTC" "$AIR4" "$AIRVAL"; do
  [[ -x "$tool" ]] || { echo "missing executable: $tool" >&2; exit 2; }
done
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for source in add_u32 sub_u32 mul_u32 eq_u32 ult_u32 signed_lt_i32 calls temp_collision if_u32 casts ptrs floats do_while match_dense match_sparse match_tail; do
  result_name=air4_tmp_0
  case "$source" in
    add_u32) operation='add(' ;;
    sub_u32) operation='sub(' ;;
    mul_u32) operation='mul(' ;;
    eq_u32) operation='eq(' ;;
    ult_u32) operation='ult(' ;;
    signed_lt_i32) operation='slt('; result_name=air4_tmp_0 ;;
    calls) operation='call @increment(' ;;
    temp_collision) operation='add('; result_name=air4_tmp_1 ;;
    if_u32) operation='if %air4_cond_0 {'; result_name=air4_tmp_0 ;;
    casts) operation='sext(' ;;
    ptrs) operation='load(' ;;
    floats) operation='fdiv(' ;;
    do_while) operation='slt('; result_name=air4_cond_1 ;;
    match_dense) operation='ult('; result_name=air4_tmp_1 ;;
    match_sparse) operation='eq('; result_name=air4_tmp_0 ;;
    match_tail) operation='ult('; result_name=air4_tmp_1 ;;
  esac
  cp "tests/pfront/air4/$source.pie" "$tmp/$source.pie"
  "$PIEPARSER" --quiet --no-theory "$tmp/$source.pie" >"$tmp/$source.log" 2>&1
  grep -F 'air 4.0;' "$tmp/$source.air" >/dev/null
  if [[ "$source" == if_u32 ]]; then
    grep -F "if %air4_cond_0 {" "$tmp/$source.air" >/dev/null
  else
    grep -F "let %$result_name = $operation" "$tmp/$source.air" >/dev/null
  fi
  # Since C3 a signed `<` is a native `slt` (the kernel has the signed
  # ordering), not an `ult` over both operands biased by 2^31 — this case kept
  # the older expectation and failed from that commit until it was pinned here.
  if [[ "$source" == signed_lt_i32 ]]; then
    grep -F 'let %air4_tmp_0 = slt(' "$tmp/$source.air" >/dev/null
    ! grep -F '2147483648:i32' "$tmp/$source.air" >/dev/null
  fi
  if [[ "$source" == casts ]]; then
    grep -F 'let %air4_tmp_0 = sext(%n) : i64;' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_0 = zext(%n) : i64;' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_0 = trunc(%n) : i8;' "$tmp/$source.air" >/dev/null
  fi
  if [[ "$source" == floats ]]; then
    grep -F 'let %air4_tmp_0 = fdiv(%x, 2.0:f64);' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_0 = flt(1.5:f64, %x);' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_0 = sitofp(%n) : f64;' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_0 = fptosi(%x) : i32;' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_0 = fptrunc(%x) : f32;' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_0 = fpext(%x) : f64;' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_0 = bitcast(%x) : i32;' "$tmp/$source.air" >/dev/null
  fi
  if [[ "$source" == ptrs ]]; then
    grep -F 'let %air4_tmp_0 = load(%p) : i32;' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_0 = mul(%n, 8:i64);' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_1 = addr(%p, %air4_tmp_0);' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_0 = store(%p, %v);' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_2 = load(%air4_tmp_1) : i32;' "$tmp/$source.air" >/dev/null
  fi
  if [[ "$source" == match_dense ]]; then
    # C9: consecutive literal arms are a binary search on `value - base`: one
    # `sub`, one unsigned span test and 7 `slt` splits for 8 arms (3 compares on
    # any path), and NOT one `eq` per arm.
    grep -F 'let %air4_tmp_0 = sub(' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_1 = ult(%air4_tmp_0, 8:i64);' "$tmp/$source.air" >/dev/null
    ! grep -F ' = eq(' "$tmp/$source.air" >/dev/null
    [[ $(grep -c -F ' = slt(%air4_tmp_0, ' "$tmp/$source.air") -eq 7 ]]
  fi
  if [[ "$source" == match_sparse ]]; then
    # C9 control: 0, 2, 4, 6 is not a dense ordinal set — the value does not
    # name the arm — so this match keeps the linear chain and never gets a
    # span test.
    grep -F 'let %air4_tmp_0 = eq(%x, 0:i64);' "$tmp/$source.air" >/dev/null
    ! grep -F ' = ult(' "$tmp/$source.air" >/dev/null
    ! grep -F ' = sub(' "$tmp/$source.air" >/dev/null
  fi
  if [[ "$source" == match_tail ]]; then
    # C9: the arms after the run stay on the chain in the search's miss branch,
    # in source order — 9 is still tested with `eq` after the span test.
    grep -F 'let %air4_tmp_1 = ult(%air4_tmp_0, 4:i64);' "$tmp/$source.air" >/dev/null
    grep -F 'let %air4_tmp_5 = eq(%x, 9:i64);' "$tmp/$source.air" >/dev/null
  fi
  if [[ "$source" == do_while ]]; then
    # C16: a do-while is emitted ROTATED. The head block holds the body, and a
    # latch join holds the condition and carries the loop's values; `continue`
    # jumps straight to that latch. The old shape carried a phase bit through
    # the loop and tested it every iteration, so an `i1` join parameter here
    # means the phase flag came back.
    grep -F 'join ^air4_latch_' "$tmp/$source.air" >/dev/null
    grep -F 'jump ^air4_latch_2(' "$tmp/$source.air" >/dev/null
    ! grep -F ': i1)' "$tmp/$source.air" >/dev/null
    ! grep -F '%ph' "$tmp/$source.air" >/dev/null
  fi
  "$AIR4" check "$tmp/$source.air"
done

# The emitted shapes must also return the right VALUES. `aireval` lowers the
# AIR and runs it, so these tables are the arm-selection proof: a search that
# picks a neighbouring arm on a boundary input fails here even though the AIR
# still checks structurally.
table_ok=0
check_table() { # stem fn lo hi expected-space-separated
  local stem=$1 fn=$2 lo=$3 hi=$4; shift 4
  local i=$lo got want
  for want in "$@"; do
    got=$("$AIRVAL" "$tmp/$stem.air" "@$fn" "$i" "$i" | head -1 | sed 's/.* = //')
    [[ "$got" == "$want" ]] || {
      echo "$stem.pie: @$fn($i) = $got, expected $want" >&2
      exit 1
    }
    i=$((i + 1))
  done
  table_ok=$((table_ok + 1))
}
check_table match_dense dense 0 7 100 101 102 103 104 105 106 107
check_table match_dense dense 8 8 0
check_table match_dense dense -2 -2 0
check_table match_sparse sparse 0 7 10 0 12 0 14 0 16 0
# The run's miss branch must land on the arms after it, in order: 4..8 fall
# through the `9` test to `_`, and 9 itself takes the literal arm.
check_table match_tail tail 0 3 10 11 12 13
check_table match_tail tail 4 8 0 0 0 0 0
check_table match_tail tail 9 9 90
check_table match_tail tail -1 -1 0

cp tests/pfront/air4/refuse_undefined.pie "$tmp/refuse_undefined.pie"
printf 'stale artifact\n' > "$tmp/refuse_undefined.air"
set +e
"$PIEPARSER" --quiet --no-theory "$tmp/refuse_undefined.pie" >"$tmp/refusal.log" 2>&1
status=$?
set -e
[[ $status -eq 2 ]] || { cat "$tmp/refusal.log" >&2; echo "expected source-error exit 2, got $status" >&2; exit 1; }
grep -F 'refusing to emit AIR 4' "$tmp/refusal.log" >/dev/null
test ! -e "$tmp/refuse_undefined.air"

echo "Pfront -> AIR 4.0 lowering (default FILE.air) + invalid-source stale-output checks + $table_ok value tables: PASS"
