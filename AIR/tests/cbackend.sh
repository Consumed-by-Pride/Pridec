#!/usr/bin/env bash
# The C backend, judged case by case.
#
#   bash tests/cbackend.sh            run every case in tests/cbackend/cases.tsv
#   bash tests/cbackend.sh --list     print the cases and exit
#   VERBOSE=1 bash tests/cbackend.sh  print every case, not just failures
#
# `air4c` translates a module's scalar integer subset to one C file. This gate
# compiles that file with the system C compiler and runs each case twice: once
# through the generated program and once through build/aireval, the reference
# interpreter. The two lines must be identical, so the gate is a differential
# test between two independent implementations of the same semantics.
#
# Where a case also carries a literal, the literal is arithmetic written out by
# hand in cases.tsv (or a value a document in this tree publishes). It is checked
# against the C program and, when the row also says `ref`, against the
# interpreter. Nothing here records a run of either implementation.
#
# The subset is the point: a module the backend cannot express must be refused by
# name, not mistranslated. refuse_memory.air is the negative control for that.
set -euo pipefail
cd "$(dirname "$0")/.."

AIR4C=${AIR4C:-./build/air4c}
AIRVAL=${AIRVAL:-./build/aireval}
CC=${CC:-cc}
# Overridable so the gate can check itself (a wrong literal, a case for a
# function that does not exist, a floor that is too high).
CASES=${CASES:-tests/cbackend/cases.tsv}
FLOOR=${FLOOR:-tests/cbackend/observations.floor}
# Every module named refuse_*.air is a negative control: it is outside the subset
# and must be refused, by name, with nothing written.
REFUSE_GLOB=tests/cbackend/refuse_*.air

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

list_only=0
[[ ${1:-} == --list ]] && list_only=1

# --- the gate's own regression test -------------------------------------------
# Two backends that are wrong in exactly one way each. The gate has to reject
# both, for the stated reason: a gate that cannot fail is not a gate.
if [[ ${1:-} == --self-check ]]; then
    chmod +x tests/cbackend/fake/always_zero tests/cbackend/fake/always_translates
    failures=0
    selfcheck() { # $1 fake backend, $2 text the gate must fail with
        local out status
        set +e
        # A short manifest on purpose: the self-check needs one case of each
        # kind, not the whole gate twice.
        out=$(CBACKEND_SELF=1 AIR4C=$1 \
              CASES=tests/cbackend/fake/cases.tsv \
              FLOOR=tests/cbackend/fake/floor bash "$0" 2>&1)
        status=$?
        set -e
        if (( status == 0 )); then
            printf '  FAIL self-check: the gate accepted %s\n' "$(basename "$1")"
            failures=$((failures + 1))
        elif [[ $out != *"$2"* ]]; then
            printf '  FAIL self-check: the gate rejected %s for the wrong reason\n' "$(basename "$1")"
            printf '%s\n' "$out" | grep -E 'FAIL|refused' | head -4 | sed 's/^/    /'
            failures=$((failures + 1))
        else
            printf '  ok   self-check: %s rejected (%s)\n' "$(basename "$1")" "$2"
        fi
    }
    selfcheck tests/cbackend/fake/always_zero "C wrote"
    selfcheck tests/cbackend/fake/always_translates "expected exit 3"
    if (( failures > 0 )); then
        echo "cbackend: self-check FAILED ($failures)"
        exit 1
    fi
    echo "cbackend: self-check passed (2 fakes rejected, each for its own reason)"
    exit 0
fi

for tool in "$AIR4C" "$AIRVAL"; do
    if [[ ! -x $tool ]]; then
        echo "cbackend: $tool is missing; run make in AIR/" >&2
        exit 2
    fi
done
[[ -f $CASES ]] || { echo "cbackend: $CASES is missing" >&2; exit 2; }

if (( list_only )); then
    awk -F'\t' '!/^#/ && NF >= 4 { printf "%-30s %-16s %-14s %s\n", $1, $2, $3, $4 }' "$CASES"
    exit 0
fi

fail=0
note() { printf '  %s\n' "$*"; }
bad() { printf '  FAIL %s\n' "$*"; fail=$((fail + 1)); }

# --- the tool's own contract ---------------------------------------------------
# `--version` says what this is and which version it belongs to, so a stale binary
# is visible in a log rather than silently answering.
version=$("$AIR4C" --version) || bad "air4c --version exited nonzero"
[[ $version == *"AIR 4 to C"* ]] || bad "air4c --version does not say what it translates"
[[ $version == *"$(sed -n 's/^PRIDE_VERSION *= *"\(.*\)"/\1/p' Makefile)"* ]] \
    || bad "air4c --version does not carry the Makefile's version"

# --- determinism ---------------------------------------------------------------
# The C for one module is the same bytes every time. Without this the gate's own
# comparisons would be reproducible while the tool's were not.
"$AIR4C" tests/cbackend/calls.air -o "$tmp/det1.c"
"$AIR4C" tests/cbackend/calls.air -o "$tmp/det2.c"
if ! cmp -s "$tmp/det1.c" "$tmp/det2.c"; then
    bad "two translations of tests/cbackend/calls.air differ"
else
    note "deterministic: two translations of the same module are identical"
fi

# --- the refusal path ---------------------------------------------------------
# Each negative control is a module the subset does not cover: memory, a float, a
# pointer. A backend that compiled one of them would be answering a question it
# cannot answer, so the gate requires exit 3, a reason, and no output file.
refusals=0
for module in $REFUSE_GLOB; do
    set +e
    refusal=$("$AIR4C" "$module" -o "$tmp/refuse.c" 2>&1)
    status=$?
    set -e
    if (( status != 3 )); then
        bad "$module: expected exit 3 (refused), got $status"
    elif [[ -z $refusal ]]; then
        bad "$module: refused without a reason"
    elif [[ -s $tmp/refuse.c ]]; then
        bad "$module: refused but still wrote C"
    else
        note "refused by name: ${refusal#*: }"
        refusals=$((refusals + 1))
    fi
    rm -f "$tmp/refuse.c"
done
if (( refusals == 0 )); then
    bad "no negative controls found ($REFUSE_GLOB)"
fi

# --- the cases ----------------------------------------------------------------
file=""
exe=""
values=0
modules=0
line_no=0

build_module() { # $1 = air file; sets $exe
    local src=$1 stem
    stem=$(printf '%s' "$src" | tr '/' '_')
    exe=$tmp/$stem.bin
    "$AIR4C" "$src" -o "$tmp/$stem.c" || { bad "$src: air4c failed"; exe=""; return; }
    "$CC" -std=c11 -Wall -Wextra -Wpedantic -Werror -O1 \
        "$tmp/$stem.c" -o "$exe" 2> "$tmp/$stem.cc" || {
        bad "$src: generated C did not compile:"; sed 's/^/    /' "$tmp/$stem.cc" >&2; exe=""; return; }
    modules=$((modules + 1))
}

compare() { # $1 function, $2 comma-separated args (or "-"), $3 expect, $4.. argv
    local fn=$1 at=$2 expect=$3
    shift 3
    local got want ref label
    if ! got=$("$exe" "$fn" "$@" 2>/dev/null); then
        bad "$file $fn: the generated program exited nonzero (no such function, or it crashed)"
        return
    fi
    if (($# > 0)); then
        label="$fn($(printf '%s, ' "$@" | sed 's/, $//'))"
    else
        label="$fn()"
    fi

    if [[ $expect == ref* ]]; then
        if [[ $at == - ]]; then
            ref=$("$AIRVAL" "$file" "$fn" --at "" | head -1) || ref=""
        else
            ref=$("$AIRVAL" "$file" "$fn" --at "$at" | head -1) || ref=""
        fi
        if [[ -z $ref ]]; then
            bad "$file $label: the reference interpreter refused the call: $("$AIRVAL" "$file" "$fn" --at "${at/-/}" 2>&1 >/dev/null | head -1)"
            return
        fi
        if [[ $ref == *" = error:"* ]]; then
            bad "$file $label: the reference interpreter could not answer: $ref"
            return
        fi
        if [[ $got != "$ref" ]]; then
            bad "$file $label: C wrote [$got], interpreter wrote [$ref]"
            return
        fi
        values=$((values + 1))
    fi

    if [[ $expect == *"|"* || $expect != ref* ]]; then
        want="$label = ${expect##*|}"
        # `want` is built from the case, not from the program's own label, so a
        # wrong function name or argument list in the C program cannot hide here.
        if [[ $got != "$want" ]]; then
            bad "$file $label: C wrote [$got], the case says [$want]"
            return
        fi
        values=$((values + 1))
    fi

    [[ ${VERBOSE:-0} == 1 ]] && printf '  ok   %s\n' "$got"
    return 0
}

while IFS=$'\t' read -r cfile fn spec expect; do
    line_no=$((line_no + 1))
    [[ -z $cfile || $cfile == \#* ]] && continue
    if [[ -z ${expect:-} || -z ${spec:-} || -z ${fn:-} ]]; then
        bad "cases.tsv:$line_no: needs four tab-separated columns"
        continue
    fi
    if [[ $cfile != "$file" ]]; then
        file=$cfile
        build_module "$file"
    fi
    [[ -n $exe ]] || continue

    case $spec in
        at\ *)
            at=${spec#at }
            at=${at// /}
            if [[ $at == - ]]; then
                compare "$fn" - "$expect"
            else
                IFS=, read -r -a argv <<< "$at"
                compare "$fn" "$at" "$expect" "${argv[@]}"
            fi
            ;;
        sweep\ *)
            read -r lo hi <<< "${spec#sweep }"
            if [[ ! $lo =~ ^-?[0-9]+$ || ! $hi =~ ^-?[0-9]+$ ]] || (( lo > hi )); then
                bad "cases.tsv:$line_no: bad sweep [$spec]"
                continue
            fi
            for ((x = lo; x <= hi; x++)); do
                compare "$fn" "$x" "$expect" "$x"
            done
            ;;
        *)
            bad "cases.tsv:$line_no: unknown spec [$spec]"
            ;;
    esac
done < "$CASES"

# --- coverage ----------------------------------------------------------------
# The floor only goes up: it is the count of comparisons this gate made when the
# subset last grew, so a change that silently stops covering cases is caught.
floor=$(tr -d '[:space:]' < "$FLOOR")
if [[ ! $floor =~ ^[0-9]+$ ]]; then
    bad "$FLOOR does not hold a number"
elif (( values < floor )); then
    bad "coverage fell: $values comparisons, floor is $floor"
fi

# --- the corpus census --------------------------------------------------------
# Every AIR 4 module in this tree either translates or is refused, and only the
# negative controls may be refused. This covers AIR text and the LAIR examples,
# because the backend takes lowered modules and a .lair file is already there. A module that starts being refused, and a
# module that stops being refused, are both regressions this notices.
census_translated=0
census_refused=0
for module in examples/*.air tests/fixtures/*.air tests/cbackend/*.air LAIR/examples/*.lair; do
    set +e
    "$AIR4C" "$module" -o "$tmp/census.c" 2> "$tmp/census.err"
    status=$?
    set -e
    if (( status == 0 )); then
        census_translated=$((census_translated + 1))
        if [[ $module == $REFUSE_GLOB ]]; then
            bad "$module: translated, but it is a negative control and must be refused"
        fi
    elif (( status == 3 )); then
        census_refused=$((census_refused + 1))
        if [[ $module != $REFUSE_GLOB ]]; then
            bad "$module: refused ($(sed 's/^air4c: //' "$tmp/census.err")) but it is inside the subset"
        fi
    else
        bad "$module: air4c exited $status: $(head -1 "$tmp/census.err")"
    fi
done

if (( fail > 0 )); then
    echo "cbackend: FAILED ($fail problem(s), $values comparisons over $modules modules; floor $floor)"
    exit 1
fi
echo "cbackend: $values comparisons over $modules translated modules agree with the interpreter;"
echo "          census $census_translated translated / $census_refused refused (the negative controls); floor $floor"
