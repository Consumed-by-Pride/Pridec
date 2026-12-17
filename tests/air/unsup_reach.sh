#!/bin/bash
# tests/air/unsup_reach.sh -- reachability gate for the lowerer's refusals.
#
# Every `lw.unsup(node, "...")` in pfront/pear_ir/air_low.c3 counts an error and
# the emitter writes NO .air. This script derives the refusal set from those
# call sites (the source of truth, so it cannot drift from the code), runs the
# real corpus through `./pfrontc --emit-air-low`, reads the diagnostics, and
# prints one verdict per distinct refusal:
#
#   REACHED   <fixture>:<line>:<col>  "<refusal>"  [pfront/pear_ir/air_low.c3:<call site>]
#   UNREACHED                         "<refusal>"  [pfront/pear_ir/air_low.c3:<call site>]
#
# REACHED means some corpus program actually triggered it (measured by running
# the program and reading its diagnostics -- never by grepping fixtures for
# keywords).  UNREACHED means "no fixture exercises it yet", NOT "dead code":
# this script measures, it does not triage.
#
# Call sites whose second argument is not a string literal cannot be matched
# statically.  They are listed separately as DYNAMIC with a count, and any
# refusal diagnostic that matches no static string is reported as a
# dynamic-origin hit instead of being silently dropped.
#
# Snapshot: tmp/unsup_reach.snapshot (tmp/ is gitignored; nothing is committed
# from this unit -- the reviewer regenerates baselines centrally).
#   (no flags)  full report; snapshot created on first run; FAILS when the scan
#               finds a refusal string that is not in the snapshot (an
#               untriaged NEW refusal -- that failure is the whole value)
#   --check     exit 0 only if the refusal set is IDENTICAL to the snapshot
#               (missing snapshot, addition or removal => exit 1)
#   --update    rewrite the snapshot from the current source
#
# The script FAILS LOUDLY if the corpus produced zero .air files: a scan over
# an empty corpus would report every refusal UNREACHED, the worst possible
# output.
#
# Usage: bash tests/air/unsup_reach.sh [--check | --update]
set -u
cd "$(dirname "$0")/../.."

SRC=pfront/pear_ir/air_low.c3
SNAP=tmp/unsup_reach.snapshot
W=tmp/unsup_reach
PF=./pfrontc

die() { echo "unsup_reach: FAIL: $*" >&2; exit 1; }

MODE=run
case "${1:-}" in
    "") ;;
    --check)  MODE=check ;;
    --update) MODE=update ;;
    -h|--help) sed -n 's/^# \{0,1\}//p' "$0" | sed -n '2,30p'; exit 0 ;;
    *) die "unknown argument '$1' (use --check or --update)" ;;
esac
[ "$#" -le 1 ] || die "too many arguments"

# ── 1. refusal set, straight out of air_low.c3 ──────────────────────────────
[ -f "$SRC" ] || die "$SRC not found (run from the repo root?)"
[ -x "$PF" ] || die "./pfrontc not found -- build it first:
  bash tests/grown/setup_toolchain.sh
  make pfrontc C3C=\$HOME/.cache/c3tool/c3c086 C3C_LIB=\$HOME/c3lib086"

rm -rf "$W"
mkdir -p "$W" tmp

re_static='lw\.unsup\([^,]+, "([^"]*)"'
static="$W/static.tsv";      : > "$static"
dynamic="$W/dynamic.tsv";    : > "$dynamic"
# Several call sites can share one source line, so walk every occurrence
# left-to-right: static-shaped ones give their string literal, the rest are
# DYNAMIC (second argument built at runtime).
while IFS=: read -r ln rest; do
    work=$rest
    while :; do
        case $work in *"lw.unsup("*) ;; *) break ;; esac
        cand="lw.unsup(${work#*lw.unsup(}"
        if [[ $cand =~ ^$re_static ]]; then
            m=${BASH_REMATCH[0]}
            printf '%s\t%s\n' "$ln" "${BASH_REMATCH[1]}" >> "$static"
            work=${cand:${#m}}
        else
            tail=${cand#*lw.unsup(}
            arg=${tail%%;*}
            trimmed=$(printf 'lw.unsup(%s' "$arg" | sed -E 's/[[:space:]]+$//')
            printf '%s\t%s\n' "$ln" "$trimmed" >> "$dynamic"
            work=$tail
        fi
    done
done < <(grep -n 'lw\.unsup(' "$SRC")

n_sites=$(( $(wc -l < "$static") + $(wc -l < "$dynamic") ))
[ "$n_sites" -gt 0 ] || die "no lw.unsup call sites found in $SRC -- extraction has drifted from the code"
# distinct strings, source order, first call site kept
awk -F'\t' '!seen[$2]++' "$static" > "$W/static.distinct"
n_refusals=$(wc -l < "$W/static.distinct")
[ "$n_refusals" -gt 0 ] || die "zero static refusal strings extracted from $SRC"
n_dyn=$(wc -l < "$dynamic")

# ── 2. run the real corpus, collect refusal diagnostics ─────────────────────
mapfile -t files < <(find tests/exec tests/lowering examples tests/air3/prog \
                     -name '*.pie' 2>/dev/null | LC_ALL=C sort)
[ "${#files[@]}" -gt 0 ] || die "corpus is empty: no .pie files under tests/exec tests/lowering examples tests/air3/prog"

diag="$W/diag.log"; : > "$diag"
t0=$(date +%s%N)
for f in "${files[@]}"; do
    id=$(printf '%s' "$f" | sed 's#[/.]#_#g')
    out=$(timeout 60 env PFRONT_LOW_OUT="$W/$id.low.air" \
          "$PF" "$f" --emit-air-low --plain --quiet 2>&1) || true
    printf '%s\n' "$out" | grep -F 'not lowered yet' \
        | sed "s|^|$f\t|" >> "$diag"
done
t1=$(date +%s%N)
elapsed_ms=$(( (t1 - t0) / 1000000 ))

n_air=$(find "$W" -maxdepth 1 -name '*.low.air' | wc -l)
[ "$n_air" -gt 0 ] || die "zero .air files generated across ${#files[@]} corpus programs -- refusing to score an empty corpus (every refusal would read UNREACHED)"

# ── 3. verdicts ─────────────────────────────────────────────────────────────
echo "== refusals from $SRC ($n_sites call sites, $n_refusals distinct static strings) =="
reached=0; unreached=0
while IFS=$'\t' read -r ln s; do
    needle="not lowered yet ($s)"
    hits=$(grep -F "$needle" "$diag" || true)
    if [ -n "$hits" ]; then
        first=$(printf '%s\n' "$hits" | head -1)
        fx=$(printf '%s' "$first" | cut -f1)
        coord=$(printf '%s' "$first" | sed -nE 's/.*error: ([0-9]+):([0-9]+):.*/\1:\2/p')
        n_fx=$(printf '%s\n' "$hits" | cut -f1 | LC_ALL=C sort -u | wc -l)
        more=""
        if [ "$n_fx" -gt 1 ]; then
            more=" (+$((n_fx - 1)) more fixture(s): $(printf '%s\n' "$hits" | cut -f1 | LC_ALL=C sort -u | tail -n +2 | paste -sd, -))"
        fi
        printf 'REACHED   %s:%s%s  "%s"  [pfront/pear_ir/air_low.c3:%s]\n' \
            "$fx" "${coord:-?}" "$more" "$s" "$ln"
        reached=$((reached + 1))
    else
        printf 'UNREACHED %50s  "%s"  [pfront/pear_ir/air_low.c3:%s]\n' \
            '' "$s" "$ln"
        unreached=$((unreached + 1))
    fi
done < "$W/static.distinct"

echo
echo "== DYNAMIC call sites (second argument is not a string literal): $n_dyn =="
while IFS=$'\t' read -r ln rest; do
    printf 'DYNAMIC   pfront/pear_ir/air_low.c3:%s  %s\n' "$ln" "$rest"
done < "$dynamic"

# refusal diagnostics that match NO static string: produced by a dynamic site
awk -F'\t' '{print "not lowered yet (" $2 ")"}' "$W/static.distinct" > "$W/needles"
all_refusal=$(grep -F 'not lowered yet' "$diag" | LC_ALL=C sort -u || true)
dyn_hits=""
if [ -n "$all_refusal" ]; then
    matched=$(grep -F -f "$W/needles" "$diag" | LC_ALL=C sort -u || true)
    if [ -n "$matched" ]; then
        printf '%s\n' "$all_refusal" > "$W/refusal.all"
        printf '%s\n' "$matched"     > "$W/refusal.matched"
        dyn_hits=$(LC_ALL=C comm -23 "$W/refusal.all" "$W/refusal.matched")
    else
        dyn_hits=$all_refusal
    fi
fi
if [ -n "$dyn_hits" ]; then
    echo
    echo "== dynamic-origin refusals (diagnostic text built at runtime, matches no static string) =="
    printf '%s\n' "$dyn_hits" | sed 's/^/HIT     /'
fi

echo
echo "counts: REACHED=$reached UNREACHED=$unreached of $n_refusals distinct static refusals | DYNAMIC call sites=$n_dyn"
echo "corpus: ${#files[@]} programs, $n_air .low.air emitted, scan $(awk -v ms="$elapsed_ms" 'BEGIN{printf "%.1f", ms/1000}')s"

# ── 4. snapshot gate ────────────────────────────────────────────────────────
LC_ALL=C cut -f2 "$W/static.distinct" | LC_ALL=C sort > "$W/cur.set"

case $MODE in
update)
    cp "$W/cur.set" "$SNAP"
    echo "snapshot updated: $SNAP ($(wc -l < "$SNAP") strings)"
    exit 0 ;;
run)
    if [ ! -f "$SNAP" ]; then
        cp "$W/cur.set" "$SNAP"
        echo "snapshot created: $SNAP ($(wc -l < "$SNAP") strings)"
        exit 0
    fi
    new=$(LC_ALL=C comm -13 "$SNAP" "$W/cur.set")
    gone=$(LC_ALL=C comm -23 "$SNAP" "$W/cur.set")
    if [ -n "$new" ]; then
        {
            echo "unsup_reach: GATE FAIL: new refusal string(s) not in $SNAP --"
            echo "  nobody has triaged these. Triage them, then either delete"
            echo "  them from the source or run: bash tests/air/unsup_reach.sh --update"
            printf '%s\n' "$new" | sed 's/^/  + /'
        } >&2
        exit 1
    fi
    if [ -n "$gone" ]; then
        echo "note: refusal string(s) gone since the snapshot (someone removed a refusal):"
        printf '%s\n' "$gone" | sed 's/^/  - /'
        echo "  refresh with: bash tests/air/unsup_reach.sh --update"
    fi
    echo "snapshot: $SNAP matches ($(wc -l < "$SNAP") strings)"
    exit 0 ;;
check)
    [ -f "$SNAP" ] || die "--check: no snapshot at $SNAP -- run 'bash tests/air/unsup_reach.sh' first to create it"
    new=$(LC_ALL=C comm -13 "$SNAP" "$W/cur.set")
    gone=$(LC_ALL=C comm -23 "$SNAP" "$W/cur.set")
    if [ -n "$new" ] || [ -n "$gone" ]; then
        {
            echo "unsup_reach: GATE FAIL: refusal set differs from $SNAP"
            [ -n "$new" ]  && printf '%s\n' "$new"  | sed 's/^/  + new:  /'
            [ -n "$gone" ] && printf '%s\n' "$gone" | sed 's/^/  - gone: /'
        } >&2
        exit 1
    fi
    echo "snapshot: $SNAP matches ($(wc -l < "$SNAP") strings)"
    exit 0 ;;
esac
