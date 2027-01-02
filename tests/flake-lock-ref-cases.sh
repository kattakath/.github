#!/usr/bin/env bash
# update-flake-lock.yml's `ref` input: a caller that does not set it gets the checkout it
# had (checkout's own default, the trigger commit); set, checkout takes it; and the
# `ref-check` step, extracted with yq, passes on a branch and refuses a detached checkout
# (create-pull-request v8.1.1 throws on one with no base). Plus mutation checks.
# No token, no network.
# Usage: tests/flake-lock-ref-cases.sh [workflow-file]   (env YQ: a yq v4 binary, default `yq`)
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
eq() { [ "$1" = "$2" ] || { echo "  got: $1" >&2; return 1; }; }
check() { # check <name> <command...>: pass when the command succeeds
  local name=$1
  shift
  if "$@"; then ok; else bad "$name"; fi
}

# ---- Part 1: shape ---------------------------------------------------------------------
# shellcheck disable=SC2016 # yq expressions and ${{ }} literals, not shell
{
  check "ref default is not empty" eq "$("$yq" '.on.workflow_call.inputs.ref.default' "$wf")" ""
  check "ref is required" eq "$("$yq" '.on.workflow_call.inputs.ref.required' "$wf")" false
  check "ref is not a string" eq "$("$yq" '.on.workflow_call.inputs.ref.type' "$wf")" string
  check "the checkout does not pass inputs.ref" eq \
    "$("$yq" '.jobs.lockfile.steps[] | select((.uses // "") | test("^actions/checkout@")) | .with.ref' "$wf")" '${{ inputs.ref }}'
  check "there is not exactly one checkout" eq \
    "$("$yq" '[.jobs.lockfile.steps[] | select((.uses // "") | test("^actions/checkout@"))] | length' "$wf")" 1
  check "ref-check is not gated on a set ref" eq \
    "$("$yq" '.jobs.lockfile.steps[] | select(.id == "ref-check") | .if' "$wf")" "inputs.ref != ''"
  check "ref-check does not come right after the checkout" eq \
    "$("$yq" '[.jobs.lockfile.steps[] | (.id // .uses // .name)] | map(sub("@.*"; "")) | join(" ")' "$wf" | grep -o 'actions/checkout [^ ]*')" \
    "actions/checkout ref-check"
  check "the update step sets a base (it must follow the checked-out branch)" eq \
    "$("$yq" '.jobs.lockfile.steps[] | select(.id == "update") | .with.base // "none"' "$wf")" none
  check "a step other than checkout and ref-check reads inputs.ref" eq \
    "$("$yq" '[.jobs.lockfile.steps[] | select(.id != "ref-check" and ((.uses // "") | test("^actions/checkout@") | not)) | .. | select(tag == "!!str") | select(test("inputs\\.ref\\b"))] | length' "$wf")" 0
  check "the caller example does not show ref" grep -qE '^#         # ref: main' "$wf"
}

# ---- Part 2: the ref-check block -------------------------------------------------------
"$yq" '.jobs.lockfile.steps[] | select(.id == "ref-check") | .run' "$wf" >"$t/ref.sh"
check "no ref-check block" test -s "$t/ref.sh"
g="$t/repo"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
git init -q -b main "$g"
git -C "$g" commit -q --allow-empty -m one
run_ref() { # run_ref <want pass|fail> <name> [grep text the log must hold]
  local got=fail
  if (cd "$g" && REF=main TRIGGER_SHA=abc bash "$t/ref.sh" >"$t/log" 2>&1); then got=pass; fi
  if [ "$got" != "$1" ]; then
    bad "$2: want $1, got $got"
    sed 's/^/  | /' "$t/log"
  elif [ -n "${3:-}" ] && ! grep -qF -- "$3" "$t/log"; then
    bad "$2: log lacks '$3'"
  else ok; fi
}
run_ref pass "on a branch" "ref: on main at $(git -C "$g" rev-parse HEAD) (trigger sha abc)"
git -C "$g" checkout -q --detach
run_ref fail "detached (a sha ref)" "checked out a commit, not a branch"

# ---- Part 3: mutants -------------------------------------------------------------------
if [ -z "${1:-}" ]; then
  # mutant <what> <literal text in the file> <replacement> <FAIL text it must produce>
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
  # shellcheck disable=SC2016 # literal workflow text, not shell
  {
    mutant "detached accepted" 'if ! branch=$(git symbolic-ref -q --short HEAD); then' 'if ! branch=$(git rev-parse --short HEAD); then' 'FAIL detached (a sha ref): want fail'
    mutant "checkout ignores ref" '          ref: ${{ inputs.ref }}' '          ref: ""' 'FAIL the checkout does not pass inputs.ref'
    ymutant "ref defaults to main" '.on.workflow_call.inputs.ref.default = "main"' 'FAIL ref default is not empty'
    ymutant "the update step given a base" '(.jobs.lockfile.steps[] | select(.id == "update") | .with.base) = "main"' 'FAIL the update step sets a base'
    ymutant "ref-check moved after the bump" '.jobs.lockfile.steps |= ([.[] | select(.id != "ref-check")] + [.[] | select(.id == "ref-check")])' 'FAIL ref-check does not come right after the checkout'
    ymutant "another step reads inputs.ref" '(.jobs.lockfile.steps[] | select(.id == "updatable-inputs") | .env.SNEAK) = "${{ inputs.ref }}"' 'FAIL a step other than checkout and ref-check reads inputs.ref'
    ymutant "a second checkout" '.jobs.lockfile.steps += [{"uses": "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"}]' 'FAIL there is not exactly one checkout'
    ymutant "ref made required" '.on.workflow_call.inputs.ref.required = true' 'FAIL ref is required'
    ymutant "ref made a boolean" '.on.workflow_call.inputs.ref.type = "boolean"' 'FAIL ref is not a string'
    mutant "caller example line dropped" '#         # ref: main' '#         #' 'FAIL the caller example does not show ref'
    mutant "ref-check always runs" "if: inputs.ref != ''" 'if: always()' 'FAIL ref-check is not gated on a set ref'
  }
fi

echo "flake-lock-ref: $pass passed, $fail failed"
[ "$fail" = 0 ]
