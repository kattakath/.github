#!/usr/bin/env bash
# actions/steward-clock/steward-clock.sh against a stub gh, plus mutation checks, plus the
# shape of its two call sites (auto-merge.yml kicks, arm-dependabot.yml ticks).
# The stub gh serves `gh run list` from "$T/runs.json" (FAKE_LIST_FAIL=1: it fails), records
# every call, and answers issue-keeper's `gh issue list` from "$T/issues.json".
# Usage: tests/steward-clock-cases.sh [script-under-test]
# shellcheck disable=SC2016 # jq and yq programs
set -u
here=$(cd "$(dirname "$0")" && pwd)
sut=${1:-$here/../actions/steward-clock/steward-clock.sh}
T=$(mktemp -d)
pass=0 fail=0
mkdir -p "$T/bin" "$T/act/steward-clock" "$T/act/issue-keeper"
# The script finds issue-keeper.sh as its sibling action, so run a copy in the same layout.
cp "$sut" "$T/act/steward-clock/steward-clock.sh"
cp "$here/../actions/issue-keeper/issue-keeper.sh" "$T/act/issue-keeper/issue-keeper.sh"
export T

cat >"$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
{ echo "$* | GH_REPO=${GH_REPO:-}" | tr "\n" " "; echo; } >>"$T/calls"
case "$1 $2" in
  "run list") [ "${FAKE_LIST_FAIL:-0}" = 1 ] && exit 1; cat "$T/runs.json" ;;
  "workflow run") [ "${FAKE_DISPATCH_FAIL:-0}" = 1 ] && exit 1; exit 0 ;;
  "issue list") cat "$T/issues.json" ;;
  "issue create") echo "https://github.com/x/y/issues/9" ;;
  "issue close" | "issue comment") exit 0 ;;
  "issue view") echo "" ;;
  "api user/"*) echo "" ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 64 ;;
esac
EOF
chmod +x "$T/bin/gh"

NOW=$(date -u -d 2027-01-02T16:00:00Z +%s 2>/dev/null || date -u -j -f %Y-%m-%dT%H:%M:%SZ 2027-01-02T16:00:00Z +%s)
export NOW
# runs <status conclusion createdAt updatedAt>...: the run list the stub serves.
runs() {
  printf '%s\n' "$@" | jq -Rsc 'split("\n") | map(select(length > 0) | split(" ")
    | {status: .[0], conclusion: (if .[1] == "-" then "" else .[1] end), createdAt: .[2], updatedAt: .[3]})' >"$T/runs.json"
}
issues() { echo "${1:-[]}" >"$T/issues.json"; }
OPEN_ISSUE='[{"number":5,"title":"PR steward has not run"}]'

# run <name> <mode> <want rc>: run the clock with the current fixtures.
run() {
  local name=$1 mode=$2 want=$3 rc
  : >"$T/calls"
  PATH="$T/bin:$PATH" MODE=$mode GH_TOKEN=x bash "$T/act/steward-clock/steward-clock.sh" >"$T/out" 2>&1
  rc=$?
  if [ "$rc" = "$want" ]; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    echo "FAIL $name: rc $rc, want $want"
    sed 's/^/  | /' "$T/out"
  fi
}
check() {
  local name=$1
  shift
  if "$@"; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    echo "FAIL $name"
  fi
}
dispatched() { grep -q '^workflow run pr-steward.yml --repo kattakath/.github --ref main -f dry-run=false' "$T/calls"; }
opened() { grep -q '^issue create.*GH_REPO=kattakath/.github $' "$T/calls"; }
closed() { grep -q '^issue close 5.*GH_REPO=kattakath/.github $' "$T/calls"; }
keeper_ran() { grep -q '^issue list' "$T/calls"; }
OLD=2027-01-02T09:43:00Z RECENT=2027-01-02T15:30:00Z

# --- kick ------------------------------------------------------------------------------------
runs "completed success $RECENT $RECENT"
issues
run "kick, idle" kick 0
check "kick did not dispatch when no run was queued or running" dispatched
check "kick touched the staleness issue (only tick does)" eval '! keeper_ran'
runs "in_progress - $RECENT $RECENT" "completed success $OLD $OLD"
run "kick, a run in progress" kick 0
check "kick dispatched while a run was in progress" eval '! dispatched'
runs "queued - $RECENT $RECENT"
run "kick, a run queued" kick 0
check "kick dispatched while a run was queued" eval '! dispatched'
runs "completed success $RECENT $RECENT"
FAKE_LIST_FAIL=1 run "kick, the run list fails" kick 1
check "kick dispatched without reading the runs" eval '! dispatched'
FAKE_DISPATCH_FAIL=1 run "kick, the dispatch fails" kick 1

# --- tick: dispatch ------------------------------------------------------------------------
runs "completed success $RECENT $RECENT"
run "tick, newest run 30 min old" tick 0
check "tick dispatched with a run 30 min old" eval '! dispatched'
runs "completed success $OLD $OLD"
issues "$OPEN_ISSUE"
run "tick, newest run 6 h old" tick 0
check "tick did not dispatch with a run 6 h old" dispatched
runs "in_progress - $OLD $OLD"
run "tick, an old run still in progress" tick 0
check "tick dispatched while a run was in progress" eval '! dispatched'
runs
issues
run "tick, no run ever" tick 0
check "tick did not dispatch with no run ever" dispatched

# --- tick: staleness issue -----------------------------------------------------------------
runs
issues
run "tick, no success ever" tick 0
check "no success ever did not open the issue in the steward repo" opened
runs "completed failure $RECENT $RECENT" "completed success $OLD $OLD"
issues
run "tick, last success 6 h ago (a recent failure)" tick 0
check "a 6 h old success did not open the issue" opened
check "the issue does not say how long" grep -q 'has succeeded for 6 h' "$T/calls"
runs "completed success $RECENT $RECENT"
issues "$OPEN_ISSUE"
run "tick, a recent success closes the issue" tick 0
check "a recent success did not close the open issue" closed
runs "completed success $RECENT $RECENT"
issues
run "tick, recent success and no issue" tick 0
check "a recent success opened an issue" eval '! opened'

# --- bad input -----------------------------------------------------------------------------
: >"$T/calls"
PATH="$T/bin:$PATH" MODE=nope GH_TOKEN=x bash "$T/act/steward-clock/steward-clock.sh" >/dev/null 2>&1
check "a bad MODE did not exit 64" test $? = 64
check "a bad MODE called gh" test ! -s "$T/calls"

# --- call sites ----------------------------------------------------------------------------
W=$here/../.github/workflows
y() { yq -r "$1" "$2"; }
clock_steps() { y '[.jobs[].steps[] | select(.uses // "" | test("^kattakath/\\.github/actions/steward-clock@[0-9a-f]{40}( |$)"))] | length' "$1"; }
for f in auto-merge arm-dependabot; do
  check "$f.yml does not call steward-clock pinned by sha" test "$(clock_steps "$W/$f.yml")" = 1
  check "$f.yml's steward-clock step is not continue-on-error" test \
    "$(y '.jobs[].steps[] | select(.uses // "" | test("steward-clock@")) | .["continue-on-error"]' "$W/$f.yml")" = true
  want="kattakath .github write write"
  [ "$f" = arm-dependabot ] || want="kattakath .github write " # a kick needs no issues
  check "$f.yml's clock token is not scoped to kattakath/.github (actions write; issues write for tick)" test \
    "$(y '.jobs[].steps[] | select(.id == "clock-token") | .with | [.owner, .repositories, .["permission-actions"], .["permission-issues"] // ""] | join(" ")' "$W/$f.yml")" \
    = "$want"
  check "$f.yml's clock token is not continue-on-error" test \
    "$(y '.jobs[].steps[] | select(.id == "clock-token") | .["continue-on-error"]' "$W/$f.yml")" = true
done
check "auto-merge.yml does not kick" test "$(y '.jobs[].steps[] | select(.uses // "" | test("steward-clock@")) | .with.mode' "$W/auto-merge.yml")" = kick
check "arm-dependabot.yml does not tick" test "$(y '.jobs[].steps[] | select(.uses // "" | test("steward-clock@")) | .with.mode' "$W/arm-dependabot.yml")" = tick
check "auto-merge.yml's kick runs on a fork or Dependabot event (no secrets there)" test \
  "$(y '.jobs.kick.if' "$W/auto-merge.yml")" \
  = "github.event.pull_request.head.repo.full_name == github.repository && github.actor != 'dependabot[bot]'"

# --- mutants: each guard removed must fail a case above --------------------------------------
if [ -z "${PIN_X:-}" ]; then
  mutant() { # mutant <name> <sed expression>
    local m="$T/mutant.sh" out
    sed -e "$2" "$sut" >"$m"
    if cmp -s "$m" "$sut"; then fail=$((fail + 1)); echo "FAIL mutant '$1': the sed changed nothing"; return; fi
    bash -n "$m" 2>/dev/null || { fail=$((fail + 1)); echo "FAIL mutant '$1': it does not parse"; return; }
    out=$(PIN_X=1 bash "$0" "$m" 2>&1 | tail -1)
    case "$out" in *" 0 failed") fail=$((fail + 1)); echo "FAIL mutant '$1' survived" ;; *) pass=$((pass + 1)) ;; esac
  }
  mutant "no busy check" 's/if \[ "\$busy" = true \]; then/if false; then/'
  mutant "tick always dispatches" 's/elif \[ \$((now - newest)) -ge/elif [ 0 -le/'
  mutant "no staleness issue" 's/^\[ "\$MODE" = tick \] || exit 0$/exit 0/'
  mutant "never stale" 's/-ge \$((STALE_HOURS \* 3600))/-ge 999999999/'
  mutant "list failure ignored" 's/|| { echo "::error::steward-clock: could not list \$WORKFLOW runs"; exit 1; }/|| runs="[]"/'
  mutant "dispatch failure ignored" 's/    { echo "::error::steward-clock: could not dispatch \$WORKFLOW"; exit 1; }/    true/'
  mutant "issue in the caller repo" 's/ GH_REPO=\$STEWARD_REPO \\$/ \\/'
  mutant "no MODE check" 's/^case "\$MODE" in kick | tick) ;; \*) .*esac$/:/'
fi

echo "steward-clock: $pass passed, $fail failed"
[ "$fail" = 0 ]
