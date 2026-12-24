#!/usr/bin/env bash
# --emit-api contract-view gate: signatures and attributes survive, bodies
# don't, `pub` marks exports, the implicit `use prelude` and the summary
# trailer stay out of the view, and a bodyless #extern binding prints its
# linkage exactly (the C-binding contract the tokei c.pie pilot relies on).
set -u
cd "$(dirname "$0")/../.." || exit 1
BIN=${PFRONT_BIN:-./pfrontc}
[ -x "$BIN" ] || { echo "build ./pfront first"; exit 2; }

fail=0
out=$("$BIN" --emit-api tests/emitapi/api.pie 2>&1)
rc=$?
if [ $rc -ne 0 ]; then echo "emit-api: rc=$rc (want 0)"; fail=1; fi

expect() {
  if ! printf '%s\n' "$out" | grep -qE "$1"; then
    echo "emit-api: MISSING /$1/"; fail=1
  fi
}
forbid() {
  if printf '%s\n' "$out" | grep -qE "$1"; then
    echo "emit-api: FORBIDDEN /$1/"; fail=1
  fi
}

expect '^-- api api\.pie — 2 exported / 3 private — bodies omitted$'
expect '^pub fn add2 : i64 -> i64$'
expect '^fn hidden : i64 -> i64$'
expect '^pub const MAGIC : u64 = 42u64;$'
expect '^struct Handle \{$'
expect '^fn printf : \(ptr, \.\.\.\) -> i32 #extern\("printf"\) #cc\(c\)$'
forbid '^[[:space:]]+\|'      # clause bodies must not appear
forbid 'use prelude'          # the loader's implicit import is wiring, not API
forbid 'errors='              # views don't print a summary trailer

# The header-only C-binding module: exact linkage line, private by default.
c_out=$("$BIN" --emit-api examples/tokei/c.pie 2>&1)
if ! printf '%s\n' "$c_out" | grep -qF 'fn printf : (ptr, ...) -> i32 #extern("printf") #cc(c)'; then
  echo "emit-api: c.pie linkage line wrong"; fail=1
fi
if ! printf '%s\n' "$c_out" | grep -qF -- '-- api c.pie — 0 exported / 1 private'; then
  echo "emit-api: c.pie header counts wrong"; fail=1
fi

if [ $fail -eq 0 ]; then echo "emit-api: PASS"; else exit 1; fi
