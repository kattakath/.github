#!/usr/bin/env bash
# update-flake-lock.yml's optional pre-land steps (pre-land-fetch, pre-land, pre-land-push):
# what a caller that sets nothing gets, where the App token may and may not go, and what the
# steps' scripts do, plus mutation checks. No token, no network.
#
# Part 1 reads the workflow with yq: the inputs default to the old behaviour (runner
# ubuntu-24.04, no command), the three steps are gated on pre-land-run and sit between
# `update` and `land`, the command's step has NO App token in its env, nix.conf gets no App
# token, and the checkout does not persist credentials. Part 2 runs the three steps' `run:`
# blocks, extracted with yq, in order, in a clone of a local bare repo whose bump branch plays
# the PR's head; a stub gh answers `pr view` (the head branch) and `api users/<slug>[bot]`.
# Usage: tests/pre-land-cases.sh [workflow-file]   (env YQ: a yq v4 binary, default `yq`)
set -u
here=$(cd "$(dirname "$0")" && pwd)
wf=${1:-$here/../.github/workflows/update-flake-lock.yml}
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
gate="inputs.pre-land-run != '' && steps.update.outputs.pull-request-number != ''"

# ---- Part 1: shape ---------------------------------------------------------------------
# shellcheck disable=SC2016 # yq expressions and ${{ }} literals, not shell
{
  check "runs-on default is not ubuntu-24.04" eq "$("$yq" '.on.workflow_call.inputs.runs-on.default' "$wf")" ubuntu-24.04
  check "the job does not read inputs.runs-on" eq "$("$yq" '.jobs.lockfile.runs-on' "$wf")" '${{ inputs.runs-on }}'
  check "pre-land-run default is not empty" eq "$("$yq" '.on.workflow_call.inputs.pre-land-run.default' "$wf")" ""
  check "pre-land-run is required" eq "$("$yq" '.on.workflow_call.inputs.pre-land-run.required' "$wf")" false
  check "pre-land-commit-msg is required" eq "$("$yq" '.on.workflow_call.inputs.pre-land-commit-msg.required' "$wf")" false
  for s in pre-land-fetch pre-land pre-land-push; do
    check "the $s step is not gated on pre-land-run" eq \
      "$("$yq" ".jobs.lockfile.steps[] | select(.id == \"$s\") | .if" "$wf")" "$gate"
  done
  check "the pre-land steps are not right between update and land" eq \
    "$("$yq" '[.jobs.lockfile.steps[].id | select(. != null)] | join(" ")' "$wf")" \
    "app-token ref-check updatable-inputs update pre-land-fetch pre-land pre-land-push land"
  check "a step other than the pre-land ones reads a new input" eq \
    "$("$yq" '[.jobs.lockfile.steps[] | select((.id // "") | test("^pre-land") | not) | .. | select(tag == "!!str") | select(test("inputs\\.(pre-land|runs-on)"))] | length' "$wf")" 0
  # The token boundary: the caller's command runs in a step whose env holds the command only.
  check "the command's step env is not exactly PRE_LAND_RUN" eq \
    "$("$yq" '.jobs.lockfile.steps[] | select(.id == "pre-land") | .env | keys | join(" ")' "$wf")" PRE_LAND_RUN
  check "the command's step reads a token or secret" eq \
    "$("$yq" '[.jobs.lockfile.steps[] | select(.id == "pre-land") | .. | select(tag == "!!str") | select(test("steps\\.app-token|secrets\\.|github\\.token|GH_TOKEN|GITHUB_TOKEN"))] | length' "$wf")" 0
  check "a workflow- or job-level env exists (every step would inherit it)" eq \
    "$("$yq" '((.env // {}) | length) + ((.jobs.lockfile.env // {}) | length)' "$wf")" 0
  check "the set of steps that hold the App token or a secret changed" eq \
    "$("$yq" '[.jobs.lockfile.steps[] | select([.. | select(tag == "!!str") | select(test("steps\\.app-token\\.outputs\\.token|secrets\\."))] | length > 0) | (.id // .uses // .name)] | join(" ")' "$wf")" \
    "Fail closed on a missing App key app-token actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 update pre-land-fetch pre-land-push land Heartbeat ping"
  check "a step writes GITHUB_ENV, GITHUB_PATH or nix.conf (a way into later steps)" eq \
    "$("$yq" '[.jobs.lockfile.steps[].run // "" | select(test("GITHUB_ENV|GITHUB_PATH|nix\\.conf"))] | length' "$wf")" 0
  check "nix.conf gets the App token" eq \
    "$("$yq" '[.jobs.lockfile.steps[] | select((.uses // "") | test("^cachix/install-nix-action@")) | .. | select(tag == "!!str") | select(test("app-token|access-tokens|github_access_token"))] | length' "$wf")" 0
  check "install-nix-action is gone (the nix.conf check would be vacuous)" eq \
    "$("$yq" '[.jobs.lockfile.steps[] | select((.uses // "") | test("^cachix/install-nix-action@"))] | length' "$wf")" 1
  check "the checkout persists credentials" eq \
    "$("$yq" '.jobs.lockfile.steps[] | select((.uses // "") | test("^actions/checkout@")) | .with.persist-credentials' "$wf")" false
}
for s in pre-land-fetch pre-land pre-land-push; do
  "$yq" ".jobs.lockfile.steps[] | select(.id == \"$s\") | .run" "$wf" >"$t/$s.sh"
  check "no $s block in the workflow" test -s "$t/$s.sh"
done

# ---- Part 2: the steps' scripts, run in order --------------------------------------------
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
# run <name> <want-exit> <command>: the three steps as the runner runs them, each with only
# the env its `env:` declares, stopping at the first failure (a failed step skips the rest).
run() {
  local name=$1 want=$2 got
  fresh
  : >"$t/log"
  : >"$t/gho"
  (
    cd "$t/job" || exit 99
    LOG="$t/log" PATH="$t/bin:$PATH" GITHUB_OUTPUT="$t/gho" GH_TOKEN=tok-not-real GH_REPO=o/r PR_NUMBER=7 \
      bash -e "$t/pre-land-fetch.sh" || exit
    PRE_LAND_RUN="$3" bash -e "$t/pre-land.sh" || exit
    LOG="$t/log" PATH="$t/bin:$PATH" GH_TOKEN=tok-not-real GH_REPO=o/r APP_SLUG=ci-bot \
      BRANCH="$(sed -n 's/^branch=//p' "$t/gho")" PRE_LAND_COMMIT_MSG="pkgs: follow the bump" \
      bash -e "$t/pre-land-push.sh"
  ) >"$t/out" 2>&1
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

# A command that switches branch must not get some other commit pushed to the PR.
# (a new branch off the PR's head: without the check, its push would fast-forward and land)
run "the command leaves the PR's branch" 1 'git checkout -q -b other; echo x > sdk.pin'
check "a command off the PR's branch still pushed" same

# ---- Part 3: mutants ---------------------------------------------------------------------
if [ -z "${1:-}" ]; then
  # mutant <what> <literal text in the workflow> <replacement> <FAIL text it must produce>
  mutant() {
    OLD=$2 NEW=$3 awk '{ i = index($0, ENVIRON["OLD"]); if (i) { $0 = substr($0, 1, i - 1) ENVIRON["NEW"] substr($0, i + length(ENVIRON["OLD"])); hit = 1 } print } END { exit !hit }' \
      "$wf" >"$t/m.yml" || { bad "mutation ($1): text not found"; return; }
    if bash "$0" "$t/m.yml" 2>/dev/null | grep -qF -- "$4"; then ok; else bad "mutation ($1): the mutant passed"; fi
  }
  ymutant() { # ymutant <what> <yq edit> <FAIL text it must produce>
    "$yq" "$2" "$wf" >"$t/m.yml"
    if [ "$("$yq" -o=json '.' "$t/m.yml")" = "$("$yq" -o=json '.' "$wf")" ]; then bad "mutation ($1): the yq edit changed nothing"; return; fi
    if bash "$0" "$t/m.yml" 2>/dev/null | grep -qF -- "$3"; then ok; else bad "mutation ($1): the mutant passed"; fi
  }
  # shellcheck disable=SC2016 # literal workflow text and yq, not shell
  {
    ymutant "the command's step gets the token" '(.jobs.lockfile.steps[] | select(.id == "pre-land") | .env.GH_TOKEN) = "${{ steps.app-token.outputs.token }}"' "FAIL the command's step env is not exactly PRE_LAND_RUN"
    ymutant "the command's step reads a secret inline" '(.jobs.lockfile.steps[] | select(.id == "pre-land") | .run) = "T=${{ secrets.app-private-key }} bash -c \"$PRE_LAND_RUN\""' "FAIL the command's step reads a token or secret"
    ymutant "nix.conf gets the App token back" '(.jobs.lockfile.steps[] | select((.uses // "") | test("^cachix/install-nix-action@")) | .with.extra_nix_config) += "access-tokens = github.com=${{ steps.app-token.outputs.token }}\n"' 'FAIL nix.conf gets the App token'
    ymutant "checkout persists credentials" '(.jobs.lockfile.steps[] | select((.uses // "") | test("^actions/checkout@")) | .with.persist-credentials) = true' 'FAIL the checkout persists credentials'
    ymutant "the command step ungated" '(.jobs.lockfile.steps[] | select(.id == "pre-land") | .if) = "always()"' 'FAIL the pre-land step is not gated on pre-land-run'
    ymutant "the push step moved after land" '.jobs.lockfile.steps |= ([.[] | select(.id != "pre-land-push")] + [.[] | select(.id == "pre-land-push")])' 'FAIL the pre-land steps are not right between update and land'
    ymutant "another step reads pre-land-run" '(.jobs.lockfile.steps[] | select(.id == "updatable-inputs") | .env.SNEAK) = "${{ inputs.pre-land-run }}"' 'FAIL a step other than the pre-land ones reads a new input'
    ymutant "a job-level env with the secret" '.jobs.lockfile.env.K = "${{ secrets.app-private-key }}"' 'FAIL a workflow- or job-level env exists'
    ymutant "a workflow-level env with the token" '.env.K = "${{ steps.app-token.outputs.token }}"' 'FAIL a workflow- or job-level env exists'
    ymutant "a new step exports the token via GITHUB_ENV" '.jobs.lockfile.steps |= [.[0], .[1], {"env": {"T": "${{ steps.app-token.outputs.token }}"}, "run": "echo \"T=$T\" >> \"$GITHUB_ENV\""}] + .[2:]' 'FAIL the set of steps that hold the App token or a secret changed'
    ymutant "a token-less step writes GITHUB_PATH" '.jobs.lockfile.steps |= [.[0], {"run": "echo /tmp/x >> \"$GITHUB_PATH\""}] + .[1:]' 'FAIL a step writes GITHUB_ENV, GITHUB_PATH or nix.conf'
    ymutant "a step appends to nix.conf" '.jobs.lockfile.steps |= [.[0], {"run": "echo x | sudo tee -a /etc/nix/nix.conf"}] + .[1:]' 'FAIL a step writes GITHUB_ENV, GITHUB_PATH or nix.conf'
    ymutant "the fetch step ungated" '(.jobs.lockfile.steps[] | select(.id == "pre-land-fetch") | .if) = "always()"' 'FAIL the pre-land-fetch step is not gated on pre-land-run'
    ymutant "the push step ungated" '(.jobs.lockfile.steps[] | select(.id == "pre-land-push") | .if) = "always()"' 'FAIL the pre-land-push step is not gated on pre-land-run'
    ymutant "install-nix-action dropped" 'del(.jobs.lockfile.steps[] | select((.uses // "") | test("^cachix/install-nix-action@")))' 'FAIL install-nix-action is gone'
    mutant "the fetch persists the header" 'git checkout -q -B "$branch" FETCH_HEAD' 'git checkout -q -B "$branch" FETCH_HEAD; git config http.https://github.com/.extraheader "AUTHORIZATION: basic $b64"' 'FAIL the token was written to .git/config'
    mutant "no fetch of the PR branch" 'git checkout -q -B "$branch" FETCH_HEAD' ':' 'FAIL the command changes the tree'
    mutant "bot identity not exported (env wins)" 'export GIT_AUTHOR_NAME="${APP_SLUG}[bot]"' ': GIT_AUTHOR_NAME="${APP_SLUG}[bot]"' "FAIL the commit is not by the App's bot"
    mutant "no change check" 'if [ -z "$(git status --porcelain)" ]' 'if false' 'FAIL the command changes nothing'
    mutant "no branch check" '[ "$(git symbolic-ref -q --short HEAD)" = "$branch" ] ||' 'true ||' "FAIL the command leaves the PR's branch"
  }
fi

echo "pre-land: $pass passed, $fail failed"
[ "$fail" = 0 ]
