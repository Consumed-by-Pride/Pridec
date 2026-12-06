#!/bin/bash
# cdiff.sh — the C target's OUTPUT is run against the exec corpus's own
# `-- EXPECT:` / `-- EXIT:` headers. The LLVM consumer has had this
# differential since low_corpus.sh; the C emitter is a separate lowering of
# the same low profile and had only shape checks. A WRONG here is a real
# disagreement between the two consumers at runtime, not a text diff.
#
# The build is ASan+UBSan with -fno-sanitize-recover=all: a sanitizer trap
# counts as WRONG even when the exit code happens to agree. Leak detection
# is off (ASAN_OPTIONS=detect_leaks=0): the runtime's pride_alloc arena
# never frees by design, so LeakSanitizer fires on every allocating program
# and says nothing the contract cares about.
#
# Usage: tests/air3/c/cdiff.sh [pfrontc]
set -u
cd "$(dirname "$0")/../../.." || exit 1
PF="${1:-./pfrontc}"
[ -x "$PF" ] || { echo "build pfrontc first"; exit 1; }

expect_of() { grep -m1 '^-- EXPECT:' "$1" | sed 's/^-- EXPECT: //'; }
exit_of()   { v=$(grep -m1 '^-- LOW-EXIT:' "$1" | sed 's/^-- LOW-EXIT: *//'); [ -z "$v" ] && v=$(grep -m1 '^-- EXIT:' "$1" | sed 's/^-- EXIT: *//'); printf '%s' "${v:-0}"; }

W=tmp/c-diff; rm -rf "$W"; mkdir -p "$W"
pass=0; wrong=0; skip=0; buildfail=0
for f in tests/exec/*.pie; do
    id=$(basename "$f" .pie)
    timeout 120 "$PF" "$f" --emit-c --quiet >/dev/null 2>&1
    rc=$?
    cfile="${f%.pie}.c"
    if [ "$rc" -ge 2 ] || [ ! -f "$cfile" ]; then skip=$((skip+1)); continue; fi
    # Some corpus members keep a TRACKED golden .c beside the .pie (the owner
    # commits the emitted C for a few exec/legacy cases). Copy to scratch and
    # restore the golden, so running the differential leaves the tree clean.
    if git ls-files --error-unmatch "$cfile" >/dev/null 2>&1; then
        cp "$cfile" "$W/$id.c"; git checkout -- "$cfile"
    else
        mv "$cfile" "$W/$id.c"
    fi
    # Programs that call the fiber/prompt runtime need compiler_rt, exactly
    # like low_corpus's rt_args: compile it once into the scratch dir.
    RT=""
    if grep -q '__pride_' "$W/$id.c"; then
        if [ ! -f "$W/rt_a.o" ]; then
            gcc -O2 -pthread -msse4.1 -fPIC -fno-strict-aliasing -w -c runtime/compiler_rt.c -o "$W/rt_a.o" \
              && gcc -O2 -pthread -msse4.1 -fPIC -w -c runtime/compiler_rt_arch.c -o "$W/rt_b.o"
        fi
        [ -f "$W/rt_a.o" ] && RT="$W/rt_a.o $W/rt_b.o -pthread"
    fi
    if ! gcc -O1 -g -fno-builtin -msse4.1 -fsanitize=address,undefined -fno-sanitize-recover=all \
            -o "$W/$id.exe" "$W/$id.c" $RT -lm 2>"$W/$id.b"; then
        buildfail=$((buildfail+1))
        printf '  %-8s %-28s %s\n' "BUILD" "$id" "$(grep -m1 -i 'error' "$W/$id.b" | cut -c1-90)"
        continue
    fi
    want=$(expect_of "$f"); wx=$(exit_of "$f")
    got=$(ASAN_OPTIONS=detect_leaks=0 timeout 20 "$W/$id.exe" 2>"$W/$id.san"; echo "rc=$?")
    grc=${got##*rc=}; got=${got%rc=*}; got=${got%$'\n'}
    if grep -qiE 'runtime error|AddressSanitizer|SEGV' "$W/$id.san"; then
        wrong=$((wrong+1))
        printf '  %-8s %-28s sanitizer: %s\n' "UB" "$id" "$(grep -m1 -iE 'runtime error|ERROR: AddressSanitizer' "$W/$id.san" | cut -c1-80)"
        continue
    fi
    wantd=$(printf '%b' "$want")
    if [ "$grc" = "$wx" ] && { [ -z "$want" ] || [ "$got" = "$wantd" ]; }; then
        pass=$((pass+1))
    else
        wrong=$((wrong+1))
        printf '  %-8s %-28s exit %s (want %s), stdout '"'"'%s'"'"' (want '"'"'%s'"'"')\n' \
            "WRONG" "$id" "$grc" "$wx" "$(printf '%s' "$got" | head -c 40)" "$(printf '%s' "$wantd" | head -c 40)"
    fi
done
rm -rf "$W"
echo "C-target differential (exec corpus): PASS=$pass WRONG=$wrong BUILD=$buildfail SKIP=$skip"
[ "$wrong" -eq 0 ] && [ "$buildfail" -eq 0 ]
