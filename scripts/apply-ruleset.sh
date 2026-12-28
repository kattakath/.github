#!/usr/bin/env bash
# BOOTSTRAP a new repo: create its FIRST default-branch ruleset from rulesets/main.json (plus
# merge-queue.json when the repo can have a queue), set the landing settings, and turn on the
# five security settings on a public repo.
#
#   scripts/apply-ruleset.sh OWNER/REPO            # dry run: print what it would create
#   scripts/apply-ruleset.sh OWNER/REPO --apply    # write it
#
# CREATE ONLY. Once a repo has its ruleset, kattakath/nix-config's terranix github stack
# (infra/github) is the ONE writer of that ruleset, the landing settings and QUEUE_ENABLED:
# list the repo in repos.nix and repo-settings.nix (new-repo.sh step 4 prints both entries),
# then `nix run .#github-plan` (imports only) and `.#github-apply`. Two writers of one ruleset
# is a second source of truth. So this script REFUSES (exit 3) any repo whose default branch
# already has a ruleset, which covers every repo in repos.nix (an entry is added only after
# this script created its ruleset), and points at the stack instead.
#
# The five security settings follow the same handoff (nix-config ADR-016 § 5, operator
# decision 2026-12-04): this script turns them on ONCE, at creation, so a new public repo is
# protected before its nix-config entry exists; from import on, the stack is their one owner
# (infra/github/stack.nix § SECURITY SETTINGS: security_and_analysis, the vulnerability-alert
# and Dependabot resources, and github-apply's pvrStep). Change them there, never here.
#
# Tier is DERIVED, never passed: GitHub offers a merge queue only on a public repo owned by an
# organization ("available in any public repository owned by an organization", docs). So:
#   Tier A (org + public)  -> ruleset + merge_queue rule, then vars.QUEUE_ENABLED=true
#   Tier B (anything else) -> ruleset only, vars.QUEUE_ENABLED removed
# ORDER MATTERS on Tier A: the queue rule must exist BEFORE QUEUE_ENABLED, or own-branch PRs
# skip the heavy suite with nothing left to run it. The stack declares the same order.
set -euo pipefail

repo=${1:?usage: apply-ruleset.sh OWNER/REPO [--apply]}
apply=false
for arg in "${@:2}"; do
  case "$arg" in
    --apply) apply=true ;;
    *) echo "unknown argument: $arg" >&2; exit 64 ;;
  esac
done
here=$(cd "$(dirname "$0")/.." && pwd)

meta=$(gh api "repos/$repo" --jq '{owner: .owner.type, visibility, default: .default_branch}')
owner_type=$(jq -r .owner <<<"$meta")
visibility=$(jq -r .visibility <<<"$meta")
default=$(jq -r .default <<<"$meta")
if [ "$owner_type" = Organization ] && [ "$visibility" = public ]; then tier=A; else tier=B; fi
echo "$repo: owner=$owner_type visibility=$visibility default=$default -> tier $tier"

# Any ruleset that targets the default branch, matched by what it TARGETS, not by name (repos
# use main, protect-main, "main protection"), means the repo is past bootstrap.
ids=$(gh api "repos/$repo/rulesets?includes_parents=false" --paginate --jq '.[] | select(.target == "branch") | .id')
match=()
for id in $ids; do
  inc=$(gh api "repos/$repo/rulesets/$id" --jq '.conditions.ref_name.include // [] | join(" ")')
  case " $inc " in
    *" ~DEFAULT_BRANCH "* | *" refs/heads/$default "* | *" ~ALL "*) match+=("$id") ;;
  esac
done
if [ "${#match[@]}" -gt 0 ]; then
  cat >&2 <<MSG
error: $repo already has a ruleset on $default (${match[*]}), so it is past bootstrap.
This script only creates. Change the ruleset, the landing settings and QUEUE_ENABLED in
kattakath/nix-config: infra/github/repos.nix (ruleset id) and repo-settings.nix, then
\`nix run .#github-plan\` and \`nix run .#github-apply\`.
MSG
  exit 3
fi

if [ "$tier" = A ]; then
  desired=$(jq --slurpfile q "$here/rulesets/merge-queue.json" '.rules += $q' "$here/rulesets/main.json")
else
  desired=$(jq . "$here/rulesets/main.json")
fi
echo "no ruleset targets $default; will create:"
jq -S . <<<"$desired"

if ! $apply; then echo "dry run: nothing changed (re-run with --apply)"; exit 0; fi

gh api -X PATCH "repos/$repo" -F allow_auto_merge=true -F allow_squash_merge=true \
  -F delete_branch_on_merge=true --jq '"settings: auto_merge=\(.allow_auto_merge) squash=\(.allow_squash_merge) delete_branch=\(.delete_branch_on_merge)"'
# Security settings, PUBLIC repos only: secret scanning and push protection are free there
# and refused on a private repo without a paid plan (2026-11-18: 5 of 16 had scanning off).
if [ "$visibility" = public ]; then
  gh api -X PATCH "repos/$repo" --input - \
    --jq '"security: secret_scanning=\(.security_and_analysis.secret_scanning.status) push_protection=\(.security_and_analysis.secret_scanning_push_protection.status)"' \
    <<<'{"security_and_analysis":{"secret_scanning":{"status":"enabled"},"secret_scanning_push_protection":{"status":"enabled"}}}'
  # Each write on its own line, never `write && echo`: set -e ignores a failure on the left
  # of `&&`, so that form reported success for a failed PUT (tests/apply-ruleset-cases.sh).
  gh api -X PUT "repos/$repo/vulnerability-alerts" >/dev/null
  echo "security: vulnerability alerts on"
  gh api -X PUT "repos/$repo/automated-security-fixes" >/dev/null
  echo "security: Dependabot security updates on"
  # The owner-default SECURITY.md (<owner>/.github) routes reports to the Security tab's
  # "Report a vulnerability", which exists only with private vulnerability reporting on. An org
  # repo also gets it from the org's default security configuration; a user repo has no default.
  gh api -X PUT "repos/$repo/private-vulnerability-reporting" >/dev/null
  echo "security: private vulnerability reporting on"
else
  echo "security: skipped ($visibility repo)"
fi
gh api -X POST "repos/$repo/rulesets" --input - <<<"$desired" --jq '"created ruleset \(.id): \([.rules[].type] | join(","))"'
if [ "$tier" = A ]; then
  gh variable set QUEUE_ENABLED -R "$repo" --body true
  echo "set QUEUE_ENABLED=true"
else
  if gh variable delete QUEUE_ENABLED -R "$repo" 2>/dev/null; then echo "removed QUEUE_ENABLED"; fi
fi
echo "bootstrapped. Next: add $repo to kattakath/nix-config infra/github (repos.nix, repo-settings.nix), then github-plan and github-apply."
