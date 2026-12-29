#!/usr/bin/env bash
# Move scripts/new-repo.sh's REPO_ENTRY_REV pin (nix-config's github-repo-entry app) when,
# and only when, nix-config's entry schema changed since the pin, and only to a SHA whose
# nix-ci passed. Run by .github/workflows/bump-repo-entry-rev.yml; read-only on GitHub.
#
#   scripts/repo-entry-rev.sh     # edits new-repo.sh in place when a bump is due
#
# The rule, in order:
#   1. SCHEMA CHANGED? For each schema file (SCHEMA_PATHS), take the newest main commit that
#      touched it. It counts only if it is NEWER than the pin (compare pin...it = "ahead", or
#      "diverged": the pin is not on main).
#   2. A GREEN SHA THAT CONTAINS IT: the newest push run of nix-ci.yml on main that ended
#      `success`. Every changed commit must be in it (compare commit...green = "ahead" or
#      "identical"); if not, wait for the next run (no bump today).
#   3. Rewrite REPO_ENTRY_REV to that green SHA.
# It prints one line saying what it decided, and writes `rev` and `reason` to $GITHUB_OUTPUT
# when that is set (`rev` is empty when nothing moves). Exit 0 either way; non-zero only when
# a lookup fails or the pin cannot be read.
set -euo pipefail
SRC=${SRC:-kattakath/nix-config}
FILE=${FILE:-scripts/new-repo.sh}
SCHEMA_PATHS=${SCHEMA_PATHS:-"packages/github-repo-entry.nix infra/github/repo-settings.nix"}
WORKFLOW=${WORKFLOW:-nix-ci.yml}

out() { # out <rev> <reason>
  echo "repo-entry-rev: $2"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    { echo "rev=$1"; echo "reason=$2"; } >>"$GITHUB_OUTPUT"
  fi
}
status() { gh api "repos/$SRC/compare/$1...$2" --jq .status; } # status <base> <head>

pin=$(sed -n 's/^REPO_ENTRY_REV=\([0-9a-f]\{40\}\)\( .*\)\{0,1\}$/\1/p' "$FILE")
[ -n "$pin" ] || { echo "error: no 40-hex REPO_ENTRY_REV= line in $FILE" >&2; exit 1; }

changed=()
for p in $SCHEMA_PATHS; do
  last=$(gh api "repos/$SRC/commits?sha=main&path=$p&per_page=1" --jq '.[0].sha // ""')
  [ -n "$last" ] || { echo "error: no main commit touches $p in $SRC" >&2; exit 1; }
  case $(status "$pin" "$last") in
    ahead | diverged) changed+=("$last") ;;
    identical | behind) ;;
    *) echo "error: unexpected compare status for $pin...$last" >&2; exit 1 ;;
  esac
done
if [ "${#changed[@]}" = 0 ]; then
  out "" "no change: the schema files are unchanged since ${pin:0:12}"
  exit 0
fi

green=$(gh api "repos/$SRC/actions/workflows/$WORKFLOW/runs?branch=main&event=push&status=success&per_page=1" \
  --jq '.workflow_runs[0].head_sha // ""')
[ -n "$green" ] || { out "" "waiting: no green $WORKFLOW push run on $SRC main"; exit 0; }
for c in "${changed[@]}"; do
  case $(status "$c" "$green") in
    ahead | identical) ;;
    *) out "" "waiting: the newest green main SHA ${green:0:12} does not contain schema change ${c:0:12} yet"; exit 0 ;;
  esac
done

sed -i.bak "s/^REPO_ENTRY_REV=$pin/REPO_ENTRY_REV=$green/" "$FILE" && rm -f "$FILE.bak"
grep -q "^REPO_ENTRY_REV=$green" "$FILE" || { echo "error: the rewrite of $FILE did not take" >&2; exit 1; }
short=$(for c in "${changed[@]}"; do printf '%s ' "${c:0:12}"; done)
out "$green" "bump: ${pin:0:12} -> ${green:0:12} (schema changed in ${short% }; nix-ci green)"
