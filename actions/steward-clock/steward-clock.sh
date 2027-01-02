#!/usr/bin/env bash
# steward-clock: a second clock for pr-steward.yml, whose hourly cron GitHub never fired
# (0 scheduled runs from 09:43Z to 16:28Z on 2027-01-02, while arm-dependabot's cron in
# the same repo fired). Operator, 2027-01-02: every fleet repo kicks the steward.
#   MODE=kick (auto-merge.yml, each same-repo PR event): dispatch the steward unless a run
#     is already queued or in progress (its concurrency group keeps one pending anyway; this
#     saves a cancelled run per event).
#   MODE=tick (arm-dependabot.yml, each scheduled run): dispatch if no run is queued or in
#     progress and the newest run started over KICK_AFTER_MIN minutes ago; then keep ONE
#     issue in STEWARD_REPO, "PR steward has not run", open while no steward run has
#     succeeded for STALE_HOURS (issue-keeper.sh, the one copy of that logic).
# A read or dispatch failure exits 1 (the caller's step is continue-on-error, so the
# caller's own job stays green; the staleness issue is the backstop).
# Env: MODE GH_TOKEN (actions: write, issues: write on STEWARD_REPO) [STEWARD_REPO=
#      kattakath/.github] [WORKFLOW=pr-steward.yml] [KICK_AFTER_MIN=60] [STALE_HOURS=3]
#      [ASSIGNEE_ID] [NOW: epoch seconds, tests only]
set -euo pipefail
MODE=${MODE:-} STEWARD_REPO=${STEWARD_REPO:-kattakath/.github} WORKFLOW=${WORKFLOW:-pr-steward.yml}
KICK_AFTER_MIN=${KICK_AFTER_MIN:-60} STALE_HOURS=${STALE_HOURS:-3}
case "$MODE" in kick | tick) ;; *) echo "::error::steward-clock: MODE must be kick or tick, got '$MODE'"; exit 64 ;; esac
[[ $KICK_AFTER_MIN =~ ^[0-9]+$ && $STALE_HOURS =~ ^[1-9][0-9]*$ ]] || { echo "::error::steward-clock: bad KICK_AFTER_MIN or STALE_HOURS"; exit 64; }
now=${NOW:-$(date +%s)}

runs=$(gh run list --repo "$STEWARD_REPO" --workflow "$WORKFLOW" --limit 50 \
  --json status,conclusion,createdAt,updatedAt) || { echo "::error::steward-clock: could not list $WORKFLOW runs"; exit 1; }
# The newest run's start, whether one is queued or running, and the newest success's end.
# shellcheck disable=SC2016 # jq program
read -r busy newest lastok < <(jq -r '
  [.[] | select(.status != "completed")] as $open
  | ([.[].createdAt | fromdateiso8601] | max // 0) as $n
  | ([.[] | select(.conclusion == "success") | .updatedAt | fromdateiso8601] | max // 0) as $ok
  | "\($open | length > 0) \($n) \($ok)"' <<<"$runs") || { echo "::error::steward-clock: could not read the run list"; exit 1; }

dispatch() {
  gh workflow run "$WORKFLOW" --repo "$STEWARD_REPO" --ref main -f dry-run=false ||
    { echo "::error::steward-clock: could not dispatch $WORKFLOW"; exit 1; }
  echo "dispatched $STEWARD_REPO $WORKFLOW ($1)"
}
if [ "$busy" = true ]; then
  echo "a $WORKFLOW run is already queued or in progress; no dispatch"
elif [ "$MODE" = kick ]; then
  dispatch "a PR event"
elif [ $((now - newest)) -ge $((KICK_AFTER_MIN * 60)) ]; then
  dispatch "the newest run started $(((now - newest) / 60)) min ago"
else
  echo "the newest $WORKFLOW run started $(((now - newest) / 60)) min ago; no dispatch"
fi
[ "$MODE" = tick ] || exit 0

if [ $((now - lastok)) -ge $((STALE_HOURS * 3600)) ]; then
  state=problem
  if [ "$lastok" = 0 ]; then ago="in its last 50 runs"; else ago="for $(((now - lastok) / 3600)) h"; fi
  body="No $WORKFLOW run has succeeded $ago, so fleet PRs are neither armed nor reported. A steward-clock tick in a fleet repo dispatched it where it could; check the workflow's runs: https://github.com/$STEWARD_REPO/actions/workflows/$WORKFLOW"
else
  state=ok body=""
fi
TITLE="PR steward has not run" STATE=$state BODY=$body ASSIGNEE_ID=${ASSIGNEE_ID:-} GH_REPO=$STEWARD_REPO \
  bash "$(dirname "$0")/../issue-keeper/issue-keeper.sh"
