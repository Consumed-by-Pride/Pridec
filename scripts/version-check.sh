#!/usr/bin/env bash
# The version is written down in more than one language, so it is checked.
#
#   VERSION                        canonical, read by AIR/Makefile, pieparser,
#                                  pride-run and the release workflow
#   pfront/pfront_main.c3          PRIDE_VERSION, what pfrontc prints
#   air4 / aireval                 stamped from VERSION at build time (no copy)
#
# Any disagreement fails. This runs in `make test` and in the release workflow,
# so a bump that misses a copy fails a gate instead of shipping two banners.
set -uo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root" || exit 2

fail=0
note() { printf 'version-check: %s\n' "$*"; fail=1; }

[ -s VERSION ] || { note "VERSION is missing or empty"; exit 1; }
want=$(tr -d '[:space:]' < VERSION)

case "$want" in
  [0-9]*.[0-9]*.[0-9]*) ;;
  *) note "VERSION '$want' is not a semver triple" ;;
esac

have=$(grep -oE 'const String PRIDE_VERSION = "[^"]*"' pfront/pfront_main.c3 |
       head -1 | sed -E 's/.*"([^"]*)"/\1/')
[ -n "$have" ] || note "pfront/pfront_main.c3 has no PRIDE_VERSION constant"
[ "$have" = "$want" ] || note "pfront says '$have', VERSION says '$want'"

# The launchers read VERSION at run time; a hardcoded fallback would drift.
if grep -nE 'PRIDE_VERSION|0\.0\.1-alpha' pieparser | grep -v 'cat "\$root/VERSION' >/dev/null; then
  note "pieparser hardcodes a version; it must read VERSION"
fi

# A built front end must report the number it was stamped with. Skip when the
# binary is absent: this gate runs on a clean checkout too.
if [ -x ./pfrontc ]; then
  printed=$(./pfrontc --version 2>/dev/null | head -1 | awk '{print $NF}')
  [ "$printed" = "$want" ] || note "pfrontc --version prints '$printed', VERSION says '$want'"
fi
if [ -x ./AIR/build/air4 ]; then
  printed=$(./AIR/build/air4 --version 2>/dev/null | head -1 | awk '{print $NF}')
  [ "$printed" = "$want" ] || note "air4 --version prints '$printed', VERSION says '$want' (rebuild AIR)"
fi
if [ -x ./AIR/build/aireval ]; then
  printed=$(./AIR/build/aireval --version 2>/dev/null | head -1 | awk '{print $NF}')
  [ "$printed" = "$want" ] || note "aireval --version prints '$printed', VERSION says '$want' (rebuild AIR)"
fi

if [ "$fail" = 0 ]; then
  printf 'version-check: PASS — every copy says %s\n' "$want"
fi
exit "$fail"
