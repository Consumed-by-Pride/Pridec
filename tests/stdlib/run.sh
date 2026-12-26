#!/usr/bin/env bash
# The stdlib gate: every module compiles, and the warning count only ratchets.
#
# "The stdlib compiles clean" is a headline claim, so it is checked rather than
# remembered. Two numbers matter and they are different numbers:
#
#   errors   — must be zero for every module, no exceptions, no ledger.
#   warnings — a floor, not a goal. The current population is two deliberate
#              codes: W3010 (a binding shadows an earlier one in the same
#              scope) and W4001 (unused binding). Both are style facts about
#              library code compiled with `--lint`-less defaults, so they are
#              tolerated here but may never grow: the gate fails when the total
#              rises above tests/stdlib/warnings.floor, and that file is
#              lowered by hand as the modules are tidied.
#
# Usage: tests/stdlib/run.sh [--update]
set -uo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
cd "$root" || exit 2

BIN=${PFRONTC:-./pfrontc}
FLOOR_FILE=tests/stdlib/warnings.floor
[ -x "$BIN" ] || { echo "stdlib: no pfrontc at $BIN" >&2; exit 2; }

total=0 errs=0 warn=0
hist=$(mktemp)
trap 'rm -f "$hist"' EXIT

while IFS= read -r f; do
  total=$((total + 1))
  out=$("$BIN" --plain "$f" -I . -I stdlib -o /dev/null 2>&1)
  # The summary block, not the first "errors :" in the output: the per-pass
  # counters ("arity errors : 3") sit above it and mean something else.
  summary=$(printf '%s\n' "$out" | sed -n '/=== summary ===/,$p')
  e=$(printf '%s\n' "$summary" | grep -oE 'errors +: [0-9]+' | grep -oE '[0-9]+' | head -1)
  w=$(printf '%s\n' "$summary" | grep -oE 'warnings +: [0-9]+' | grep -oE '[0-9]+' | head -1)
  if [ "${e:-1}" != "0" ]; then
    errs=$((errs + 1))
    printf '  FAIL  %s: %s error(s)\n' "$f" "${e:-unknown}"
    printf '%s\n' "$out" | grep -E 'error\[' | head -2 | sed 's/^/        /'
  fi
  warn=$((warn + ${w:-0}))
  printf '%s\n' "$out" | grep -oE 'warning\[W[0-9]+\]' >> "$hist"
done < <(find stdlib -name '*.pie' | sort)

if [ -s "$hist" ]; then
  echo "stdlib warnings by code:"
  sort "$hist" | uniq -c | sort -rn | sed 's/^/  /'
fi

if [ "$errs" -ne 0 ]; then
  echo "stdlib: $errs of $total modules do not compile" >&2
  exit 1
fi

if [ "${1:-}" = "--update" ]; then
  printf '%d\n' "$warn" > "$FLOOR_FILE"
  echo "stdlib: recorded $warn warnings as the new floor"
  exit 0
fi

floor=$(cat "$FLOOR_FILE" 2>/dev/null || echo 0)
if [ "$warn" -gt "$floor" ]; then
  echo "stdlib: $warn warnings, above the recorded floor of $floor" >&2
  echo "stdlib: tidy the new ones, or lower/raise the floor deliberately" >&2
  exit 1
fi
printf 'stdlib: %d/%d modules compile, 0 errors, %d warnings (floor %d) — PASS\n' \
  "$total" "$total" "$warn" "$floor"
