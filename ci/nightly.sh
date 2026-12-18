#!/usr/bin/env bash
# Tag the next bare x.x.x after a green main run. The tag push re-triggers
# CI (release.yml), which rebuilds, re-gates and publishes the nightly.
#
# Series rules:
#   no tags yet              -> 0.1.0
#   highest is a.b.c         -> a.b.(c+1)
#   an x.y.z already exists  -> bump again (guards two runs racing)
set -euo pipefail
cd "$(dirname "$0")/.."

git fetch --tags --force origin

bump() { # a.b.c -> a.b.(c+1)
  local IFS=.
  set -- $1
  echo "$1.$2.$(($3 + 1))"
}

next="0.1.0"
highest=$(git tag -l | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' \
  | sort -t. -k1,1n -k2,2n -k3,3n | tail -1 || true)
if [[ -n "$highest" ]]; then
  next=$(bump "$highest")
fi

for _ in 1 2 3 4 5; do
  if git ls-remote --exit-code --tags origin "refs/tags/$next" >/dev/null 2>&1; then
    next=$(bump "$next")
    continue
  fi
  if git -c user.name="github-actions[bot]" \
       -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
       tag -a "$next" -m "nightly $next (run ${GITHUB_RUN_ID:-local} at $(git rev-parse --short HEAD))" \
     && git push origin "refs/tags/$next"; then
    echo "tagged $next"
    exit 0
  fi
  # push lost a race: take the other run's tag as the new base and retry
  next=$(bump "$next")
  git fetch --tags --force origin
done

echo "could not push a fresh tag after retries" >&2
exit 1
