#!/bin/bash
# AIR 3.0 lowering corpus, AIR-SIDE ONLY (the boundary is the .air emission;
# nothing below it executes any more):
#   pfrontc --emit-air-low -> airtool verify-low -> airtool verify -> airtool lint
#
# Statuses:  PASS      emitted a low .air that the verifier and the linter accept
#            FRONT     the front end itself rejects the program (tests/exec/XFAIL.tsv territory)
#            NOLOWER   pfrontc --emit-air-low reported a construct it does not lower yet (first diagnostic shown)
#            VERIFY    the emitted .air was rejected by verify-low / verify / lint   (a LOWERING BUG, must be 0)
#            CRASH     pfrontc or airtool died                                        (must be 0)
#
# The programs' own `-- EXPECT:` / `-- EXIT:` headers stay in the corpus for
# the future backend rebuild; nothing reads them here.
#
# Usage: tests/air3/low_corpus.sh [-v] [--tsv OUT] [files...]   (default: tests/exec/*.pie tests/exec/pear/*.pie)
set -u
cd "$(dirname "$0")/../.."
V=0; TSV=""; files=()
while [ $# -gt 0 ]; do case "$1" in -v) V=1;; --tsv) TSV="$2"; shift;; *) files+=("$1");; esac; shift; done
[ ${#files[@]} = 0 ] && files=(tests/exec/*.pie tests/exec/pear/*.pie)
W=tmp/low-corpus; rm -rf "$W"; mkdir -p "$W"
declare -A cnt; : > "$W/rows.tsv"
for f in "${files[@]}"; do
    [ -f "$f" ] || continue
    id=$(echo "${f#tests/exec/}" | sed 's/\.pie$//; s#/#_#g')
    low="$W/$id.low.air"; st=""; why=""
    out=$(PFRONT_LOW_OUT="$low" ./pfrontc "$f" --emit-air-low --quiet 2>&1); rc=$?
    if [ $rc -ge 3 ]; then st=CRASH; why=$(echo "$out" | head -1 | cut -c1-110)
    elif echo "$out" | grep -q 'errors=[1-9]'; then
        st=FRONT; why=$(PFRONT_LOW_OUT="$low" ./pfrontc "$f" --emit-air-low 2>&1 | grep -m1 -i 'error' | cut -c1-110)
    elif [ ! -f "$low" ]; then
        st=NOLOWER; why=$(echo "$out" | grep -m1 'air-low:\|error' | sed 's/^air-low: error: //' | cut -c1-110)
    elif ! tmp/airtool verify-low "$low" >"$W/$id.v" 2>&1; then st=VERIFY; why=$(head -1 "$W/$id.v" | cut -c1-110)
    elif ! tmp/airtool verify "$low" >"$W/$id.v" 2>&1; then st=VERIFY; why="verify: $(head -1 "$W/$id.v" | cut -c1-100)"
    elif ! tmp/airtool lint "$low" >"$W/$id.v" 2>&1; then st=VERIFY; why="lint: $(head -c 100 "$W/$id.v")"
    else st=PASS; fi
    cnt[$st]=$(( ${cnt[$st]:-0} + 1 ))
    printf '%s\t%s\t%s\n' "$id" "$st" "$why" >> "$W/rows.tsv"
    [ "$st" != PASS ] && [ $V = 1 ] && printf '  %-8s %-34s %s\n' "$st" "$id" "$why"
    [ "$st" = PASS ] && [ $V = 1 ] && printf '  %-8s %s\n' PASS "$id"
done
[ -n "$TSV" ] && cp "$W/rows.tsv" "$TSV"
echo "low corpus: PASS=${cnt[PASS]:-0} FRONT=${cnt[FRONT]:-0} NOLOWER=${cnt[NOLOWER]:-0} VERIFY=${cnt[VERIFY]:-0} CRASH=${cnt[CRASH]:-0} of ${#files[@]}"
[ "${cnt[VERIFY]:-0}" = 0 ] && [ "${cnt[CRASH]:-0}" = 0 ]
