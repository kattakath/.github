#!/usr/bin/env bash
# The PR steward's plan (.github/workflows/pr-steward.yml): read every open PR across the
# fleet, then say which to ARM and what each repo's issue must REPORT. Read-only: it only
# queries GitHub; the workflow's later jobs arm (pin-guard + the shared `land` block) and
# report (issue-keeper.sh). Stubbed-gh cases: tests/pr-steward-cases.sh.
#
#   arm    : author's numeric id in ALLOWED_IDS, head in the same repo (never a fork), not a
#            draft. A red PR is armed too: auto-merge then waits, and merges once it is fixed.
#   red    : a same-repo PR whose check rollup is FAILURE or ERROR, with the failing checks
#            named, so the repo's project session fixes it.
#   stuck  : any other PR open longer than STUCK_HOURS (a fork, a draft, another author, a
#            pin pin-guard holds, an armed PR that never merged).
#   a repo whose PRs cannot be read is reported as such; it never silently counts as ok.
#
# Env: FLEET_FILE (fleet-repos.txt; lines github.com/<owner>/<repo>, # comments), OWNERS
#      (space-separated owners a fleet line may name), ALLOWED_IDS (space-separated numeric
#      account ids), STUCK_HOURS, NOW (epoch seconds; default now), TOKEN_<owner> (one token
#      per owner, `-` read as `_`). Writes arm=<json> and report=<json> to $GITHUB_OUTPUT.
# Exit 1 (before any query) on a bad fleet line, an empty fleet, an unknown owner or a bad id.
set -euo pipefail
: "${FLEET_FILE:?}" "${OWNERS:?}" "${ALLOWED_IDS:?}"
STUCK_HOURS=${STUCK_HOURS:-6} NOW=${NOW:-$(date +%s)}
bad() { echo "::error title=pr-steward::$1"; exit 1; }

[[ $STUCK_HOURS =~ ^[0-9]+$ ]] || bad "STUCK_HOURS '$STUCK_HOURS' is not a number"
for id in $ALLOWED_IDS; do
  if ! [[ $id =~ ^[0-9]+$ ]] || [ "$id" = 0 ]; then bad "ALLOWED_IDS has '$id', not a numeric account id"; fi
done
repos=()
while IFS= read -r line; do
  line=${line%%#*}
  [[ $line =~ ^[[:space:]]*(.*[^[:space:]])[[:space:]]*$ ]] || continue # blank or comment only
  line=${BASH_REMATCH[1]}
  [[ $line =~ ^github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)$ ]] || bad "fleet line '$line' is not github.com/<owner>/<repo>"
  o=${BASH_REMATCH[1]} n=${BASH_REMATCH[2]}
  [[ ! $n =~ ^\.+$ ]] || bad "fleet line '$line' names repo '$n'"
  case " $OWNERS " in *" $o "*) ;; *) bad "fleet line '$line' names owner $o, not one of: $OWNERS" ;; esac
  repos+=("$o/$n")
done <"$FLEET_FILE"
[ "${#repos[@]}" -gt 0 ] || bad "the fleet list has no repo"
# LIST_ONLY=1: print each owner's repos (comma-separated names, the form
# create-github-app-token's `repositories` takes) and stop, so every token is minted for
# the fleet repos only, never a whole installation. An owner with no repo gets no line.
if [ "${LIST_ONLY:-}" = 1 ]; then
  for o in $OWNERS; do
    names=$(printf '%s\n' "${repos[@]}" | sed -n "s#^$o/##p" | paste -sd, -)
    [ -z "$names" ] || echo "repos-$o=$names" | tee -a "${GITHUB_OUTPUT:-/dev/null}"
  done
  exit 0
fi
# shellcheck disable=SC2086 # split on purpose: one id per line
ids_json=$(printf '%s\n' $ALLOWED_IDS | jq -R 'tonumber' | jq -s .)

# shellcheck disable=SC2016 # GraphQL variables, not shell ones
q='query($o: String!, $n: String!) { repository(owner: $o, name: $n) {
     pullRequests(states: OPEN, first: 100) { totalCount nodes {
       number isDraft isCrossRepository createdAt autoMergeRequest { enabledAt }
       author { login ... on User { databaseId } ... on Bot { databaseId } }
       commits(last: 1) { nodes { commit { statusCheckRollup { state contexts(first: 100) { nodes {
         __typename ... on CheckRun { name conclusion } ... on StatusContext { context state } } } } } } } } } } }'
# shellcheck disable=SC2016 # jq variables
classify='.data.repository.pullRequests.nodes[]
  | (.author.databaseId // 0) as $id
  | (.commits.nodes[0].commit.statusCheckRollup // {}) as $roll
  | ([$roll.contexts.nodes[]?
       | if .__typename == "CheckRun" then select(.conclusion as $c
           | ["FAILURE","TIMED_OUT","CANCELLED","ACTION_REQUIRED","STARTUP_FAILURE"] | index($c)) | .name
         else select(.state == "FAILURE" or .state == "ERROR") | .context end]) as $failing
  | ((($now - (.createdAt | fromdateiso8601)) / 3600) | floor) as $age
  | ((.isCrossRepository == false) and ($roll.state == "FAILURE" or $roll.state == "ERROR")) as $red
  | {repo: $repo, pr: .number,
     # == false, never `| not`: a missing field (null) must refuse, not read as same-repo.
     arm: (($ids | index($id)) != null and (.isCrossRepository == false) and (.isDraft == false)),
     line: (if $red then "- #\(.number) red: \(if $failing == [] then "the check rollup failed" else $failing | join(", ") end)"
            # No age in the line: it is the issue-keeper dedupe key, so a number that grows
            # every hour would post a comment every hour.
            elif $age >= $stuck then "- #\(.number) open over \($stuck)h: \(
              if .isCrossRepository != false then "a fork PR, never auto-armed"
              elif .isDraft != false then "a draft"
              elif ($ids | index($id)) == null then "author \(.author.login // "unknown") is not one the steward arms"
              elif .autoMergeRequest != null then "armed, but not merged"
              else "not armed (a held third-party pin, or the arm failed)" end)"
            else null end)}'

arm='[]' report='[]'
for r in "${repos[@]}"; do
  owner=${r%%/*} var="TOKEN_${owner//-/_}"
  if ! out=$(GH_TOKEN=${!var:-} gh api graphql -f query="$q" -F o="$owner" -F n="${r#*/}" 2>&1) ||
    ! rows=$(jq -c --arg repo "$r" --argjson ids "$ids_json" --argjson now "$NOW" --argjson stuck "$STUCK_HOURS" "$classify" <<<"$out"); then
    echo "::warning title=pr-steward::$r: could not read its open PRs"
    report=$(jq -c --arg repo "$r" '. + [{repo: $repo, state: "problem", body: "- the PR steward could not read this repo'"'"'s open PRs"}]' <<<"$report")
    continue
  fi
  total=$(jq '.data.repository.pullRequests.totalCount // 0' <<<"$out")
  [ "$total" -le 100 ] || echo "::warning title=pr-steward::$r has $total open PRs; only the first 100 are read"
  arm=$(jq -c --argjson rows "[${rows//$'\n'/,}]" '. + [$rows[] | select(.arm) | {repo, owner: (.repo | split("/")[0]), name: (.repo | split("/")[1]), pr}]' <<<"$arm")
  body=$(jq -r --argjson rows "[${rows//$'\n'/,}]" '[$rows[] | .line // empty] | join("\n")' <<<'null')
  report=$(jq -c --arg repo "$r" --arg body "$body" \
    '. + [{repo: $repo, state: (if $body == "" then "ok" else "problem" end), body: $body}]' <<<"$report")
  echo "$r: $(jq -r '[.[] | "#\(.pr)\(if .arm then "=arm" else "" end)\(if .line then "!" else "" end)"] | join(" ")' <<<"[${rows//$'\n'/,}]")"
done
echo "arm: $arm"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  { echo "arm=$arm"; echo "report=$report"; } >>"$GITHUB_OUTPUT"
else
  echo "report: $report"
fi
