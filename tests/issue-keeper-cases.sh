#!/usr/bin/env bash
# actions/issue-keeper/issue-keeper.sh against a stub gh. Ported from kattakath/skills
# plugins/markup-lsp/tests/lock-parity-cases.sh (its 9 pin-watch cases), plus the input
# checks and a mutation check that proves the User-only guard is load-bearing.
#
# The stub logs every call and serves FAKE_LIST for `issue list`. `issue view` and
# `api user/<id>` apply the caller's REAL --jq filter: to FAKE_VIEW (issue JSON; FAKE_LAST
# is shorthand for an issue with only a body) and to FAKE_USER (a /users JSON, or a failure
# when unset). So the filters are tested, not mocked. Writes are create, comment and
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
  "issue view") # FAKE_VIEW (issue JSON), else an issue whose only text is FAKE_LAST
    filter=.; while [ $# -gt 0 ]; do [ "$1" = --jq ] && filter=$2; shift; done
    view=${FAKE_VIEW:-$(jq -n --arg b "${FAKE_LAST:-}" '{author: {login: "app/github-actions", is_bot: true}, body: $b, comments: []}')}
    printf '%s\n' "$view" | jq -r "$filter" ;;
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

# keep <name> <want-exit> <want-writes>; env: STATE BODY DETAILS TITLE ASSIGNEE_ID FAKE_LIST FAKE_LAST FAKE_VIEW FAKE_USER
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

export STATE BODY DETAILS FAKE_LIST FAKE_LAST FAKE_VIEW FAKE_USER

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
# A 60,000-char body (canon-review's limit) with trailing whitespace: trimmed to the exact
# text, matched as "already says this", in under 2 s. The old extglob trim took minutes.
BIG=$(for _ in $(seq 1000); do printf -- '- abc1234 TOWARD look first: diff evidence, words  words\twords\n'; done)
BIG="${BIG:0:59988} END-OF-BODY" # 60,000 chars; a unique last line the checks can find
check "the big body is 60,000 chars, not ${#BIG}" test "${#BIG}" -eq 60000
s=$EPOCHREALTIME
STATE=problem BODY="$BIG"$' \t\n \n' FAKE_LIST=$OPEN FAKE_LAST="$BIG" keep "60,000-char body, trailing whitespace: no write" 0 ""
ms=$(((${EPOCHREALTIME/./} - ${s/./}) / 1000))
check "60,000-char body took ${ms} ms, over 2000" test "$ms" -lt 2000
STATE=problem BODY="$BIG"$' \t\n \n' FAKE_LIST=$OPEN FAKE_LAST="older" keep "60,000-char body, new message: one comment" 0 "comment"
check "60,000-char comment kept trailing whitespace" grep -qxF -- "$(tail -n1 <<<"$BIG")" "$t/log"
# Only whitespace at the end is trimmed: leading and inner whitespace stay.
STATE=problem BODY=$'  lead\t inner  \n' FAKE_LIST=$OPEN FAKE_LAST="older" keep "inner whitespace kept: one comment" 0 "comment"
check "trim touched leading or inner whitespace" grep -qF -- $'--body   lead\t inner' "$t/log"
# A human reply after the keeper's word must not count as the keeper's last word.
# The shape real gh returns for a bot (measured): `app/` on the issue author only.
BOT='{"login":"app/github-actions","is_bot":true}'
BOTC='{"login":"github-actions"}'
HUMAN='{"login":"someone"}'
VIEW_REPLY=$(jq -n --arg m "$MSG" --argjson b "$BOT" --argjson c "$BOTC" --argjson h "$HUMAN" \
  '{author: $b, body: "older revs", comments: [{author: $c, body: $m}, {author: $h, body: "looking into it"}]}')
STATE=problem BODY=$MSG FAKE_LIST=$OPEN FAKE_VIEW=$VIEW_REPLY keep "same message, then a human reply: no write" 0 ""
VIEW_REPLY2=$(jq -n --arg m "$MSG" --argjson b "$BOT" --argjson h "$HUMAN" \
  '{author: $b, body: "older revs", comments: [{author: $h, body: $m}]}')
STATE=problem BODY=$MSG FAKE_LIST=$OPEN FAKE_VIEW=$VIEW_REPLY2 keep "only a human quoted the new message: one comment" 0 "comment"
# details goes in the opening issue only, never in a comment.
STATE=problem BODY=$MSG DETAILS='RUNBOOK-STEPS' FAKE_LIST='[]' keep "details: create" 0 "create"
check "details missing from the opened issue" grep -q 'RUNBOOK-STEPS' "$t/log"
STATE=problem BODY=$MSG DETAILS='RUNBOOK-STEPS' FAKE_LIST=$OPEN FAKE_LAST="older" keep "details: comment" 0 "comment"
check "details repeated in a comment" lacks 'RUNBOOK-STEPS'
# An empty id (a caller that passes no vars.OPERATOR_ID, or a repo where it is unset) is not
# an error: unassigned, no lookup.
STATE=problem BODY=$MSG ASSIGNEE_ID='' FAKE_USER=$PERSON FAKE_LIST='[]' keep "empty id: create unassigned" 0 "create"
check "empty id looked up a user" lacks 'api user/'
check "empty id assigned" lacks --assignee

# Mutation checks: each guard, removed, MUST fail its case, or the case proves nothing.
# mutant <what> <sed expression> <FAIL line it must produce>
mutant() {
  sed "$2" "$sut" >"$t/mutant.sh"
  if cmp -s "$sut" "$t/mutant.sh"; then
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the text was not found, so the mutant is unchanged"
  elif ISSUE_KEEPER_MUTANT=1 bash "$0" "$t/mutant.sh" | grep -qF -- "$3"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the mutant passed the case meant to catch it"
  fi
}
if [ -z "${ISSUE_KEEPER_MUTANT:-}" ]; then
  mutant "no User guard" 's/select(.type == "User") | //' 'FAIL a bot is not assigned'
  # shellcheck disable=SC2016 # a sed expression over jq text, not shell expansion
  mutant "any author's comment" 's/\[.comments\[\] | select(who == $me) | .body\]/[.comments[].body]/' \
    'FAIL same message, then a human reply: no write'
  mutant "no app/ normalising" 's|sub("^app/"; "")|.|' 'FAIL same message, then a human reply: no write'
fi

echo "issue-keeper: $pass passed, $fail failed"
[ "$fail" = 0 ]
