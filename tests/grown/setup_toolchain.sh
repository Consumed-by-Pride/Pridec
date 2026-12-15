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
#
# NOTE ON PERSISTENCE: the tarball lives in google_drive/, which .gitignore excludes.
# It therefore does not travel with a clone, a worktree or another agent's sandbox.
# This script searches for it and falls back to npm; see the comment below.
set -e
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
TARBALL="$ROOT/google_drive/c3-binaries.tar.gz"

# The tarball is NOT tracked by git. `google_drive/` is in .gitignore (line 66), so
# a fresh clone, a worktree or another agent's sandbox has no `google_drive/` at all
# and this script cannot help. That was discovered the hard way: agent 009 built the
# whole interpreter against npm c3c 0.6.2 through a shim because this path did not
# exist for them. Try, in order:
#
#   1. the workspace copy            google_drive/c3-binaries.tar.gz
#   2. a sibling checkout's copy     ../../*/google_drive/c3-binaries.tar.gz
#   3. any tarball already in ~      ~/c3-binaries.tar.gz, /tmp/c3-binaries.tar.gz
#   4. npm @c3-lang/c3c              (works offline if the npm cache has it)
#
# Step 4 is what makes this recoverable in a bare sandbox; it is slower and older
# (0.6.2) but it can build the tree.
FOUND=""
for cand in "$TARBALL" "$HOME/c3-binaries.tar.gz" "/tmp/c3-binaries.tar.gz" \
            $(ls -1 "$ROOT"/../*/google_drive/c3-binaries.tar.gz 2>/dev/null); do
    [ -f "$cand" ] && { FOUND="$cand"; break; }
done

if [ -z "$FOUND" ]; then
    echo "setup_toolchain: no c3 tarball found." >&2
    echo "  NOT tracked by git (.gitignore:66 excludes google_drive/), so this is" >&2
    echo "  expected on a fresh clone. Tried:" >&2
    echo "    $TARBALL" >&2
    echo "    $HOME/c3-binaries.tar.gz  /tmp/c3-binaries.tar.gz  ../*/google_drive/" >&2
    echo "  Falling back to npm @c3-lang/c3c (0.6.2)..." >&2
    if command -v npm >/dev/null 2>&1; then
        rm -rf /tmp/c3npm && mkdir -p /tmp/c3npm
        if (cd /tmp/c3npm && npm pack @c3-lang/c3c >/dev/null 2>&1); then
            tar xzf /tmp/c3npm/*.tgz -C /tmp/c3npm
            C3BIN=$(find /tmp/c3npm -name c3c -type f 2>/dev/null | head -1)
            if [ -n "$C3BIN" ]; then
                mkdir -p "$HOME/c3bin"; cp "$C3BIN" "$HOME/c3bin/c3c"; chmod +x "$HOME/c3bin/c3c"
                STDD=$(find /tmp/c3npm -path '*/lib/std' -type d 2>/dev/null | head -1)
                [ -n "$STDD" ] && { mkdir -p "$HOME/c3lib087"; rm -rf "$HOME/c3lib087/std"; cp -r "$STDD" "$HOME/c3lib087/std"; }
                echo "installed npm c3c ($("$HOME/c3bin/c3c" --version 2>/dev/null | head -1))."
                echo "This is 0.6.2, not the 0.8.7 the tree targets: 'make pfrontc' may need"
                echo "the shim in scripts/ for a couple of syntax differences. Report it."
                exit 0
            fi
        fi
    fi
    echo "  npm fallback failed too. Ask the owner to drop c3-binaries.tar.gz into" >&2
    echo "  $ROOT/google_drive/ (it is 49 MB and cannot be committed)." >&2
    exit 1
fi
TARBALL="$FOUND"
echo "setup_toolchain: using $TARBALL"
if [ "$TARBALL" != "$ROOT/google_drive/c3-binaries.tar.gz" ]; then
    cp "$TARBALL" "$ROOT/google_drive/c3-binaries.tar.gz" 2>/dev/null && \
        echo "  copied it into the workspace so 'make pfrontc' finds it too"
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
