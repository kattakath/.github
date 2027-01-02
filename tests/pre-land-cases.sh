#!/usr/bin/env bash
# update-flake-lock.yml's optional `pre-land` step: what a caller that sets nothing gets, and
# what the step's own script does, plus mutation checks. No token, no network.
#
# Part 1 reads the workflow with yq: the new inputs default to the old behaviour (runner
# ubuntu-24.04, no command), the step is gated on pre-land-run != '', and it sits between
# `update` and `land`. Part 2 runs the step's `run:` block, extracted with yq, in a clone of
# a local bare repo whose bump branch plays the PR's head; a stub gh answers `pr view` (the
# head branch name) and `api users/<slug>[bot]` (the bot's id).
# Usage: tests/pre-land-cases.sh [block-file]   (env YQ: a yq v4 binary, default `yq`)
set -u
here=$(cd "$(dirname "$0")" && pwd)
wf="$here/../.github/workflows/update-flake-lock.yml"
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

# ---- Part 1: a caller that sets none of the new inputs gets today's job ---------------
if [ -z "${1:-}" ]; then
  # shellcheck disable=SC2016 # yq expressions, not shell
  {
    check "runs-on default is not ubuntu-24.04" eq "$("$yq" '.on.workflow_call.inputs.runs-on.default' "$wf")" ubuntu-24.04
    check "the job does not read inputs.runs-on" eq "$("$yq" '.jobs.lockfile.runs-on' "$wf")" '${{ inputs.runs-on }}'
    check "pre-land-run default is not empty" eq "$("$yq" '.on.workflow_call.inputs.pre-land-run.default' "$wf")" ""
    check "pre-land-run is required" eq "$("$yq" '.on.workflow_call.inputs.pre-land-run.required' "$wf")" false
    check "pre-land-commit-msg is required" eq "$("$yq" '.on.workflow_call.inputs.pre-land-commit-msg.required' "$wf")" false
    check "the pre-land step is not gated on pre-land-run" eq \
      "$("$yq" '.jobs.lockfile.steps[] | select(.id == "pre-land") | .if' "$wf")" \
      "inputs.pre-land-run != '' && steps.update.outputs.pull-request-number != ''"
    check "the pre-land step is not right between update and land" eq \
      "$("$yq" '[.jobs.lockfile.steps[].id | select(. != null)] | join(" ")' "$wf")" \
      "app-token ref-check updatable-inputs update pre-land land"
    check "a step other than pre-land reads a new input" eq \
      "$("$yq" '[.jobs.lockfile.steps[] | select(.id != "pre-land") | .. | select(tag == "!!str") | select(test("inputs\.(pre-land|runs-on)"))] | length' "$wf")" 0
  }
  "$yq" '.jobs.lockfile.steps[] | select(.id == "pre-land") | .run' "$wf" >"$t/pre-land.sh"
  block="$t/pre-land.sh"
  check "no pre-land block in update-flake-lock.yml" test -s "$block"
else
  block=$1
fi

# ---- Part 2: the step's script --------------------------------------------------------
mkdir -p "$t/bin"
cat >"$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >> "$LOG"
case "$1 $2" in
  "pr view") echo update_flake_lock_action ;;
  "api users/ci-bot[bot]") echo 123 ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 64 ;;
esac
EOF
chmod +x "$t/bin/gh"
export GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

# fresh: a bare origin with main and the bump branch one commit ahead; the job's checkout
# is back on main, as create-pull-request leaves it.
fresh() {
  rm -rf "$t/origin.git" "$t/job"
  git init -q --bare -b main "$t/origin.git"
  git init -q -b main "$t/job"
  (cd "$t/job" && echo 1 >flake.lock && git add -A && git commit -q -m init &&
    git remote add origin "$t/origin.git" && git push -q origin main &&
    git checkout -q -b update_flake_lock_action && echo 2 >flake.lock && git commit -q -am bump &&
    git push -q origin update_flake_lock_action && git checkout -q main)
  before=$(git -C "$t/origin.git" rev-parse update_flake_lock_action)
}
# run <name> <want-exit> <command>
run() {
  local name=$1 want=$2 got
  fresh
  : >"$t/log"
  (cd "$t/job" && LOG="$t/log" PATH="$t/bin:$PATH" GH_TOKEN=tok-not-real GH_REPO=o/r PR_NUMBER=7 \
    APP_SLUG=ci-bot PRE_LAND_RUN="$3" PRE_LAND_COMMIT_MSG="pkgs: follow the bump" \
    bash "$block") >"$t/out" 2>&1
  got=$?
  after=$(git -C "$t/origin.git" rev-parse update_flake_lock_action)
  if [ "$got" = "$want" ]; then ok; else
    bad "$name: exit $got, want $want"
    sed 's/^/  | /' "$t/out"
  fi
}
moved() { [ "$after" != "$before" ]; }
same() { [ "$after" = "$before" ]; }

# A change: one commit on the PR's branch, by the App's bot, with the given message.
run "the command changes the tree" 0 'echo synced > sdk.pin'
check "the change was not pushed to the PR's branch" moved
check "the push was not a fast-forward" git -C "$t/origin.git" merge-base --is-ancestor "$before" "$after"
check "the commit is not by the App's bot" eq "$(git -C "$t/origin.git" log -1 --format='%an <%ae>' update_flake_lock_action)" \
  'ci-bot[bot] <123+ci-bot[bot]@users.noreply.github.com>'
check "the commit message is not pre-land-commit-msg" eq "$(git -C "$t/origin.git" log -1 --format=%s update_flake_lock_action)" 'pkgs: follow the bump'
check "the command did not run on the PR's branch" eq "$(git -C "$t/origin.git" show update_flake_lock_action:flake.lock)" 2
check "the token was written to .git/config" sh -c "! grep -qi extraheader '$t/job/.git/config'"

# No change: nothing is committed or pushed.
run "the command changes nothing" 0 'true'
check "an unchanged tree was pushed" same
check "an unchanged tree did not say so" grep -q 'no change, nothing pushed' "$t/out"

# A failing command fails the step, so `land` never arms a PR the hook could not finish.
run "the command fails" 1 'echo half > sdk.pin; exit 1'
check "a failed command still pushed" same

# The caller's command never sees the App token.
# shellcheck disable=SC2016 # the command is expanded by the step, not here
run "the command reads GH_TOKEN" 0 '[ -z "${GH_TOKEN:-}" ] || { echo leaked > leak; exit 9; }'
check "the token reached the command" same

# Mutation checks: each guard, removed, MUST fail its case, or the case proves nothing.
mutant() { # mutant <what> <sed expression> <FAIL line it must produce>
  sed "$2" "$block" >"$t/mutant.sh"
  if cmp -s "$block" "$t/mutant.sh"; then bad "mutation ($1): the text was not found"
  elif PRE_LAND_MUTANT=1 bash "$0" "$t/mutant.sh" | grep -qF -- "$3"; then ok
  else bad "mutation ($1): the mutant passed the case meant to catch it"; fi
}
if [ -z "${PRE_LAND_MUTANT:-}" ]; then
  # shellcheck disable=SC2016 # sed expressions over script text
  {
    mutant "the command sees the token" 's/env -u GH_TOKEN //' 'FAIL the command reads GH_TOKEN'
    mutant "no fetch of the PR branch" 's/git checkout -q -B "$branch" FETCH_HEAD/:/' "FAIL the command changes the tree"
    mutant "bot identity via -c user.* (env wins)" 's/^git commit -q -m/git -c user.name=x commit -q -m/; s/^export GIT_AUTHOR_NAME=.*$/:/' 'FAIL the commit is not by the App'"'"'s bot'
    mutant "no change check" 's/if \[ -z "$(git status --porcelain)" \]/if false/' 'FAIL the command changes nothing'
  }
fi

echo "pre-land: $pass passed, $fail failed"
[ "$fail" = 0 ]
