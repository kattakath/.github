#!/usr/bin/env bash
# update-flake-lock.yml's two-lane inputs (inputs-include, branch, land): what a caller that
# sets none of them gets, and what the input-list step computes, plus mutation checks.
# No token, no network.
#
# Part 1 reads the workflow with yq: the defaults keep the one-lane job (every root input,
# the action's own branch name, `land` on), `branch` reaches the update action, and `land`
# gates the land step. Part 2 runs the `updatable-inputs` step's `run:` block, extracted
# with yq, against a fixture flake.lock.
# Usage: tests/flake-lock-lanes-cases.sh [block-file]   (env YQ: a yq v4 binary, default `yq`)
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

# ---- Part 1: a caller that sets none of the new inputs gets the one-lane job ----------
part1() { # part1 <workflow file>
  local w=$1
  # shellcheck disable=SC2016 # yq expressions, not shell
  {
    check "inputs-include default is not empty" eq "$("$yq" '.on.workflow_call.inputs.inputs-include.default' "$w")" ""
    check "inputs-include is required" eq "$("$yq" '.on.workflow_call.inputs.inputs-include.required' "$w")" false
    check "branch default is not the action's own" eq "$("$yq" '.on.workflow_call.inputs.branch.default' "$w")" update_flake_lock_action
    check "land default is not true" eq "$("$yq" '.on.workflow_call.inputs.land.default' "$w")" true
    check "land is not a boolean" eq "$("$yq" '.on.workflow_call.inputs.land.type' "$w")" boolean
    check "the update step does not pass inputs.branch" eq \
      "$("$yq" '.jobs.lockfile.steps[] | select(.id == "update") | .with.branch' "$w")" '${{ inputs.branch }}'
    check "the land step is not gated on inputs.land" eq \
      "$("$yq" '.jobs.finish.steps[] | select(.id == "land") | .if' "$w")" \
      "inputs.land && needs.lockfile.result == 'success' && needs.lockfile.outputs.pr-number != '' && contains(fromJSON('[\"success\",\"skipped\"]'), needs.pre-land.result)"
    check "the input-list step does not read inputs-include" eq \
      "$("$yq" '.jobs.lockfile.steps[] | select(.id == "updatable-inputs") | .env.INCLUDE' "$w")" '${{ inputs.inputs-include }}'
  }
}
if [ -z "${1:-}" ]; then
  part1 "$wf"
  "$yq" '.jobs.lockfile.steps[] | select(.id == "updatable-inputs") | .run' "$wf" >"$t/list.sh"
  block="$t/list.sh"
  check "no updatable-inputs block in update-flake-lock.yml" test -s "$block"
elif [ "${LANES_YAML_MUTANT:-}" = 1 ]; then
  part1 "$1"
  echo "lanes: $pass passed, $fail failed"
  [ "$fail" = 0 ]
  exit
else
  block=$1
fi

# ---- Part 2: the input list ----------------------------------------------------------
mkdir -p "$t/job"
cat >"$t/job/flake.lock" <<'EOF'
{"root": "root", "version": 7, "nodes": {
  "root": {"inputs": {"nixpkgs": "nixpkgs", "home-manager": "home-manager",
                      "marketplace-a": "marketplace-a", "marketplace-b": "marketplace-b"}},
  "nixpkgs": {}, "home-manager": {}, "marketplace-a": {}, "marketplace-b": {}}}
EOF
# list <name> <exclude> <include> <want list>: the step's `list=` output
list() {
  local name=$1 got
  : >"$t/out.gh"
  (cd "$t/job" && GITHUB_OUTPUT="$t/out.gh" EXCLUDE=$2 INCLUDE=$3 bash "$block") >"$t/out" 2>&1 ||
    { bad "$name: the step failed"; sed 's/^/  | /' "$t/out"; return; }
  got=$(sed -n 's/^list=//p' "$t/out.gh")
  if [ "$got" = "$4" ]; then ok; else bad "$name: list '$got', want '$4'"; fi
}

list "nothing set: every root input" "" "" "home-manager marketplace-a marketplace-b nixpkgs"
list "exclude only: the armed lane" "marketplace-a marketplace-b" "" "home-manager nixpkgs"
list "include only: the human-review lane" "" "marketplace-a marketplace-b" "marketplace-a marketplace-b"
list "include minus exclude" "marketplace-b" "marketplace-a marketplace-b" "marketplace-a"
list "include with extra spaces" "" "  marketplace-a   " "marketplace-a"
list "include of an unknown name only" "" "nope" ""
check "an unknown include name did not warn" grep -qF "has no root input 'nope'" "$t/out"
list "include of a known and an unknown name" "" "nope nixpkgs" "nixpkgs"
list "include of a prefix is not a match" "" "marketplace" ""

# Mutation checks: each guard, removed, MUST fail its case, or the case proves nothing.
mutant() { # mutant <what> <sed expression> <FAIL line it must produce>
  sed "$2" "$block" >"$t/mutant.sh"
  if cmp -s "$block" "$t/mutant.sh"; then bad "mutation ($1): the text was not found"
  elif LANES_MUTANT=1 bash "$0" "$t/mutant.sh" | grep -qF -- "$3"; then ok
  else bad "mutation ($1): the mutant passed the case meant to catch it"; fi
}
ymutant() { # ymutant <what> <yq expression> <FAIL line it must produce>
  "$yq" "$2" "$wf" >"$t/mutant.yml"
  if cmp -s "$wf" "$t/mutant.yml"; then bad "mutation ($1): the yq edit changed nothing"
  elif LANES_YAML_MUTANT=1 bash "$0" "$t/mutant.yml" | grep -qF -- "$3"; then ok
  else bad "mutation ($1): the mutant passed the case meant to catch it"; fi
}
if [ -z "${LANES_MUTANT:-}${LANES_YAML_MUTANT:-}" ]; then
  # shellcheck disable=SC2016 # sed and yq expressions over workflow text
  {
    mutant "include ignored" 's/(($only | length) == 0 or ($only | index($k) != null))/true/' 'FAIL include only: the human-review lane'
    mutant "empty include means none" 's/($only | length) == 0 or //' 'FAIL nothing set: every root input'
    mutant "include drops exclude" 's/(\$skip | index(\$k) | not)/true/' 'FAIL include minus exclude'
    mutant "no unknown-name warning" 's/echo "::warning::inputs-include.*$/:/' 'FAIL an unknown include name did not warn'
    ymutant "land not gated" '(.jobs.finish.steps[] | select(.id == "land") | .if) = "steps.update.outputs.pull-request-number != '"''"'"' 'FAIL the land step is not gated on inputs.land'
    ymutant "branch not passed" 'del(.jobs.lockfile.steps[] | select(.id == "update") | .with.branch)' 'FAIL the update step does not pass inputs.branch'
    ymutant "land off by default" '.on.workflow_call.inputs.land.default = false' 'FAIL land default is not true'
  }
fi

echo "lanes: $pass passed, $fail failed"
[ "$fail" = 0 ]
