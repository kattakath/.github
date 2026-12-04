#!/usr/bin/env bash
# Create a fleet repository that starts in shape (kattakath/nix-config ADR-016, phase 9).
#
#   scripts/new-repo.sh OWNER/NAME "One line: what it is"
#
# Every step reuses an existing piece; this script only chains them:
#   1. `gh repo create` — PUBLIC (private repos stay out of the fleet's public config).
#   2. repo-kit's `init` app + `write-files`: flake, LICENSE, .envrc, .editorconfig,
#      devcontainer (:1), .gitignore, the shared CI caller, Dependabot. First commit, pushed
#      over SSH (it carries a workflow file; the gh token has no `workflow` scope).
#   3. scripts/apply-ruleset.sh --apply (bootstrap only) — ruleset (gate), landing settings,
#      five security settings incl. private vulnerability reporting.
#   4. A USER-owned repo gets the CI bot App key as repo secret CI_BOT_APP_PRIVATE_KEY from
#      the operator's Keychain via `secret exec` (never displayed). An org repo inherits the
#      org secret and variable.
#   5. Prints the nix-config step: the repo's repo-settings.nix entry (read from the live
#      API) and its repos.nix ruleset id. terranix owns the repo settings and, for a user
#      repo, the CI_BOT_CLIENT_ID variable; an import-only apply adopts them.
set -euo pipefail

usage() { echo "usage: $0 OWNER/NAME \"one-line description\"" >&2; exit 2; }
[ $# -eq 2 ] || usage
repo=$1 desc=$2
owner=${repo%%/*} name=${repo##*/}
if [ "$owner/$name" != "$repo" ] || [ -z "$owner" ] || [ -z "$name" ]; then usage; fi
[[ $name =~ ^[a-z0-9][a-z0-9._-]*$ ]] || { echo "error: '$name' is not kebab-case" >&2; exit 2; }
here=$(cd "$(dirname "$0")/.." && pwd)
# The CI bot App's user-repo key: its own App key (rotates apart from the org secret and the
# agenix copies). BASE64 on one line, because set-secret refuses a value with line breaks (the
# Keychain would hand it back hex-encoded): stored once with
#   base64 < key.pem | tr -d '\n' | secret set --no-export <item>      (stdin, never argv)
key_item=${CI_BOT_KEY_ITEM:-gh:github.com:ci-bot-app-key}

if gh repo view "$repo" >/dev/null 2>&1; then echo "error: $repo already exists" >&2; exit 1; fi
owner_type=$(gh api "users/$owner" --jq .type)
holder=$(git config user.name)
[ -n "$holder" ] || { echo "error: git config user.name is empty (it becomes the LICENSE holder)" >&2; exit 1; }

echo "== 1/5 create $repo (public)"
gh repo create "$repo" --public --description "$desc" --disable-wiki >/dev/null
echo "created https://github.com/$repo"

echo "== 2/5 repo-kit init + write-files, first push"
work=$(mktemp -d)
git -C "$work" init -q -b main
(cd "$work" && nix run github:ismailkattakath/repo-kit#init -- "$name" "$(date +%Y)" "$holder" "$desc")
git -C "$work" add -A
(cd "$work" && nix run .#write-files >/dev/null)
git -C "$work" add -A
(cd "$work" && nix flake check >/dev/null) || { echo "error: the new repo's flake check failed in $work" >&2; exit 1; }
git -C "$work" commit -q -m "repo: start in the fleet shape (repo-kit)"
git -C "$work" push -q "git@github.com:$repo.git" HEAD:main
echo "pushed $(git -C "$work" rev-parse --short HEAD) ($work)"

echo "== 3/5 ruleset, landing and security settings"
"$here/scripts/apply-ruleset.sh" "$repo" --apply

echo "== 4/5 CI bot secret"
if [ "$owner_type" = User ]; then
  # shellcheck disable=SC2016  # expands inside sh -c, where secret exec put the value (never argv)
  secret exec CI_BOT_APP_PRIVATE_KEY="$key_item" -- \
    sh -c 'printf %s "$CI_BOT_APP_PRIVATE_KEY" | base64 -d | gh secret set CI_BOT_APP_PRIVATE_KEY -R "$1"' _ "$repo"
  echo "set repo secret CI_BOT_APP_PRIVATE_KEY (from Keychain item $key_item)"
else
  echo "org repo: inherits the $owner org secret and variable"
fi

echo "== 5/5 nix-config: add these, then github-plan (imports only) and github-apply"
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
