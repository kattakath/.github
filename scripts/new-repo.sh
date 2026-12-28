#!/usr/bin/env bash
# Create a fleet repository that starts in shape (kattakath/nix-config ADR-016, phase 9).
#
#   scripts/new-repo.sh OWNER/NAME "One line: what it is"
#
# Every step reuses an existing piece; this script only chains them:
#   1. Build and check the first tree in a temp dir: repo-kit's `init` app + `write-files`
#      (flake, LICENSE, .envrc, .editorconfig, devcontainer (:1), .gitignore, the shared CI
#      caller, Dependabot), then `nix flake check`. Nothing exists on GitHub yet.
#   2. `gh repo create` — PUBLIC (private repos stay out of the fleet's public config) — and
#      the first push over SSH (it carries a workflow file; the gh token has no `workflow`
#      scope).
#   3. scripts/apply-ruleset.sh --apply (bootstrap only) — ruleset (gate), landing settings,
#      five security settings incl. private vulnerability reporting.
#   4. Prints the nix-config step: the repo's repo-settings.nix entry (read from the live
#      API) and its repos.nix ruleset id. terranix owns the repo settings and, for a user
#      repo, the CI_BOT_CLIENT_ID variable; an import-only apply adopts them. For a user
#      repo the same github-apply also sets the CI bot App key secret CI_BOT_APP_PRIVATE_KEY
#      from the Keychain (nix-config's ciBotKeyStep, which also re-sets it on a rotation).
#      An org repo inherits the org secret and variable.
#
# CHECK FIRST, THEN CREATE: every check (arguments, the LICENSE holder, the built tree's flake
# check) runs before the first write to GitHub, so a failed check leaves nothing public.
# RE-RUNNABLE: each step skips what is already done, so after a failure (network, a push) the
# same command resumes instead of stopping at "already exists":
#   - exists, PUBLIC, no branch        -> skip the create, push the first commit;
#   - exists with a branch             -> skip steps 1-2 (never overwrite a pushed tree);
#   - already has its ruleset          -> step 3's exit 3 means done, go on to step 4;
#   - exists but is not PUBLIC         -> refuse (exit 1): not a fleet repo.
# NOT SOMEONE ELSE'S REPO: a pushed repo is bootstrapped only when its default-branch tip is
# this script's own first commit (FIRST_COMMIT). Any other pushed repo (a mistyped name, a repo
# made by hand) must already have its ruleset (apply-ruleset's dry run exits 3), or the run
# refuses before any write.
# Rejected: deleting the repo when a later step fails — a destructive call inside a script
# that may run unattended, and it would throw away a push that did land.
set -euo pipefail

usage() { echo "usage: $0 OWNER/NAME \"one-line description\"" >&2; exit 2; }
[ $# -eq 2 ] || usage
repo=$1 desc=$2
owner=${repo%%/*} name=${repo##*/}
if [ "$owner/$name" != "$repo" ] || [ -z "$owner" ] || [ -z "$name" ]; then usage; fi
[[ $name =~ ^[a-z0-9][a-z0-9._-]*$ ]] || { echo "error: '$name' is not kebab-case" >&2; exit 2; }
here=$(cd "$(dirname "$0")/.." && pwd)
FIRST_COMMIT="repo: start in the fleet shape (repo-kit)"

# Where the repo stands: absent, empty (created, nothing pushed) or pushed. Each lookup is its
# own assignment, so a failed call stops the run under set -e instead of reading as "pushed".
state=absent ours=true
if visibility=$(gh repo view "$repo" --json visibility --jq .visibility 2>/dev/null); then
  [ "$visibility" = PUBLIC ] || { echo "error: $repo exists and is $visibility; a fleet repo is PUBLIC" >&2; exit 1; }
  branches=$(gh api "repos/$repo/branches" --jq length)
  if [ "$branches" = 0 ]; then state=empty; else
    state=pushed
    tip=$(gh api "repos/$repo/commits/HEAD" --jq '.commit.message | split("\n")[0]')
    [ "$tip" = "$FIRST_COMMIT" ] || ours=false
  fi
fi
echo "$repo: $state"

if [ "$state" != pushed ]; then
  holder=$(git config user.name || true)
  [ -n "$holder" ] || { echo "error: git config user.name is empty (it becomes the LICENSE holder)" >&2; exit 1; }

  echo "== 1/4 repo-kit init + write-files + flake check (local; nothing created yet)"
  work=$(mktemp -d)
  git -C "$work" init -q -b main
  (cd "$work" && nix run github:ismailkattakath/repo-kit#init -- "$name" "$(date +%Y)" "$holder" "$desc")
  git -C "$work" add -A
  (cd "$work" && nix run .#write-files >/dev/null)
  git -C "$work" add -A
  (cd "$work" && nix flake check >/dev/null) || { echo "error: the new repo's flake check failed in $work; nothing was created" >&2; exit 1; }
  git -C "$work" commit -q -m "$FIRST_COMMIT"

  echo "== 2/4 create $repo (public) and push"
  if [ "$state" = absent ]; then
    gh repo create "$repo" --public --description "$desc" --disable-wiki >/dev/null
    echo "created https://github.com/$repo"
  else
    echo "exists with no branch: skipping the create"
  fi
  git -C "$work" push -q "git@github.com:$repo.git" HEAD:main
  echo "pushed $(git -C "$work" rev-parse --short HEAD) ($work)"
else
  echo "== 1-2/4 skipped: $repo already has a pushed branch"
fi

echo "== 3/4 ruleset, landing and security settings"
rc=0
if $ours; then
  "$here/scripts/apply-ruleset.sh" "$repo" --apply || rc=$?
else
  # Not started by this script: only an already-bootstrapped repo may go on (dry run, no write).
  "$here/scripts/apply-ruleset.sh" "$repo" >/dev/null || rc=$?
  if [ "$rc" = 0 ]; then
    echo "error: $repo exists, its tip is not \"$FIRST_COMMIT\", and it has no ruleset;" \
      "refusing to bootstrap a repo this script did not start (run apply-ruleset.sh by hand if meant)" >&2
    exit 1
  fi
fi
case $rc in
  0) ;;
  3) echo "already bootstrapped: its default branch has a ruleset" ;;
  *) exit "$rc" ;;
esac

echo "== 4/4 nix-config: add these, then github-plan and github-apply"
ruleset_id=$(gh api "repos/$repo/rulesets" --jq '.[] | select(.target == "branch") | .id' | head -1)
echo "-- infra/github/repos.nix, under $owner:"
echo "    \"$name\".main = $ruleset_id;"
echo "-- infra/github/repo-settings.nix, under $owner:"
# shellcheck disable=SC2016  # $k is a jq variable, not a shell one
gh api "repos/$repo" --jq '
  def nix: if type == "string" then @json elif type == "array" then "[ " + (map(@json) | join(" ")) + " ]" else tostring end;
  "    \(.name | @json) = {",
  (["allow_auto_merge","allow_forking","allow_merge_commit","allow_rebase_merge","allow_squash_merge",
    "allow_update_branch","default_branch","delete_branch_on_merge","description","has_discussions",
    "has_issues","has_projects","has_wiki","homepage","is_template","merge_commit_message",
    "merge_commit_title","squash_merge_commit_message","squash_merge_commit_title","topics",
    "visibility","web_commit_signoff_required"][] as $k
   # NOT `.[$k] // x`: jq'"'"'s // also replaces false, which would print every false setting as null.
   | (.[$k]) as $v
   | "      \(if $k == "homepage" then "homepage_url" else $k end) = \(if $v == null and $k == "homepage" then "" else $v end | nix);"),
  "    };"'
echo "done: $repo is in shape on GitHub; land the nix-config entries above to manage its settings."
