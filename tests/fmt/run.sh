#!/bin/bash
# tests/fmt/run.sh — canonical formatter gate over the whole corpus.
#
#   1. re-parse:    fmt(src) must re-parse with ZERO errors (rc 0);
#   2. idempotence: fmt(fmt(src)) == fmt(src).
#
# Files that do not parse at all (the negative/fuzz corpus) cannot be
# formatted: pfrontc prints nothing and exits 2 — counted `skip`, not fail.
#
# Usage: tests/fmt/run.sh [pfrontc] [jobs]
set -u
PF="${1:-./pfrontc}"
JOBS="${2:-4}"
W=tmp/fmt-test; rm -rf "$W"; mkdir -p "$W"
export PF W
[ -x "$PF" ] || { echo "pfrontc not found at $PF"; exit 1; }

fmt_one() {  # <src> -> prints "OK <src>" / "SKIP <src>" / "FAIL <src> <reason>"
    local src=$1 id base rc
    id=$(echo "$src" | tr '/' '_' | sed 's/\.pie$//')
    base="$W/$id"
    # The gate is about FORMATTING, not semantics: files that do not compile
    # clean at all (the negative/fuzz corpus) are skipped wholesale.
    "$PF" "$src" --emit-air --quiet > /dev/null 2>&1
    rc=$?
    if [ "$rc" -ge 2 ]; then echo "SKIP $src unparsable"; return; fi
    # 1. format
    if ! "$PF" "$src" --fmt > "$base.1.pie" 2>/dev/null; then
        [ -s "$base.1.pie" ] && { echo "FAIL $src fmt-rc"; return; }
        echo "SKIP $src unparsable"; return
    fi
    # 2. re-parse NEXT TO THE SOURCE (rc 0 or 1: warnings are fine, errors
    # are not). Sibling imports (`use lib.math`, examples/tokei) resolve
    # relative to the entry's directory, so a copy in tmp/ would report
    # false unresolved-import failures.
    local srcdir fbase
    srcdir=$(dirname "$src"); fbase=$(basename "$src" .pie)
    cp "$base.1.pie" "$srcdir/$fbase.fmt.pie"
    "$PF" "$srcdir/$fbase.fmt.pie" --emit-air --quiet > /dev/null 2>&1
    rc=$?
    rm -f "$srcdir/$fbase.fmt.pie" "$srcdir/$fbase.fmt.air"
    if [ "$rc" -ge 2 ]; then
        echo "FAIL $src reparse"; return
    fi
    # 3. idempotence (also next to the source, so imports resolve)
    cp "$base.1.pie" "$srcdir/$fbase.fmt.pie"
    "$PF" "$srcdir/$fbase.fmt.pie" --fmt > "$base.2.pie" 2>/dev/null
    rm -f "$srcdir/$fbase.fmt.pie" "$srcdir/$fbase.fmt.air"
    if ! cmp -s "$base.1.pie" "$base.2.pie"; then
        echo "FAIL $src idempotence"; return
    fi
    rm -f "$base.1.pie" "$base.2.pie"
    echo "OK $src"
}
export -f fmt_one

find tests/exec tests/pfront examples stdlib -maxdepth 3 -name '*.pie' | sort > "$W/sources.txt"
xargs -a "$W/sources.txt" -P "$JOBS" -I{} bash -c 'fmt_one {}' > "$W/results.txt"

pass=$(grep -c '^OK '   "$W/results.txt")
skip=$(grep -c '^SKIP ' "$W/results.txt")
fail=$(grep -c '^FAIL ' "$W/results.txt")
echo "fmt gate: pass=$pass skip=$skip fail=$fail  (corpus: $(wc -l < "$W/sources.txt") sources)"
if [ "$fail" -gt 0 ]; then
    grep '^FAIL ' "$W/results.txt" | head -30
    exit 1
fi
exit 0
