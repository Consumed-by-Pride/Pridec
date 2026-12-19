#!/usr/bin/env bash
# AIR 3.1 compatibility smoke test; no .pie sources or pfrontc required.
set -euo pipefail
cd "$(dirname "$0")/../.."
at=${1:-tmp/airtool}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
unset AIR_DIGEST AIR_DIGEST_V

# A module name must not become a profile switch. `low` is still an ordinary
# local name: making it globally reserved would break existing files.
cat > "$work/names.air" <<'AIR'
air 3.1 `low` nil;
def id(low : i64) : i64 = <low | %ret>;
AIR
"$at" fmt "$work/names.air" > "$work/out.air"
grep -Fx 'air 3.1 `low` nil;' "$work/out.air" || { echo 'lost module name low' >&2; exit 1; }
"$at" check "$work/out.air"

# Compare against independent texts, not just today's reader against today's
# writer. Ignore banner comments, not the version, profile or payload.
for f in tests/air/good/*.air tests/air/syntax31/*.air; do
    "$at" fmt "$f" > "$work/out.air"
    diff -u <(sed '/^\/\//d; /^$/d' "$f") <(sed '/^\/\//d; /^$/d' "$work/out.air")
    "$at" verify "$work/out.air"
    if [[ $f == tests/air/syntax31/* ]]; then "$at" verify-low "$work/out.air"; fi
    "$at" roundtrip "$work/out.air"
done

# Legacy low input must still normalize to an explicit 3.1 low header.
for f in tests/air3/good/*.air; do
    "$at" fmt "$f" > "$work/out.air"
    grep -q '^air 3\.1 low ' "$work/out.air"
    "$at" verify-low "$work/out.air"
done

reject() {
    printf '%s\n' "$1" > "$work/bad.air"
    if "$at" check "$work/bad.air" > "$work/error" 2>&1; then
        echo "unexpectedly parsed: $1" >&2; exit 1
    fi
    grep -Fq "$2" "$work/error" || { cat "$work/error" >&2; exit 1; }
}
reject 'air 3.2 Main nil;' 'unsupported AIR version'
reject 'air 3.1 Main nil; global x : i64;' 'global needs'
reject 'air 3.1 Main nil; def f() = syscall(39);' 'expected `to continuation`'
echo 'AIR 3.1 syntax: PASS'
