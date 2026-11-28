#!/usr/bin/env bash
# Fail when what callers get changed since the release VERSION names, but VERSION did not.
# Without this, a change to an action or a reusable workflow ships no tag, and callers'
# Dependabot (which moves a SHA pin tag to tag) never offers it: the gap release.yml closes
# would reopen silently.
#   caller-facing = actions/** plus every workflow that has a `workflow_call:` trigger
#   no tag yet for VERSION -> ok (release.yml cuts it after ci passes)
#   only `uses:` SHA pins changed -> ok (a Dependabot bump; it ships with the next release)
# Needs the tags in the checkout (actions/checkout with fetch-depth: 0).
set -euo pipefail
cd "$(dirname "$0")/.."
ver=$(tr -d '[:space:]' <VERSION)
[[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "::error file=VERSION::VERSION is not X.Y.Z: '$ver'"
  exit 1
}
tag="v$ver"
if ! git rev-parse -q --verify "refs/tags/$tag" >/dev/null; then
  echo "$tag is not tagged yet; release.yml cuts it once ci passes on main"
  exit 0
fi
mapfile -t paths < <(echo actions; grep -lE '^[[:space:]]+workflow_call:' .github/workflows/*.yml)
# Changed lines other than a `uses: owner/repo@<40-hex sha> # comment` pin rewrite.
pin='^[+-][[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*[^[:space:]]+@[0-9a-f]{40}([[:space:]]+#.*)?$'
real=$(git diff -U0 "$tag" HEAD -- "${paths[@]}" | grep -E '^[+-]' | grep -vE '^(\+\+\+|---) ' | grep -vcE "$pin" || true)
if git diff --quiet "$tag" HEAD -- "${paths[@]}"; then
  echo "caller-facing files match $tag"
elif [ "$real" = 0 ]; then
  # Dependabot's grouped bump can't edit VERSION; callers get the new pins in the next release.
  echo "caller-facing files differ from $tag only in action pins; no VERSION bump needed"
else
  git diff --stat "$tag" HEAD -- "${paths[@]}"
  echo "::error file=VERSION::caller-facing files changed since $tag, but VERSION is still $ver. Bump it so release.yml cuts a tag callers' Dependabot can offer."
  exit 1
fi
