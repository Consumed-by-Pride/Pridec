#!/usr/bin/env bash
# tests/exec/run.sh — evaluate the execution corpus against value tables.
#
#   tests/exec/run.sh            check every table row against the compiler
#   tests/exec/run.sh --list     print the rows without running anything
#
# What this gate is: `tests/exec` is the corpus that a BACKEND will one day run
# as processes. There is no backend, so the only value any of these programs can
# produce today comes from the AIR 4 interpreter -- and until this file existed,
# nothing checked that any of them produced anything at all (the eight tables in
# tests/pfront/air4/run.sh covered match dispatch, nothing else).
#
# The oracle is tests/exec/values.tsv, written by hand from the programs' own
# semantics. Recording the interpreter's output instead would make the gate
# circular; that file is the thing being trusted, so it is the thing a human
# writes.
#
# A row has two shapes, matching `aireval`'s two:
#
#   PROGRAM  FN  LO  HI       v1 v2 ...   sweep FN over LO..HI (one parameter)
#   PROGRAM  FN  at  A,B,...  v            one call, arguments written out
#
# `at` with `-` in the argument column calls FN with NO arguments (a `() -> i64`
# function). The second shape is what lets a program expose a two- or
# three-parameter function; the sweep shape only reaches unary `i64 -> i64`.
set -euo pipefail
cd "$(dirname "$0")/../.."
PFRONTC=${PFRONTC:-./pfrontc}
AIR4=${AIR4:-./AIR/build/air4}
AIRVAL=${AIRVAL:-./AIR/build/aireval}
TABLE=${TABLE:-tests/exec/values.tsv}

[[ -f "$TABLE" ]] || { echo "missing value table: $TABLE" >&2; exit 2; }

# `--list` reads the table and nothing else, so it works where the toolchain does
# not: a sandbox without `pfrontc` can still see what the oracle claims.
if [[ "${1:-}" == "--list" ]]; then
  grep -vE '^\s*(#|$)' "$TABLE"
  exit 0
fi

for tool in "$PFRONTC" "$AIR4" "$AIRVAL"; do
  [[ -x "$tool" ]] || { echo "missing executable: $tool" >&2; exit 2; }
done

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

rows=0; values=0; programs=""
while IFS=$'\t' read -r program fn lo hi expected; do
  case "$program" in ''|'#'*) continue ;; esac
  source="tests/exec/$program"
  [[ -f "$source" ]] || { echo "no such program: $source" >&2; exit 1; }

  # One compile per program, cached for the rows that share it.
  stem="$tmp/$(basename "$source" .pie)"
  if [[ ! -f "$stem.lair" ]]; then
    # `pfrontc` exits 1 when it emitted with warnings and 2 when it refused the
    # source, so "wrote AIR" -- not "exited 0" -- is the success condition here.
    status=0
    "$PFRONTC" --plain --quiet "$source" -I . -I stdlib -o "$stem.air" > "$tmp/compile.log" 2>&1 || status=$?
    if [[ $status -ge 2 || ! -s "$stem.air" ]]; then
      sed -n '1,20p' "$tmp/compile.log" >&2
      echo "exec: the front end refused $source (exit $status)" >&2
      exit 1
    fi
    "$AIR4" lower "$stem.air" > "$stem.lair" 2> "$tmp/lower.log" || {
      sed -n '1,20p' "$tmp/lower.log" >&2
      echo "exec: air4 could not lower $source" >&2
      exit 1
    }
    programs="$programs $program"
  fi

  # How this row asks for its value, and how many values it should produce.
  read -r -a want <<< "$expected"
  if [[ "$lo" == "at" ]]; then
    # `-` in the argument column means NO arguments: a tab-separated empty
    # field collapses when read, so absence needs a spelling.
    args_col=$hi
    [[ "$args_col" == "-" ]] && args_col=""
    n=1
    where="@$fn($args_col)"
    eval_args=(--at "$args_col")
  else
    n=$((hi - lo + 1))
    where="@$fn($lo..$hi)"
    eval_args=("$lo" "$hi")
  fi
  if [[ ${#want[@]} -ne $n ]]; then
    echo "exec: $program $where needs $n values, the table has ${#want[@]}" >&2
    exit 1
  fi

  # `@fn(x) = value` per input, then a `steps ...` summary line.
  "$AIRVAL" "$stem.lair" "@$fn" "${eval_args[@]}" > "$tmp/eval.log" 2>&1 || {
    sed -n '1,20p' "$tmp/eval.log" >&2
    echo "exec: aireval refused $program $where" >&2
    exit 1
  }
  got=()
  while IFS= read -r line; do
    case "$line" in
      *') = '*) got+=("${line##*) = }") ;;
      steps\ *) : ;;
      *) ;;
    esac
  done < "$tmp/eval.log"

  if [[ ${#got[@]} -ne $n ]]; then
    sed -n '1,20p' "$tmp/eval.log" >&2
    echo "exec: $program $where printed ${#got[@]} values, expected $n" >&2
    exit 1
  fi
  for i in $(seq 0 $((n - 1))); do
    if [[ "${got[$i]}" != "${want[$i]}" ]]; then
      if [[ "$lo" == "at" ]]; then
        echo "$program: @$fn($hi) = ${got[$i]}, expected ${want[$i]}" >&2
      else
        echo "$program: @$fn($((lo + i))) = ${got[$i]}, expected ${want[$i]}" >&2
      fi
      exit 1
    fi
  done
  rows=$((rows + 1))
  values=$((values + n))
done < "$TABLE"

nprograms=$(printf '%s\n' $programs | sort -u | wc -l | tr -d ' ')
echo "exec: $values values over $rows sweeps in $nprograms programs match the table — PASS"
