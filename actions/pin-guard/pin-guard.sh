#!/usr/bin/env bash
# pin-guard: may this PR be auto-armed, or does it bump a THIRD-PARTY pin, which a human
# must merge? (Canon, global CLAUDE.md § Motto "look first": a third-party pin is "bumped by
# PR — one a human merges, never auto-armed".) Incident: free-rag #7, a create-pull-request
# pin bump opened under the operator's account, merged itself through auto-merge.yml.
#
#   env: GH_REPO=owner/name PR_NUMBER=n GH_TOKEN=... [FLEET_OWNERS="kattakath ismailkattakath"]
#
# A PR is REFUSED when its diff
#   - adds or removes a `uses: <owner>/<repo>...@<ref>` line whose owner is not a fleet owner
#     (`docker://...` counts as third-party; `./local` paths are the repo's own), or
#   - changes or adds a flake.lock node whose locked source is not owned by a fleet owner
#     (owner from `locked.owner`, else from a github.com/<owner>/ URL; unknown = third-party),
#     comparing the PR head's lock with the merge base's.
# Comment lines (`# uses: ...`) never count. FAIL CLOSED: a diff or lock that cannot be read
# refuses too. Prints one line per reason, writes allowed=true|false and reason= to
# $GITHUB_OUTPUT when set, and exits 0 either way (refusing to arm is not a red build);
# non-zero only on bad input. DISARM=true: a refusal also turns auto-merge off and takes the
# PR out of the merge queue, and the job goes red if that fails.
set -euo pipefail
: "${GH_REPO:?GH_REPO is required (owner/name)}" "${PR_NUMBER:?PR_NUMBER is required}"
[[ $PR_NUMBER =~ ^[0-9]+$ ]] || { echo "::error::PR_NUMBER '$PR_NUMBER' is not a number" >&2; exit 64; }
fleet=" ${FLEET_OWNERS:-kattakath ismailkattakath} "
fleet=$(tr '[:upper:]' '[:lower:]' <<<"$fleet")
is_fleet() { case "$fleet" in *" $(tr '[:upper:]' '[:lower:]' <<<"$1") "*) return 0 ;; esac; return 1; }

reasons=()
# vetted_clean: VET_BOT_ID set (opt-in; pr-steward.yml passes the CI App's bot id) and that
# bot's pin-vet comment says `clean` for the PR's CURRENT head sha (scripts/pin-vet.sh). A
# comment by anyone else, or for an older head, counts for nothing.
vetted_clean() {
  [[ ${VET_BOT_ID:-} =~ ^[1-9][0-9]*$ ]] || return 1
  local q h
  # shellcheck disable=SC2016 # GraphQL and jq variables
  q='query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){headRefOid comments(last:50){nodes{author{... on Bot{databaseId} ... on User{databaseId}} body}}}}}'
  h=$(gh api graphql -f query="$q" -F o="${GH_REPO%%/*}" -F r="${GH_REPO#*/}" -F n="$PR_NUMBER" |
    jq -r --argjson bot "$VET_BOT_ID" '.data.repository.pullRequest | .headRefOid as $h | [.comments.nodes[] | select(.author.databaseId == $bot) | .body
      | capture("^<!-- pin-vet head=(?<h>[0-9a-f]{40}) verdict=(?<v>clean|hold) -->") | select(.h == $h) | .v] | last // ""') || return 1
  [ "$h" = clean ]
}
decide() {
  local allowed=true reason="no third-party pin changes" vetted=false
  if [ "${#reasons[@]}" -gt 0 ]; then
    allowed=false
    reason=$(printf '%s; ' "${reasons[@]}")
    reason=${reason%; }
    # A fail-closed reason (unreadable diff or lock) is never lifted by a vet.
    if ! grep -qF '(fail closed)' <<<"$reason" && vetted_clean; then
      allowed=true vetted=true
      echo "pin-guard: #$PR_NUMBER may be armed: its third-party pins were vetted CLEAN at this head ($reason)"
    else
      for r in "${reasons[@]}"; do echo "::notice::pin-guard: not arming #$PR_NUMBER: $r"; done
      echo "pin-guard: #$PR_NUMBER bumps a third-party pin, so it is held until pin-vet says CLEAN for its head"
    fi
  else
    echo "pin-guard: #$PR_NUMBER may be armed ($reason)"
  fi
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    { echo "allowed=$allowed"; echo "reason=$reason"; echo "vetted=$vetted"; } >>"$GITHUB_OUTPUT"
  fi
  if [ "$allowed" = false ] && [ "${DISARM:-false}" = true ]; then disarm; fi
  exit 0
}

# disarm: a refused PR armed EARLIER (by a push before the pin was added) stays armed, because
# GitHub drops auto-merge only on a push by someone WITHOUT write access (GitHub docs,
# "Automatically merging a pull request"). So a refusal turns auto-merge off and takes the PR
# out of the merge queue. If that fails, the job goes red: a refused PR still armed is an alarm.
disarm() {
  local q state id armed queued
  # shellcheck disable=SC2016 # GraphQL variables
  q='query($o:String!,$r:String!,$n:Int!){repository(owner:$o,name:$r){pullRequest(number:$n){id autoMergeRequest{enabledAt} mergeQueueEntry{id}}}}'
  if ! state=$(gh api graphql -f query="$q" -F o="${GH_REPO%%/*}" -F r="${GH_REPO#*/}" -F n="$PR_NUMBER" \
    --jq '.data.repository.pullRequest | [.id, (.autoMergeRequest != null), (.mergeQueueEntry != null)] | map(tostring) | join(" ")'); then
    echo "::error::pin-guard: could not read #$PR_NUMBER's auto-merge state, so it may still be armed"
    exit 1
  fi
  read -r id armed queued <<<"$state"
  if [ -z "$id" ] || [ "$id" = null ]; then
    echo "::error::pin-guard: #$PR_NUMBER was not found, so its auto-merge state is unknown"
    exit 1
  fi
  if [ "$armed" = true ]; then
    gh pr merge "$PR_NUMBER" --repo "$GH_REPO" --disable-auto ||
      { echo "::error::pin-guard: #$PR_NUMBER is still armed: disabling auto-merge failed"; exit 1; }
    echo "pin-guard: disarmed #$PR_NUMBER (auto-merge was on)"
  fi
  if [ "$queued" = true ]; then
    # shellcheck disable=SC2016 # GraphQL variables
    gh api graphql -f query='mutation($id:ID!){dequeuePullRequest(input:{id:$id}){clientMutationId}}' -f id="$id" >/dev/null ||
      { echo "::error::pin-guard: #$PR_NUMBER is still in the merge queue: dequeue failed"; exit 1; }
    echo "pin-guard: took #$PR_NUMBER out of the merge queue"
  fi
}

# 1. `uses:` refs on changed (+/-) lines, comments excluded.
if ! diff=$(gh pr diff "$PR_NUMBER" --repo "$GH_REPO"); then
  reasons+=("its diff could not be read (fail closed)")
  decide
fi
while IFS= read -r ref; do
  [ -n "$ref" ] || continue
  case "$ref" in
    ./* | ../*) continue ;;
    docker://*) reasons+=("uses: $ref (a container image)"); continue ;;
  esac
  owner=${ref%%/*}
  is_fleet "$owner" || reasons+=("uses: $ref (owner $owner)")
done < <(sed -nE "s/^[+-][[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*[\"']?([^\"'[:space:]#]+).*/\2/p" <<<"$diff" | sort -u)

# 2. flake.lock nodes, head vs merge base. Each lock the diff touches comes from its
# `diff --git` header, so a lock with no text diff (marked binary or -diff in .gitattributes:
# "Binary files differ") is still seen, and is refused below.
locks=$(sed -nE -e '/^diff --git a\/.* b\/.*$/!d' -e 'h;s#^diff --git a/(.*) b/.*$#\1#p;g;s#^diff --git a/.* b/(.*)$#\1#p' <<<"$diff" |
  grep -E '(^|/)flake\.lock$' | sort -u || true)
if [ -n "$locks" ]; then
  if ! shas=$(gh pr view "$PR_NUMBER" --repo "$GH_REPO" --json baseRefOid,headRefOid --jq '.baseRefOid + " " + .headRefOid') ||
    ! base=$(gh api "repos/$GH_REPO/compare/${shas%% *}...${shas##* }" --jq .merge_base_commit.sha); then
    reasons+=("its flake.lock base could not be read (fail closed)")
    decide
  fi
  head=${shas##* }
  # lock_at <path> <sha> <side>: the file at that sha. The diff says whether it exists on that
  # side (`--- /dev/null`: added, `+++ /dev/null`: deleted), so a failed read is never taken
  # for "absent": it fails the comparison, and the PR is refused.
  lock_at() {
    if [ "$3" = new ] && ! grep -qxF -- "+++ b/$1" <<<"$diff"; then echo '{}'; return 0; fi
    if [ "$3" = old ] && ! grep -qxF -- "--- a/$1" <<<"$diff"; then echo '{}'; return 0; fi
    gh api "repos/$GH_REPO/contents/$1?ref=$2" -H "Accept: application/vnd.github.raw"
  }
  # shellcheck disable=SC2016 # jq program
  # The owner of a `github` node; else the owner in a URL whose HOST is github.com; else that
  # URL's host (never a fleet owner, so it refuses); else "?". A gitlab or sourcehut `owner`
  # is another forge's namespace, so it is never trusted as a fleet owner.
  owners='def owner: (if .locked.type == "github" then .locked.owner else null end
      // ((.locked.url // "") | capture("^[a-z+]+://([^/@]+@)?github\\.com[/:](?<o>[^/]+)/").o?)
      // ((.locked.url // "") | capture("^[a-z+]+://([^/@]+@)?(?<h>[^/:]+)").h?)
      // "?");
    ($old[0].nodes // {}) as $o
    | (.nodes // {}) | to_entries[]
    | select(.key != "root" and .value.locked != null)
    | select(($o[.key].locked // null) != .value.locked)
    | "\(.key) \(.value | owner)"'
  for f in $locks; do
    if ! grep -qxF -e "+++ b/$f" -e "--- a/$f" <<<"$diff"; then
      reasons+=("$f has no text diff (fail closed)")
      continue
    fi
    if ! new=$(lock_at "$f" "$head" new) || ! old=$(lock_at "$f" "$base" old) ||
      ! changed=$(jq -r --argjson old "[$old]" "$owners" <<<"$new"); then
      reasons+=("$f could not be compared (fail closed)")
      continue
    fi
    while read -r node owner; do
      [ -n "$node" ] || continue
      is_fleet "$owner" || reasons+=("$f input $node (owner $owner)")
    done <<<"$changed"
  done
fi
decide
