#!/usr/bin/env bash
# tests/grown/setup_toolchain.sh -- restore the c3c toolchain after a sandbox reset.
#
# WHY THIS FILE EXISTS IN THIS SHAPE
# ----------------------------------
# Round 01 of the agent grid: five agents, and the reported single biggest cost was
# getting a compiler. That is not their fault. Three separate traps were in the
# repository, and this script only survived one of them:
#
#   1. The tarball it pointed at did not exist. It referenced
#      google_drive/c3-linux-static.tar.gz; the file on disk (and in Drive) is
#      google_drive/c3-binaries.tar.gz. The restore path was dead on arrival, so
#      every agent fell through to trap 2.
#   2. `make pfrontc` with no C3C= tries to DOWNLOAD c3c v0.8.4 from GitHub.
#      This sandbox has no access to release-assets.githubusercontent.com, so the
#      download fails after a TLS error and the error message points at the
#      Makefile, not at the missing toolchain.
#   3. Compiler binaries live OUTSIDE the persisted workspace (~/.cache, ~/c3lib),
#      so every sandbox reset loses them -- and the workspace is the only thing
#      that survives.
#
# The fix is that ALL of the resolution now lives in the Makefile (see the `c3c:`
# rule and the C3C_LOCAL_CANDIDATES block): a toolchain already on disk wins, the
# workspace tarball is the fallback, and the network is the last resort. This script
# is kept as the explicit, one-command entry point that the cards tell agents to run.
#
# Usage: bash tests/grown/setup_toolchain.sh
set -e
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TARBALL="$ROOT/google_drive/c3-binaries.tar.gz"

if [ ! -f "$TARBALL" ]; then
    echo "setup_toolchain: $TARBALL is missing." >&2
    echo "  It is committed in the repo; if it is absent, the checkout is incomplete." >&2
    echo "  Do NOT fall back to a network download -- this sandbox cannot reach GitHub releases." >&2
    exit 1
fi

if [ -x "$HOME/c3bin/c3c" ] && [ -d "$HOME/c3lib087/std" ]; then
    echo "c3c already installed: $HOME/c3bin/c3c ($("$HOME/c3bin/c3c" --version 2>/dev/null | head -1 | tr -s ' '))"
    exit 0
fi

echo "==> installing c3c from $TARBALL (no network needed)"
rm -rf /tmp/c3setup; mkdir -p /tmp/c3setup
tar xzf "$TARBALL" -C /tmp/c3setup
mkdir -p "$HOME/c3bin" "$HOME/c3lib087"
cp /tmp/c3setup/c3/c3c "$HOME/c3bin/c3c"
chmod +x "$HOME/c3bin/c3c"
rm -rf "$HOME/c3lib087/std"
cp -r /tmp/c3setup/c3/lib/std "$HOME/c3lib087/std"
rm -rf /tmp/c3setup
"$HOME/c3bin/c3c" --version | head -2
echo
echo "installed. Builds now need no arguments:"
echo "  make pfrontc && make airtool"
