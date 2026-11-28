#!/usr/bin/env bash
# actions/issue-keeper/issue-keeper.sh against a stub gh. Ported from kattakath/skills
# plugins/markup-lsp/tests/lock-parity-cases.sh (its 9 pin-watch cases), plus the input
# checks and a mutation check that proves the User-only guard is load-bearing.
#
# The stub logs every call, serves FAKE_LIST for `issue list` and FAKE_LAST for `issue view`.
# `api user/<id>` applies the caller's REAL --jq filter to FAKE_USER (a /users JSON), or fails
# when FAKE_USER is unset, so the guard is tested, not mocked. Writes are create, comment and
# close; the log says which happened.
# Usage: tests/issue-keeper-cases.sh [script-under-test]
set -u
here=$(cd "$(dirname "$0")" && pwd)
sut=${1:-$here/../actions/issue-keeper/issue-keeper.sh}
t=$(mktemp -d)
pass=0 fail=0

mkdir -p "$t/bin"
cat >"$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$LOG"
case "$1 $2" in
  "issue list") printf '%s\n' "${FAKE_LIST:-[]}" ;;
  "issue view") printf '%s\n' "${FAKE_LAST:-}" ;;
  "api user/"*)
    [ -n "${FAKE_USER:-}" ] || { echo "HTTP 404" >&2; exit 1; }
    filter=.; while [ $# -gt 0 ]; do [ "$1" = --jq ] && filter=$2; shift; done
    printf '%s\n' "$FAKE_USER" | jq -r "$filter" ;;
esac
EOF
chmod +x "$t/bin/gh"

T='markup-lsp: nixpkgs pin lags nix-config'
MSG='nixpkgs is at aaaa here, bbbb in nix-config'
PERSON='{"login":"someone","type":"User"}'
OPEN="[{\"number\":7,\"title\":\"$T\"}]"

# keep <name> <want-exit> <want-writes>; env: STATE BODY TITLE ASSIGNEE_ID FAKE_LIST FAKE_LAST FAKE_USER
keep() {
  local name=$1 want=$2 writes=$3 got w
  : >"$t/log"
  LOG="$t/log" PATH="$t/bin:$PATH" TITLE="${TITLE-$T}" ASSIGNEE_ID="${ASSIGNEE_ID-42}" \
    bash "$sut" >"$t/out" 2>&1
  got=$?
  w=$(grep -oE '^issue (create|comment|close)' "$t/log" | cut -d' ' -f2 | tr '\n' ' ' | sed 's/ $//')
  if [ "$got" = "$want" ] && [ "$w" = "$writes" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL $name: exit $got writes [$w], want $want [$writes]"
  fi
}
check() { # check <name> <command...>: one extra assertion on the last run
  local name=$1
  shift
  if "$@"; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    echo "FAIL $name"
  fi
}
lacks() { ! grep -q -- "$1" "$t/log"; }

export STATE BODY DETAILS FAKE_LIST FAKE_LAST FAKE_USER

# The 9 pin-watch cases.
STATE=problem BODY=$MSG FAKE_USER=$PERSON FAKE_LIST='[]' keep "problem, no issue, id resolves: create" 0 "create"
check "create is assigned to the resolved login" grep -q -- '--assignee someone' "$t/log"
STATE=problem BODY=$MSG FAKE_USER='' FAKE_LIST='[]' keep "problem, id lookup fails: create unassigned" 0 "create"
check "a failed lookup does not assign" lacks --assignee
check "a failed lookup warns" grep -q '::warning' "$t/out"
STATE=problem BODY=$MSG FAKE_USER='{"login":"x-ci[bot]","type":"Bot"}' FAKE_LIST='[]' keep "problem, id names a bot: create unassigned" 0 "create"
check "a bot is not assigned" lacks --assignee
STATE=problem BODY=$MSG FAKE_LIST=$OPEN FAKE_LAST="$MSG" keep "problem, same message: no write" 0 ""
STATE=problem BODY=$MSG FAKE_LIST=$OPEN FAKE_LAST="older revs" keep "problem, new message: one comment" 0 "comment"
STATE=problem BODY=$MSG FAKE_LIST="[{\"number\":7,\"title\":\"$T x\"}]" keep "problem, only a look-alike title: create" 0 "create"
STATE=ok BODY='' FAKE_LIST=$OPEN keep "ok, issue open: close it" 0 "close"
STATE=ok BODY='' FAKE_LIST='[]' keep "ok, no issue: nothing" 0 ""
STATE=broken BODY=$MSG FAKE_LIST=$OPEN keep "unknown state: fail, no gh call" 1 ""
check "unknown state called gh" test ! -s "$t/log"

# The other bad inputs: each fails before any gh call.
STATE=problem BODY='' FAKE_LIST='[]' keep "problem with empty body: fail" 1 ""
check "empty body called gh" test ! -s "$t/log"
STATE=problem BODY=$MSG TITLE='  ' FAKE_LIST='[]' keep "empty title: fail" 1 ""
check "empty title called gh" test ! -s "$t/log"
# A non-numeric id is not an error (the spec: an id that does not resolve means unassigned),
# but it must never reach the `api user/<id>` path.
STATE=problem BODY=$MSG ASSIGNEE_ID='../octocat' FAKE_USER=$PERSON FAKE_LIST='[]' keep "non-numeric id: create unassigned" 0 "create"
check "non-numeric id looked up a user" lacks 'api user/'
check "non-numeric id assigned" lacks --assignee
check "non-numeric id warns" grep -q '::warning' "$t/out"
# `body: |` ends in a newline that $(gh issue view) strips: still the same message, no write.
STATE=problem BODY="$MSG"$'\n' FAKE_LIST=$OPEN FAKE_LAST="$MSG" keep "same message, trailing newline: no write" 0 ""
# details goes in the opening issue only, never in a comment.
STATE=problem BODY=$MSG DETAILS='RUNBOOK-STEPS' FAKE_LIST='[]' keep "details: create" 0 "create"
check "details missing from the opened issue" grep -q 'RUNBOOK-STEPS' "$t/log"
STATE=problem BODY=$MSG DETAILS='RUNBOOK-STEPS' FAKE_LIST=$OPEN FAKE_LAST="older" keep "details: comment" 0 "comment"
check "details repeated in a comment" lacks 'RUNBOOK-STEPS'
# vars.OPERATOR_ID is not declared yet, so an empty id is the normal case: unassigned, no lookup.
STATE=problem BODY=$MSG ASSIGNEE_ID='' FAKE_USER=$PERSON FAKE_LIST='[]' keep "empty id: create unassigned" 0 "create"
check "empty id looked up a user" lacks 'api user/'
check "empty id assigned" lacks --assignee

# Mutation check: without the User guard the bot case MUST fail, or the case proves nothing.
if [ -z "${ISSUE_KEEPER_MUTANT:-}" ]; then
  sed 's/select(.type == "User") | //' "$sut" >"$t/mutant.sh"
  if cmp -s "$sut" "$t/mutant.sh"; then
    fail=$((fail + 1))
    echo "FAIL mutation: the User guard text was not found, so the mutant is unchanged"
  elif ISSUE_KEEPER_MUTANT=1 bash "$0" "$t/mutant.sh" | grep -q '^FAIL a bot is not assigned$'; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL mutation: removing the User guard did not fail the bot case"
  fi
fi

echo "issue-keeper: $pass passed, $fail failed"
[ "$fail" = 0 ]
