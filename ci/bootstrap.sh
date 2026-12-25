#!/usr/bin/env bash
# Put the c3c 0.8.7 bootstrap at google_drive/c3-binaries.tar.gz, the path
# the Makefile's tarball branch expects, so `make pfrontc` needs no network.
#
# Sources, in order:
#   1. the file is already there (committed cache, previous run)
#   2. a GitHub release asset named `bootstrap` in this repository
#      (one-time: gh release create bootstrap /path/to/c3-binaries.tar.gz)
#   3. the official c3lang v0.8.7 release, normalized to the c3/ layout the
#      Makefile extracts (no account, no sharing settings — the default path)
#   4. the Google Drive copy (file id below) — only works while that file is
#      shared "anyone with the link"
set -euo pipefail
cd "$(dirname "$0")/.."

DEST=google_drive/c3-binaries.tar.gz
DRIVE_FILE_ID=1gwbUXPW2Ez58SGp2HST3z9hcIhUkdPeW
C3C_URL=https://github.com/c3lang/c3c/releases/download/v0.8.7/c3-linux-static.tar.gz

mkdir -p google_drive

# `grep -c` reads the whole listing: `grep -q` under `pipefail` would race
# tar's SIGPIPE and report a good tarball as invalid.
valid() {
  [[ -f "$1" ]] || return 1
  local n
  n=$(tar tzf "$1" 2>/dev/null | grep -c 'c3/c3c$' || true)
  [[ "${n:-0}" -ge 1 ]]
}

if valid "$DEST"; then
  echo "bootstrap present: $DEST ($(stat -Lc%s "$DEST") bytes)"
  exit 0
fi
rm -f "$DEST"

# 2. repository release asset
if [[ -n "${GH_TOKEN:-}" ]] && command -v gh >/dev/null 2>&1; then
  if gh release download bootstrap -p c3-binaries.tar.gz -D google_drive \
      --repo "${GITHUB_REPOSITORY:-}" 2>/dev/null && valid "$DEST"; then
    echo "bootstrap from release asset: $DEST"
    exit 0
  fi
  rm -f "$DEST"
fi

# 3. official c3lang release, normalized to c3/{c3c,lib/std}
echo "fetching c3c 0.8.7 from $C3C_URL"
rm -rf /tmp/c3-norm
mkdir -p /tmp/c3-norm/x
if curl -fsSL "$C3C_URL" -o /tmp/c3-dl.tgz; then
  if tar -xzf /tmp/c3-dl.tgz -C /tmp/c3-norm/x 2>/dev/null; then
    bin=$(find /tmp/c3-norm/x -maxdepth 4 -type f -name c3c -perm -u+x | head -1 || true)
    std=$(find /tmp/c3-norm/x -maxdepth 5 -type d -path '*/lib/std' | head -1 || true)
    if [[ -n "$bin" && -n "$std" ]]; then
      mkdir -p /tmp/c3-norm/c3/lib
      cp "$bin" /tmp/c3-norm/c3/c3c
      cp -r "$std" /tmp/c3-norm/c3/lib/std
      tar -C /tmp/c3-norm -czf "$DEST" c3
      if valid "$DEST"; then
        echo "bootstrap from official release: $DEST"
        exit 0
      fi
    fi
    echo "official release fetched but layout not recognized (c3c=$bin std=$std)" >&2
  else
    echo "official release downloaded but extraction failed" >&2
  fi
else
  echo "official release download failed" >&2
fi
rm -f "$DEST"

# 4. Google Drive copy (requires the file to be shared with anyone who has
#    the link; Drive shows an interstitial for large files, hence the token)
echo "trying Google Drive copy $DRIVE_FILE_ID"
jar=$(mktemp)
page=$(mktemp)
trap 'rm -f "$jar" "$page"' EXIT
if curl -fsSL -c "$jar" \
    "https://drive.google.com/uc?export=download&id=${DRIVE_FILE_ID}&acknowledge_abuse=true" \
    -o "$page"; then
  tok=$(grep -oE 'confirm=[0-9A-Za-z_-]+' "$page" | head -1 || true)
  if [[ -n "$tok" ]]; then
    curl -fsSL -b "$jar" \
      "https://drive.google.com/uc?export=download&${tok}&id=${DRIVE_FILE_ID}&acknowledge_abuse=true" \
      -o "$DEST" || rm -f "$DEST"
  else
    cp "$page" "$DEST" 2>/dev/null || rm -f "$DEST"
  fi
fi
if valid "$DEST"; then
  echo "bootstrap from Google Drive: $DEST"
  exit 0
fi
rm -f "$DEST"

cat >&2 <<'EOF'
could not obtain the c3c 0.8.7 bootstrap. Fix one of:
  a) run once from a machine with gh auth:
       gh release create bootstrap /path/to/c3-binaries.tar.gz \
         -t "c3c 0.8.7 bootstrap" --notes "toolchain tarball for CI"
  b) in Google Drive, share file 1gwbUXPW2Ez58SGp2HST3z9hcIhUkdPeW with
     "anyone who has the link" (General access -> Anyone with the link)
  c) place the file manually at google_drive/c3-binaries.tar.gz (it is
     ~49 MB and stays gitignored; the Makefile also falls back to a plain
     network fetch of the official c3lang release when this file is absent)
EOF
exit 1
