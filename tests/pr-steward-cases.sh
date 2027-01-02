#!/usr/bin/env bash
# The fleet PR steward: pr-steward.yml's shape (who it arms, with which token, when it
# writes nothing) and scripts/pr-steward-plan.sh against a stub gh, plus mutation checks.
# No token, no network.
# Usage: tests/pr-steward-cases.sh [workflow-file] [plan-script]   (env YQ: a yq v4 binary)
# shellcheck disable=SC2016 # `${{ ... }}` below is literal workflow text, not shell
set -u
here=$(cd "$(dirname "$0")" && pwd)
wf=${1:-$here/../.github/workflows/pr-steward.yml}
plan=${2:-$here/../scripts/pr-steward-plan.sh}
pg=$here/../actions/pin-guard/action.yml
yq=${YQ:-yq}
t=$(mktemp -d)
pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() {
  fail=$((fail + 1))
  echo "FAIL $1"
}
check() { # check <name> <command...>: pass when the command succeeds
  local name=$1
  shift
  if "$@"; then ok; else bad "$name"; fi
}
eq() { [ "$1" = "$2" ] || { echo "  got: $1" >&2; return 1; }; }
has() { case "$1" in *"$2"*) ;; *) echo "  missing '$2' in: $1" >&2; return 1 ;; esac; }
y() { "$yq" "$1" "$wf"; }

# ---- Part 1: the workflow --------------------------------------------------------------
check "the triggers are not exactly schedule and workflow_dispatch" eq "$(y '.on | keys | join(" ")')" "schedule workflow_dispatch"
check "the workflow's permissions are not contents: read only" eq "$(y '.permissions | to_entries | map(.key + "=" + .value) | join(" ")')" "contents=read"
check "a job other than alarm sets permissions" eq "$(y '[.jobs | to_entries[] | select(.value.permissions != null) | .key] | join(" ")')" "alarm"
check "alarm's permissions are not contents read + issues write" eq "$(y '.jobs.alarm.permissions | to_entries | map(.key + "=" + .value) | join(" ")')" "contents=read issues=write"
check "a checkout fetches a ref or keeps credentials" eq \
  "$(y '[.jobs[].steps[] | select(.uses // "" | test("^actions/checkout@")) | select(.with.ref != null or .with.persist-credentials != false)] | length')" 0
check "the jobs are not plan vet arm report alarm" eq "$(y '.jobs | keys | join(" ")')" "plan vet arm report alarm"
# Who is armed: numeric ids only, the operator by the org variable.
check "ALLOWED_IDS is not the operator + dependabot + this App + the sandbox App" eq \
  "$(y '.jobs.plan.steps[] | select(.id == "plan") | .env.ALLOWED_IDS')" '${{ vars.OPERATOR_ID }} 49699333 325621243 372387695'
check "the plan does not read the fleet list from nix-config" has \
  "$(y '.jobs.plan.steps[] | select(.id == "fleet") | .run')" "repos/kattakath/nix-config/contents/.claude/skills/fleet-doctor/fleet-repos.txt"
check "an App token is not limited to named repositories" eq \
  "$(y '[.jobs[].steps[] | select(.uses // "" | test("create-github-app-token")) | select((.with.repositories // "") == "")] | length')" 0
check "an owner-wide token step is not skipped when its owner has no fleet repo" eq \
  "$(y '[(.jobs.plan.steps[], .jobs.report.steps[]) | select(.uses // "" | test("create-github-app-token")) | (.if // "") + " | " + .with.repositories] | join("\n")')" \
  "steps.fleet.outputs.repos-kattakath != '' | \${{ steps.fleet.outputs.repos-kattakath }}
steps.fleet.outputs.repos-ismailkattakath != '' | \${{ steps.fleet.outputs.repos-ismailkattakath }}
needs.plan.outputs.repos-kattakath != '' | \${{ needs.plan.outputs.repos-kattakath }}
needs.plan.outputs.repos-ismailkattakath != '' | \${{ needs.plan.outputs.repos-ismailkattakath }}"
check "the fleet step holds a secret" eq "$(y '.jobs.plan.steps[] | select(.id == "fleet") | [.env[]] | map(select(test("secrets"))) | length')" 0
check "the plan's tokens are not read-only" eq \
  "$(y '[.jobs.plan.steps[] | select(.uses // "" | test("create-github-app-token")) | .with | with_entries(select(.key | test("^permission-"))) | to_entries[] | .value] | unique | join(" ")')" "read"
# The arm job: a token for the PR's repo only, pin-guard before land, nothing in a dry run.
arm_tok='.jobs.arm.steps[] | select(.id == "app-token") | .with'
check "the arm token is not scoped to the PR's repo" eq "$(y "$arm_tok | .owner + \" \" + .repositories")" '${{ matrix.owner }} ${{ matrix.name }}'
check "the arm token is not contents+pull_requests write only" eq \
  "$(y "$arm_tok | with_entries(select(.key | test(\"^permission-\"))) | to_entries | map(.key + \"=\" + .value) | join(\" \")")" "permission-contents=write permission-pull-requests=write"
check "the arm steps are not checkout, key check, token, record, pin-guard, bound, land" eq \
  "$(y '[.jobs.arm.steps[] | .id // .uses // .name] | join(" | ")')" \
  "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 | Fail closed on a missing App key | app-token | record | pin-guard | bound | land"
check "pin-guard is not this checkout's, for the matrix repo and PR" eq \
  "$(y '.jobs.arm.steps[] | select(.id == "pin-guard") | .uses + " " + .with.repo + " " + .with.pr-number')" './actions/pin-guard ${{ matrix.repo }} ${{ matrix.pr }}'
check "pin-guard disarms in a dry run" eq "$(y '.jobs.arm.steps[] | select(.id == "pin-guard") | .with.disarm')" "\${{ inputs.dry-run && 'false' || 'true' }}"
check "land does not wait for pin-guard and skip a dry run" eq \
  "$(y '.jobs.arm.steps[] | select(.id == "land") | .if')" "steps.pin-guard.outputs.allowed == 'true' && (steps.pin-guard.outputs.vetted != 'true' || steps.bound.outputs.ok == 'true') && !inputs.dry-run"
check "land does not act on the matrix repo and PR" eq \
  "$(y '.jobs.arm.steps[] | select(.id == "land") | .env.GH_REPO + " " + .env.PR_NUMBER')" '${{ matrix.repo }} ${{ matrix.pr }}'
check "report runs in a dry run" eq "$(y '.jobs.report.if')" "\${{ !cancelled() && needs.plan.result == 'success' && !inputs.dry-run }}"
# The vet job: no write token anywhere in it, the agent secret only in the vet step, the
# verdict only from the CI App's bot, pin-guard honouring only that bot, record skipped dry.
check "the vet job mints a token that can write" eq \
  "$(y '[.jobs.vet.steps[] | select(.uses // "" | test("create-github-app-token")) | .with | to_entries[] | select(.key | test("^permission-")) | .value] | unique | join(" ")')" "read"
check "the Claude secret reaches a step other than vet" eq \
  "$(y '[.jobs[] as $j | $j.steps[] | select([(.env // {})[] | tostring | test("secrets\\.CLAUDE_CODE_OAUTH_TOKEN *}}")] | any) | .id // .name] | join(" ")')" "vet"
# ...and the vet job fails (so the alarm fires) when that secret is empty, before the CLI.
check "the vet job does not fail closed on an empty Claude token before the CLI" has \
  "$(y '[.jobs.vet.steps[] | .name // .id] | join(" | ")')" \
  "Fail closed on a missing Claude token | Install the Claude CLI | Vet each PR's third-party pins"
check "the Claude token check does not test the secret" eq \
  "$(y '.jobs.vet.steps[] | select(.name == "Fail closed on a missing Claude token") | .env.HAS_CLAUDE')" "\${{ secrets.CLAUDE_CODE_OAUTH_TOKEN != '' }}"
check "the vet job sets permissions or env beyond contents read" eq "$(y '(.jobs.vet.permissions // {}) | length')" 0
check "the vet's bot id is not the CI App's" eq "$(y '.jobs.vet.steps[] | select(.id == "vet") | .env.VET_BOT_ID')" "325621243"
check "pin-guard does not honour only the CI App's vet" eq "$(y '.jobs.arm.steps[] | select(.id == "pin-guard") | .with.vet-bot-id')" "325621243"
check "record runs in a dry run" eq "$(y '.jobs.arm.steps[] | select(.id == "record") | .if')" '${{ !inputs.dry-run }}'
check "bound does not run for a vetted pin only" eq "$(y '.jobs.arm.steps[] | select(.id == "bound") | .if')" "steps.pin-guard.outputs.vetted == 'true'"
check "the Claude CLI is not pinned" has "$(y '.jobs.vet.steps[] | select(.name == "Install the Claude CLI") | .env.CLAUDE_CLI_VERSION')" "."
check "alarm does not watch the vet job" eq "$(y '.jobs.alarm.needs | join(" ")')" "plan vet arm report"
check "alarm runs in a dry run or on cancel" eq "$(y '.jobs.alarm.if')" '${{ !cancelled() && !inputs.dry-run }}'
check "the report tokens are not issues write only" eq \
  "$(y '[.jobs.report.steps[] | select(.uses // "" | test("create-github-app-token")) | .with | with_entries(select(.key | test("^permission-"))) | to_entries[] | .key + "=" + .value] | unique | join(" ")')" "permission-issues=write"
check "pin-guard's action does not target its repo input" eq "$("$yq" '.runs.steps[0].env.GH_REPO' "$pg")" '${{ inputs.repo }}'
check "pin-guard's repo input does not default to the running repo" eq "$("$yq" '.inputs.repo.default' "$pg")" '${{ github.repository }}'

# ---- Part 2: the plan script against a stub gh ------------------------------------------
mkdir -p "$t/bin" "$t/fx"
cat >"$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
o="" n=""
printf '%s\n' "$@" >"$T/query" # every argument, the multi-line query= one included
while [ $# -gt 0 ]; do case "$1" in -F) case "$2" in o=*) o=${2#o=} ;; n=*) n=${2#n=} ;; esac; shift 2 ;; *) shift ;; esac; done
echo "$o/$n $GH_TOKEN" >>"$T/calls"
[ -f "$T/fx/$o--$n.json" ] || { echo "HTTP 404" >&2; exit 1; }
cat "$T/fx/$o--$n.json"
EOF
chmod +x "$t/bin/gh"
NOW=$(date -u -d 2027-01-02T12:00:00Z +%s 2>/dev/null || date -u -j -f %Y-%m-%dT%H:%M:%SZ 2027-01-02T12:00:00Z +%s)
# pr <number> <author id> <login> <draft> <fork> <created> <armed> <rollup state> <contexts json>
pr() {
  jq -nc --argjson n "$1" --argjson id "$2" --arg l "$3" --argjson d "$4" --argjson f "$5" --arg c "$6" \
    --argjson a "$7" --arg s "$8" --argjson x "$9" \
    '{number: $n, isDraft: $d, isCrossRepository: $f, createdAt: $c,
      autoMergeRequest: (if $a then {enabledAt: $c} else null end), author: {login: $l, databaseId: $id},
      commits: {nodes: [{commit: {statusCheckRollup: (if $s == "" then null else {state: $s, contexts: {nodes: $x}} end)}}]}}'
}
repo() { jq -sc '{data: {repository: {pullRequests: {nodes: .}}}}'; } # stdin: pr lines
old=2027-01-01T00:00:00Z new=2027-01-02T11:00:00Z
ok_ctx='[{"__typename":"CheckRun","name":"gate","conclusion":"SUCCESS"}]'
red_ctx='[{"__typename":"CheckRun","name":"gate","conclusion":"FAILURE"},{"__typename":"CheckRun","name":"lint","conclusion":"CANCELLED"},{"__typename":"StatusContext","context":"ext/ci","state":"ERROR"},{"__typename":"CheckRun","name":"docs","conclusion":"SUCCESS"}]'
{
  pr 1 111 op false false "$new" false SUCCESS "$ok_ctx"    # operator, fresh: arm, no line
  pr 2 111 op false true "$old" false SUCCESS "$ok_ctx"     # operator's FORK: never armed, stuck
  pr 3 111 op true false "$old" false "" '[]'               # draft: not armed, stuck
  pr 4 999 someone false false "$old" false SUCCESS "$ok_ctx" # other author: not armed, stuck
  pr 5 222 bot false false "$new" false FAILURE "$red_ctx"  # allowed bot, red: armed + reported
  pr 6 222 bot false false "$old" true PENDING '[]'         # armed long ago, never merged
  pr 7 999 someone false true "$new" false FAILURE "$red_ctx" # a fork's red PR: not ours to report
} | repo >"$t/fx/kattakath--a.json"
pr 8 111 op false false "$new" false SUCCESS "$ok_ctx" | repo >"$t/fx/ismailkattakath--b.json"
printf '# comment\n\ngithub.com/kattakath/a  # trailing\ngithub.com/kattakath/gone\ngithub.com/ismailkattakath/b\n' >"$t/fleet"
runplan() { # runplan [env...]: run the plan; out in $t/out, GITHUB_OUTPUT in $t/go, rc in $rc
  : >"$t/go"
  : >"$t/calls"
  env T="$t" PATH="$t/bin:$PATH" FLEET_FILE="$t/fleet" OWNERS="kattakath ismailkattakath" ALLOWED_IDS="111 222" \
    STUCK_HOURS=6 NOW="$NOW" TOKEN_kattakath=tok-k TOKEN_ismailkattakath=tok-i GITHUB_OUTPUT="$t/go" "$@" \
    bash "$plan" >"$t/out" 2>&1
  rc=$?
}
out() { sed -n "s/^$1=//p" "$t/go"; }
body() { out report | jq -r --arg r "$1" '.[] | select(.repo == $r) | .body'; }
runplan
check "the plan failed on a good fleet" test "$rc" = 0
check "the armed set is not #1 #5 #6 in a and #8 in b" eq "$(out arm | jq -r '[.[] | "\(.repo)#\(.pr)"] | join(" ")')" "kattakath/a#1 kattakath/a#5 kattakath/a#6 ismailkattakath/b#8"
check "an arm entry lacks its owner and name" eq "$(out arm | jq -r '.[3] | .owner + " " + .name')" "ismailkattakath b"
check "a fork PR was armed" eq "$(out arm | jq '[.[] | select(.pr == 2 or .pr == 7)] | length')" 0
check "a draft was armed" eq "$(out arm | jq '[.[] | select(.pr == 3)] | length')" 0
check "another author's PR was armed" eq "$(out arm | jq '[.[] | select(.pr == 4)] | length')" 0
ba=$(body kattakath/a)
check "the red PR is not reported with every failing check" has "$ba" "- #5 red: gate, lint, ext/ci"
check "a passing check was reported as failing" eq "$(grep -c 'docs' <<<"$ba")" 0
check "the fork is not reported as stuck" has "$ba" "- #2 open over 6h: a fork PR, never auto-armed"
check "the draft is not reported as stuck" has "$ba" "- #3 open over 6h: a draft"
check "another author is not reported as stuck" has "$ba" "- #4 open over 6h: author someone is not one the steward arms"
check "an armed, unmerged PR is not reported" has "$ba" "- #6 open over 6h: armed, but not merged"
check "a fresh green PR was reported" eq "$(grep -c '#1 ' <<<"$ba")" 0
check "a fork's red PR was reported as ours to fix" eq "$(grep -c '#7' <<<"$ba")" 0
check "a repo with lines is not a problem" eq "$(out report | jq -r '.[] | select(.repo == "kattakath/a") | .state')" "problem"
check "a clear repo is not ok" eq "$(out report | jq -r '.[] | select(.repo == "ismailkattakath/b") | .state + "|" + .body')" "ok|"
check "an unreadable repo is not a problem" eq "$(out report | jq -r '.[] | select(.repo == "kattakath/gone") | .state + "|" + .body')" "problem|- the PR steward could not read this repo's open PRs"
check "a repo was queried with another owner's token" eq "$(sort "$t/calls" | tr '\n' ' ')" "ismailkattakath/b tok-i kattakath/a tok-k kattakath/gone tok-k "
check "the report does not cover every fleet repo" eq "$(out report | jq -r '[.[].repo] | join(" ")')" "kattakath/a kattakath/gone ismailkattakath/b"
runplan LIST_ONLY=1
check "LIST_ONLY does not name each owner's repos" eq "$(tr '\n' ' ' <"$t/go")" "repos-kattakath=a,gone repos-ismailkattakath=b "
check "LIST_ONLY queried GitHub" test ! -s "$t/calls"
printf 'github.com/kattakath/a\n' >"$t/fleet2"
runplan LIST_ONLY=1 FLEET_FILE="$t/fleet2"
check "LIST_ONLY printed an owner with no fleet repo" eq "$(tr '\n' ' ' <"$t/go")" "repos-kattakath=a "
q=$(cat "$t/query")
for f in isCrossRepository isDraft "... on User { databaseId }" "... on Bot { databaseId }" "statusCheckRollup { state"; do
  check "the query does not ask for $f" has "$q" "$f"
done
# The body is the issue-keeper dedupe key: an hour later it must read the same, byte for byte.
runplan NOW=$((NOW + 3600))
check "the report changed an hour later with no PR change" eq "$(body kattakath/a)" "$ba"
# A field GitHub did not return (null) must refuse, never read as same-repo or not-draft.
pr 9 111 op null null "$new" false SUCCESS "$ok_ctx" | repo >"$t/fx/ismailkattakath--b.json"
runplan
check "a PR with null fork/draft fields was armed" eq "$(out arm | jq '[.[] | select(.pr == 9)] | length')" 0
pr 8 111 op false false "$new" false SUCCESS "$ok_ctx" | repo >"$t/fx/ismailkattakath--b.json"
runplan STUCK_HOURS=48
check "a PR younger than STUCK_HOURS was reported stuck" eq "$(body kattakath/a | grep -c 'open over')" 0
# Refusals before any query.
for c in "bad line|github.com/kattakath/a b" "not github.com|gitlab.com/kattakath/a" "unknown owner|github.com/stranger/x" "path traversal|github.com/kattakath/../x" "dot-dot repo|github.com/kattakath/.."; do
  printf '%s\n' "${c#*|}" >"$t/fleet"
  runplan
  check "a fleet list with a ${c%%|*} was accepted" test "$rc" = 1
  check "a fleet list with a ${c%%|*} was queried" test ! -s "$t/calls"
done
printf '# only comments\n\n' >"$t/fleet"
runplan
check "an empty fleet list was accepted" test "$rc" = 1
printf 'github.com/kattakath/a\n' >"$t/fleet"
runplan ALLOWED_IDS="0 222"
check "an allowed id of 0 (an unset OPERATOR_ID) was accepted" test "$rc" = 1
runplan ALLOWED_IDS="op 222"
check "a login in ALLOWED_IDS was accepted" test "$rc" = 1
runplan ALLOWED_IDS=" 222"
check "ALLOWED_IDS with a blank operator did not still arm the bot" eq "$(out arm | jq -r '[.[].pr] | join(" ")')" "5 6"

# ---- Part 2b: the arm job's `record` and `bound` run: blocks, against a stub gh ----------
# record must post the exact marker pin-guard parses (checked by running the real
# pin-guard.sh on the posted body), and only for a new clean/hold with a head sha; bound must
# pass a vetted PR only at the vetted head, on a queue base or when CLEAN.
S=$t/steps
mkdir -p "$S/bin"
"$yq" '.jobs.arm.steps[] | select(.id == "record") | .run' "$wf" >"$S/record.sh"
"$yq" '.jobs.arm.steps[] | select(.id == "bound") | .run' "$wf" >"$S/bound.sh"
cat >"$S/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "pr comment") while [ $# -gt 0 ]; do [ "$1" = --body ] && { printf '%s' "$2" >"$S/posted"; exit 0; }; shift; done; exit 1 ;;
  "pr diff") printf 'diff --git a/w.yml b/w.yml\n--- a/w.yml\n+++ b/w.yml\n@@ -1 +1 @@\n-      - uses: actions/cache@%s\n+      - uses: actions/cache@%s\n' "$(printf 'a%.0s' {1..40})" "$(printf 'b%.0s' {1..40})" ;;
  "api graphql")
    case "$*" in
      *comments*) jq -n --arg h "$HEAD" --rawfile b "$S/posted" '{data: {repository: {pullRequest: {headRefOid: $h, comments: {nodes: [{author: {databaseId: 325621243}, body: $b}]}}}}}' ;;
      *mergeStateStatus*) jq -n --arg h "$LIVE_HEAD" --arg m "$MSS" --argjson q "$QUEUE" '{data: {repository: {pullRequest: {headRefOid: $h, mergeStateStatus: $m, isMergeQueueEnabled: $q}}}}' ;;
      *) echo "stub gh: unexpected graphql" >&2; exit 64 ;;
    esac ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 64 ;;
esac
EOF
chmod +x "$S/bin/gh"
HEAD=$(printf '1%.0s' {1..40})
export S HEAD
verdict() { # verdict <verdict> <head> <cached>
  jq -nc --arg v "$1" --arg h "$2" --argjson c "$3" '{repo: "o/r", pr: 7, head: $h, verdict: $v, cached: $c, reasons: ["r1"]}'
}
record() { # record <VERDICT json>: runs the step; posted body in $S/posted (absent: nothing posted)
  rm -f "$S/posted"
  VERDICT=$1 GH_REPO=o/r PR_NUMBER=7 GH_TOKEN=x PATH="$S/bin:$PATH" bash -e "$S/record.sh" >/dev/null 2>&1
}
record "$(verdict clean "$HEAD" false)"
check "record did not post a new clean verdict" test -f "$S/posted"
check "record's marker is not the first line pin-guard parses" \
  eq "$(head -1 "$S/posted" 2>/dev/null)" "<!-- pin-vet head=$HEAD verdict=clean -->"
: >"$S/out.gh"
GH_REPO=o/r PR_NUMBER=7 VET_BOT_ID=325621243 GITHUB_OUTPUT="$S/out.gh" PATH="$S/bin:$PATH" \
  bash "$here/../actions/pin-guard/pin-guard.sh" >/dev/null 2>&1
check "pin-guard does not honour the comment record posts" grep -qx 'vetted=true' "$S/out.gh"
record "$(verdict hold "$HEAD" false)"
check "record did not post a new hold" eq "$(head -1 "$S/posted" 2>/dev/null)" "<!-- pin-vet head=$HEAD verdict=hold -->"
record "$(verdict clean "$HEAD" true)"
check "record posted a cached verdict again" test ! -f "$S/posted"
record "$(verdict pending "$HEAD" false)"
check "record posted a pending verdict" test ! -f "$S/posted"
record "null"
check "record posted for a PR with no verdict" test ! -f "$S/posted"
record "$(verdict clean "" false)"
check "record posted a verdict with no head" test ! -f "$S/posted"
bound() { # bound <vetted head> <live head> <mergeStateStatus> <queue>: prints ok=
  : >"$S/bound.out"
  VERDICT=$(verdict clean "$1" false) LIVE_HEAD=$2 MSS=$3 QUEUE=$4 GH_REPO=o/r PR_NUMBER=7 GH_TOKEN=x \
    GITHUB_OUTPUT="$S/bound.out" PATH="$S/bin:$PATH" bash -e "$S/bound.sh" >/dev/null 2>&1
  sed -n 's/^ok=//p' "$S/bound.out"
}
OTHER=$(printf '2%.0s' {1..40})
check "bound refused a vetted head on a queue base" eq "$(bound "$HEAD" "$HEAD" BLOCKED true)" true
check "bound refused a CLEAN vetted head with no queue" eq "$(bound "$HEAD" "$HEAD" CLEAN false)" true
check "bound passed a vetted PR that would arm plain auto-merge" eq "$(bound "$HEAD" "$HEAD" BLOCKED false)" false
check "bound passed a PR whose head moved" eq "$(bound "$HEAD" "$OTHER" CLEAN true)" false
check "bound passed a PR with no vetted head" eq "$(bound "" "$HEAD" CLEAN true)" false
check "bound passed when neither head could be read" eq "$(bound "" "" CLEAN true)" false

# ---- Part 3: mutants -------------------------------------------------------------------
if [ -z "${1:-}" ]; then
  # mutant <what> <file: wf|plan> <literal text> <replacement> <FAIL text it must produce>
  mutant() {
    local src=$wf
    [ "$2" = plan ] && src=$plan
    OLD=$3 NEW=$4 awk '{ i = index($0, ENVIRON["OLD"]); if (i) { $0 = substr($0, 1, i - 1) ENVIRON["NEW"] substr($0, i + length(ENVIRON["OLD"])); hit++ } print } END { exit hit != 1 }' \
      "$src" >"$t/m" || { bad "mutation ($1): text not found exactly once"; return; }
    local a=$wf b=$plan
    if [ "$2" = plan ]; then b=$t/m; else a=$t/m; fi
    if bash "$0" "$a" "$b" 2>/dev/null | grep -qF -- "$5"; then ok; else bad "mutation ($1): the mutant passed"; fi
  }
  ymutant() { # ymutant <what> <yq edit> <FAIL text it must produce>
    "$yq" "$2" "$wf" >"$t/m"
    if [ "$("$yq" -o=json '.' "$t/m")" = "$("$yq" -o=json '.' "$wf")" ]; then bad "mutation ($1): the yq edit changed nothing"; return; fi
    if bash "$0" "$t/m" "$plan" 2>/dev/null | grep -qF -- "$3"; then ok; else bad "mutation ($1): the mutant passed"; fi
  }
  # shellcheck disable=SC2016 # literal workflow text, jq and yq, not shell
  {
    ymutant "push trigger" '.on.push.branches = ["main"]' "FAIL the triggers are not exactly"
    ymutant "plan writes" '.jobs.plan.permissions.issues = "write"' "FAIL a job other than alarm sets permissions"
    ymutant "checkout keeps credentials" '.jobs.arm.steps[0].with.persist-credentials = true' "FAIL a checkout fetches a ref or keeps credentials"
    ymutant "login allowed" '(.jobs.plan.steps[] | select(.id == "plan") | .env.ALLOWED_IDS) = "ismailkattakath 49699333"' "FAIL ALLOWED_IDS is not"
    ymutant "report token owner-wide" 'del(.jobs.report.steps[] | select(.id == "issues-kattakath") | .with.repositories)' "FAIL an App token is not limited to named repositories"
    ymutant "plan token minted for no repo" 'del(.jobs.plan.steps[] | select(.id == "read-ismailkattakath") | .if)' "FAIL an owner-wide token step is not skipped"
    ymutant "fleet step gets the key" '(.jobs.plan.steps[] | select(.id == "fleet") | .env.K) = "${{ secrets.CI_BOT_APP_PRIVATE_KEY }}"' "FAIL the fleet step holds a secret"
    mutant "list mode prints nothing" plan '[ -z "$names" ] || echo "repos-$o=$names"' '[ -z "$names" ] || echo "repos-$o="' "FAIL LIST_ONLY does not name each owner's repos"
    ymutant "plan token writes" '(.jobs.plan.steps[] | select(.id == "read-kattakath") | .with.permission-contents) = "write"' "FAIL the plan's tokens are not read-only"
    ymutant "arm token fleet-wide" 'del(.jobs.arm.steps[] | select(.id == "app-token") | .with.repositories)' "FAIL the arm token is not scoped"
    ymutant "arm token issues" '(.jobs.arm.steps[] | select(.id == "app-token") | .with.permission-issues) = "write"' "FAIL the arm token is not contents+pull_requests write only"
    ymutant "no pin-guard" 'del(.jobs.arm.steps[] | select(.id == "pin-guard"))' "FAIL the arm steps are not"
    ymutant "pin-guard on this repo" 'del(.jobs.arm.steps[] | select(.id == "pin-guard") | .with.repo)' "FAIL pin-guard is not this checkout's"
    ymutant "dry run disarms" '(.jobs.arm.steps[] | select(.id == "pin-guard") | .with.disarm) = "true"' "FAIL pin-guard disarms in a dry run"
    ymutant "land ignores pin-guard" '(.jobs.arm.steps[] | select(.id == "land") | .if) = "!inputs.dry-run"' "FAIL land does not wait for pin-guard"
    ymutant "land in a dry run" '(.jobs.arm.steps[] | select(.id == "land") | .if) = "steps.pin-guard.outputs.allowed == '"'true'"'"' "FAIL land does not wait for pin-guard"
    ymutant "report in a dry run" 'del(.jobs.report.if)' "FAIL report runs in a dry run"
    ymutant "vet token writes" '(.jobs.vet.steps[] | select(.id == "read-kattakath") | .with.permission-pull-requests) = "write"' "FAIL the vet job mints a token that can write"
    ymutant "Claude secret in arm" '(.jobs.arm.steps[] | select(.id == "record") | .env.C) = "${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}"' "FAIL the Claude secret reaches a step other than vet"
    ymutant "vet job writes" '.jobs.vet.permissions.pull-requests = "write"' "FAIL the vet job sets permissions"
    ymutant "any bot's vet" '(.jobs.arm.steps[] | select(.id == "pin-guard") | .with.vet-bot-id) = "${{ vars.OPERATOR_ID }}"' "FAIL pin-guard does not honour only the CI App's vet"
    ymutant "record in a dry run" 'del(.jobs.arm.steps[] | select(.id == "record") | .if)' "FAIL record runs in a dry run"
    ymutant "land ignores bound" '(.jobs.arm.steps[] | select(.id == "land") | .if) = "steps.pin-guard.outputs.allowed == '"'true'"' && !inputs.dry-run"' "FAIL land does not wait for pin-guard"
    mutant "record marker drifts" wf '"<!-- pin-vet head=\($h) verdict=\($v) -->' '"<!-- pin-vet verdict=\($v) head=\($h) -->' "FAIL pin-guard does not honour the comment record posts"
    mutant "record posts cached" wf '[ "$cached" = false ] ||' 'true ||' "FAIL record posted a cached verdict again"
    mutant "record posts pending" wf 'case "$v" in clean | hold) ;;' 'case "$v" in clean | hold | pending) ;;' "FAIL record posted a pending verdict"
    mutant "record without a head" wf '[[ $head =~ ^[0-9a-f]{40}$ ]] || { echo "::warning::pin-vet' 'true || { echo "::warning::pin-vet' "FAIL record posted a verdict with no head"
    mutant "bound ignores the head" wf '[ "$head" = "$vhead" ] && ' '' "FAIL bound passed a PR whose head moved"
    mutant "bound ignores the queue" wf '{ [ "$queue" = true ] || [ "$mss" = CLEAN ]; }' 'true' "FAIL bound passed a vetted PR that would arm plain auto-merge"
    mutant "bound without a vet" wf 'if [ -n "$vhead" ] && ' 'if ' "FAIL bound passed when neither head could be read"
    ymutant "no Claude token check" 'del(.jobs.vet.steps[] | select(.name == "Fail closed on a missing Claude token"))' "FAIL the vet job does not fail closed on an empty Claude token"
    ymutant "Claude token check on another secret" '(.jobs.vet.steps[] | select(.name == "Fail closed on a missing Claude token") | .env.HAS_CLAUDE) = "true"' "FAIL the Claude token check does not test the secret"
    ymutant "alarm ignores vet" '.jobs.alarm.needs = ["plan", "arm", "report"]' "FAIL alarm does not watch the vet job"
    ymutant "report token writes PRs" '(.jobs.report.steps[] | select(.id == "issues-kattakath") | .with.permission-pull-requests) = "write"' "FAIL the report tokens are not issues write only"
    mutant "fork armed" plan 'and (.isCrossRepository == false) and (.isDraft == false))' 'and (.isDraft == false))' "FAIL a fork PR was armed"
    mutant "draft armed" plan 'and (.isCrossRepository == false) and (.isDraft == false))' 'and (.isCrossRepository == false))' "FAIL a draft was armed"
    mutant "null reads as same-repo" plan 'and (.isCrossRepository == false) and (.isDraft == false))' 'and (.isCrossRepository | not) and (.isDraft | not))' "FAIL a PR with null fork/draft fields was armed"
    mutant "age in the line" plan 'open over \($stuck)h:' 'open \($age)h:' "FAIL the report changed an hour later"
    mutant "query drops isCrossRepository" plan 'number isDraft isCrossRepository createdAt' 'number isDraft createdAt' "FAIL the query does not ask for isCrossRepository"
    mutant "query drops isDraft" plan 'number isDraft isCrossRepository createdAt' 'number isCrossRepository createdAt' "FAIL the query does not ask for isDraft"
    mutant "query drops the Bot id" plan ' ... on Bot { databaseId }' '' "FAIL the query does not ask for ... on Bot { databaseId }"
    mutant "any author armed" plan 'arm: (($ids | index($id)) != null and' 'arm: (true and' "FAIL another author's PR was armed"
    mutant "cancelled not failing" plan '"FAILURE","TIMED_OUT","CANCELLED",' '"FAILURE","TIMED_OUT",' "FAIL the red PR is not reported with every failing check"
    mutant "statuses ignored" plan 'else select(.state == "FAILURE" or .state == "ERROR") | .context end' 'else empty end' "FAIL the red PR is not reported with every failing check"
    mutant "fork red reported" plan '((.isCrossRepository == false) and ($roll.state' '((true) and ($roll.state' "FAIL a fork's red PR was reported as ours to fix"
    mutant "stuck ignores age" plan 'elif $age >= $stuck then' 'elif true then' "FAIL a fresh green PR was reported"
    mutant "unreadable repo skipped" plan '    report=$(jq -c --arg repo "$r" '"'"'. + [{repo: $repo, state: "problem"' '    true || report=$(jq -c --arg repo "$r" '"'"'. + [{repo: $repo, state: "problem"' "FAIL an unreadable repo is not a problem"
    mutant "one token for all" plan 'owner=${r%%/*} var="TOKEN_${owner//-/_}"' 'owner=${r%%/*} var="TOKEN_kattakath"' "FAIL a repo was queried with another owner's token"
    mutant "loose fleet line" plan '^github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)$' '^github\.com/([A-Za-z0-9-]+)/(.+)$' "FAIL a fleet list with a bad line was accepted"
    mutant "any owner" plan 'case " $OWNERS " in *" $o "*) ;; *) bad' 'case " $OWNERS " in *) ;; *) bad' "FAIL a fleet list with a unknown owner was accepted"
    mutant "empty fleet ok" plan '[ "${#repos[@]}" -gt 0 ] || bad' 'true || bad' "FAIL an empty fleet list was accepted"
    mutant "dot-dot repo ok" plan '[[ ! $n =~ ^\.+$ ]] || bad' 'true || bad' "FAIL a fleet list with a dot-dot repo was accepted"
    mutant "zero id ok" plan ' || [ "$id" = 0 ]; then' '; then' "FAIL an allowed id of 0"
  }
fi

echo "pr-steward: $pass passed, $fail failed"
[ "$fail" = 0 ]
