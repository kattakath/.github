#!/usr/bin/env bash
# plugin-ci.yml: its two pins have one home each and the right shape, the caller surface is
# the two inputs, permissions are contents: read, and the `base` step picks the right diff
# base per event (skipping, not failing, when there is none). Part 1 reads the workflow with
# yq; part 2 runs the `base` and CLI-pin blocks, extracted with yq; part 3 mutates one guard
# at a time and proves a case catches it. No token, no network.
# Usage: tests/plugin-ci-cases.sh [workflows-dir]   (env YQ: a yq v4 binary, default `yq`)
set -u
here=$(cd "$(dirname "$0")" && pwd)
wf=${1:-$here/../.github/workflows}
f="$wf/plugin-ci.yml"
yq=${YQ:-yq}
t=$(mktemp -d)
pass=0 fail=0
ok() { pass=$((pass + 1)); }
bad() {
  fail=$((fail + 1))
  echo "FAIL $1"
}
eq() { [ "$1" = "$2" ] || { echo "  got: $1" >&2; return 1; }; }
re() { [[ "$1" =~ $2 ]] || { echo "  got: $1" >&2; return 1; }; } # re <value> <ERE>: whole-string match
check() { # check <name> <command...>: pass when the command succeeds
  local name=$1
  shift
  if "$@"; then ok; else bad "$name"; fi
}
sha40='^[0-9a-f]{40}$'
nl=$'\n'

# ---- Part 1: shape ---------------------------------------------------------------------
# shellcheck disable=SC2016 # yq expressions and ${{ }} literals, not shell
{
  check "only workflow_call triggers it" eq "$("$yq" '.on | keys | join(" ")' "$f")" workflow_call
  check "the inputs are not exactly root and marketplace-path" eq \
    "$("$yq" '.on.workflow_call.inputs | keys | join(" ")' "$f")" "root marketplace-path"
  check "it takes secrets" eq "$("$yq" '.on.workflow_call.secrets // "none"' "$f")" none
  check "root does not default to ." eq "$("$yq" '.on.workflow_call.inputs.root.default' "$f")" .
  check "marketplace-path does not default to .claude-plugin/marketplace.json" eq \
    "$("$yq" '.on.workflow_call.inputs.marketplace-path.default' "$f")" .claude-plugin/marketplace.json
  check "workflow permissions are not contents: read" eq "$("$yq" -o=json -I=0 '.permissions' "$f")" '{"contents":"read"}'
  for j in validate version-bump; do
    check "$j: job permissions are not contents: read" eq "$("$yq" -o=json -I=0 ".jobs.\"$j\".permissions" "$f")" '{"contents":"read"}'
    check "$j: the job has an if: (a caller's gate expects it to run)" eq "$("$yq" ".jobs.\"$j\".if // \"none\"" "$f")" none
  done
  check "the jobs are not validate and version-bump" eq "$("$yq" '.jobs | keys | join(" ")' "$f")" "validate version-bump"
  cli=$("$yq" '.env.CLAUDE_CLI_VERSION' "$f")
  check "CLAUDE_CLI_VERSION is not a pinned X.Y.Z" re "$cli" '^[0-9]+\.[0-9]+\.[0-9]+$'
  rev=$("$yq" '.env.PLUGIN_LIB_REV' "$f")
  check "PLUGIN_LIB_REV is not a full SHA" re "$rev" "$sha40"
  check "the validate step does not read the CLI pin step" eq \
    "$("$yq" '.jobs.validate.steps[] | select((.uses // "") | test("validate-plugins@")) | .with.claude-cli-version' "$f")" \
    '${{ steps.cli.outputs.version }}'
  check "the validate step does not read inputs.marketplace-path" eq \
    "$("$yq" '.jobs.validate.steps[] | select((.uses // "") | test("validate-plugins@")) | .with.marketplace-path' "$f")" \
    '${{ inputs.marketplace-path }}'
  vp=$("$yq" '.jobs.validate.steps[] | select((.uses // "") | test("validate-plugins@")) | .uses' "$f")
  check "validate-plugins is not pinned by SHA" re "$vp" '@[0-9a-f]{40}$'
  # One home: no other literal copy of either pin anywhere in the file (the env lines are it).
  check "the CLI version appears more than once" eq "$(grep -cF -- "$cli" "$f")" 1
  check "the plugin-lib rev appears more than once" eq "$(grep -cF -- "$rev" "$f")" 1
  check "the version-bump run does not use PLUGIN_LIB_REV and the base output" eq \
    "$("$yq" '.jobs.version-bump.steps[] | select(.name == "Every changed plugin raised its version") | [.run, .env.BASE] | join(" | ")' "$f")" \
    'nix run "github:kattakath/plugin-lib/$PLUGIN_LIB_REV#plugin-checks" -- version-bump --root "$ROOT" "$BASE" | ${{ steps.base.outputs.base }}'
  check "the three version-bump steps are not skipped on an empty base" eq \
    "$("$yq" '[.jobs.version-bump.steps[] | select(.if == "steps.base.outputs.base != '"''"'")] | length' "$f")" 3
  check "the steps are not base, root check, nix, then the check" eq \
    "$("$yq" '[.jobs.version-bump.steps[1:] [] | (.id // .name // .uses)] | join("|")' "$f" | sed 's/@[^|]*//')" \
    "base|The root is a repository top level|cachix/install-nix-action|Every changed plugin raised its version"
  check "a run block interpolates \${{ }} (inputs go by env)" eq \
    "$("$yq" '[.jobs[].steps[].run // "" | select(test("[$][{][{]"))] | length' "$f")" 0
  check "a checkout persists credentials" eq \
    "$("$yq" '[.jobs[].steps[] | select((.uses // "") | test("^actions/checkout@")) | select(.with.persist-credentials != false)] | length' "$f")" 0
  check "a checkout is not full history" eq \
    "$("$yq" '[.jobs[].steps[] | select((.uses // "") | test("^actions/checkout@")) | select(.with.fetch-depth != 0)] | length' "$f")" 0
}

# ---- Part 2: the blocks ----------------------------------------------------------------
"$yq" '.jobs.version-bump.steps[] | select(.id == "base") | .run' "$f" >"$t/base.sh"
"$yq" '.jobs.validate.steps[] | select(.id == "cli") | .run' "$f" >"$t/cli.sh"
check "no base block" test -s "$t/base.sh"
check "no cli block" test -s "$t/cli.sh"
# run_base <want pass|fail> <want base, or - for any> <name> VAR=value...
run_base() {
  local want=$1 wantbase=$2 name=$3 got b
  shift 3
  : >"$t/out"
  if env -i PATH="$PATH" GITHUB_OUTPUT="$t/out" "$@" bash "$t/base.sh" >"$t/log" 2>&1; then got=pass; else got=fail; fi
  b=$(sed -n 's/^base=//p' "$t/out")
  if [ "$got" != "$want" ]; then
    bad "$name: want $want, got $got"
    sed 's/^/  | /' "$t/log"
  elif [ "$want" = pass ] && [ "$b" != "$wantbase" ]; then
    bad "$name: base '$b', want '$wantbase'"
  else ok; fi
}
z=0000000000000000000000000000000000000000
a=1111111111111111111111111111111111111111
m=2222222222222222222222222222222222222222
run_base pass origin/main "pull_request compares with origin/<base_ref>" EVENT=pull_request BEFORE="$a" BASE_REF=main MG_BASE=
run_base fail - "pull_request without a base_ref fails" EVENT=pull_request BEFORE= BASE_REF= MG_BASE=
run_base pass "$m" "merge_group compares with its base_sha" EVENT=merge_group BEFORE= BASE_REF= MG_BASE="$m"
run_base fail - "merge_group without a base_sha fails" EVENT=merge_group BEFORE= BASE_REF= MG_BASE=
run_base pass "$a" "push compares with event.before" EVENT=push BEFORE="$a" BASE_REF= MG_BASE=
run_base pass "" "push of a new branch (zeros) skips" EVENT=push BEFORE="$z" BASE_REF= MG_BASE=
run_base pass "" "workflow_dispatch skips" EVENT=workflow_dispatch BEFORE= BASE_REF= MG_BASE=
run_base pass "" "schedule skips" EVENT=schedule BEFORE= BASE_REF= MG_BASE=
check "a skip has no notice" grep -qF '::notice::' "$t/log"
run_base pass "" "push of a new branch (zeros) skips, with a notice" EVENT=push BEFORE="$z" BASE_REF= MG_BASE=
check "the new-branch skip has no all-zeros notice" grep -qF '::notice::push created the branch' "$t/log"

"$yq" '.jobs.version-bump.steps[] | select(.name == "The root is a repository top level") | .run' "$f" >"$t/root.sh"
check "no root-check block" test -s "$t/root.sh"
g="$t/repo"
mkdir -p "$g/sub"
git -C "$g" init -q
run_root() { # run_root <want pass|fail> <name> <ROOT>
  local got=fail
  if (cd "$g" && env -i PATH="$PATH" HOME="$t" ROOT="$3" bash "$t/root.sh" >"$t/log" 2>&1); then got=pass; fi
  if [ "$got" = "$1" ]; then ok; else bad "$2: want $1, got $got"; sed 's/^/  | /' "$t/log"; fi
}
run_root pass "root . (the top level)" .
run_root fail "root sub (a subdirectory)" sub
run_root fail "root outside any repository" /

run_cli() { # run_cli <want pass|fail> <name> <version>
  local got=fail
  if env -i PATH="$PATH" GITHUB_OUTPUT="$t/out" CLAUDE_CLI_VERSION="$3" bash "$t/cli.sh" >/dev/null 2>&1; then got=pass; fi
  if [ "$got" = "$1" ]; then ok; else bad "$2: want $1, got $got"; fi
}
run_cli pass "cli pin X.Y.Z" 2.1.332
run_cli fail "cli pin latest" latest
run_cli fail "cli pin empty" ""
run_cli fail "cli pin with a newline" $'2.1.332\nlatest'

# ---- Part 3: mutants -------------------------------------------------------------------
if [ -z "${PLUGIN_CI_MUTANT:-}" ]; then
  # mutant <what> <literal text in the file> <replacement> <FAIL text it must produce>
  # Text starting with "=" must equal a WHOLE line (so "  contents: read" at the top level is
  # not confused with the jobs' deeper-indented copies).
  mutant() {
    mkdir -p "$t/m"
    OLD=$2 NEW=$3 awk '
      BEGIN { o = ENVIRON["OLD"]; whole = substr(o, 1, 1) == "="; if (whole) o = substr(o, 2) }
      { if (whole) { if ($0 == o) { $0 = ENVIRON["NEW"]; hit = 1 } }
        else { i = index($0, o); if (i) { $0 = substr($0, 1, i - 1) ENVIRON["NEW"] substr($0, i + length(o)); hit = 1 } }
        print }
      END { exit !hit }' \
      "$f" >"$t/m/plugin-ci.yml" || { bad "mutation ($1): text not found"; return; }
    if PLUGIN_CI_MUTANT=1 bash "$0" "$t/m" 2>/dev/null | grep -qF -- "$4"; then ok; else bad "mutation ($1): the mutant passed"; fi
  }
  # shellcheck disable=SC2016 # literal workflow text, not shell
  {
    mutant "cli pin set to latest" 'CLAUDE_CLI_VERSION: 2.1.332' 'CLAUDE_CLI_VERSION: latest' 'FAIL CLAUDE_CLI_VERSION is not a pinned X.Y.Z'
    mutant "plugin-lib rev set to main" 'PLUGIN_LIB_REV: 183f335b1819bed325d80366eee57ae562ee4a28' 'PLUGIN_LIB_REV: main' 'FAIL PLUGIN_LIB_REV is not a full SHA'
    mutant "cli pin check dropped" '[[ "$CLAUDE_CLI_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||' 'true ||' 'FAIL cli pin latest'
    mutant "zeros not skipped" 'if [[ "$BEFORE" =~ ^0+$ ]]; then' 'if false; then' 'FAIL push of a new branch (zeros) skips'
    mutant "push compared with the PR base" 'base="$BEFORE"' 'base="origin/$BASE_REF"' 'FAIL push compares with event.before'
    mutant "pull_request compared with before" 'pull_request) base="origin/$BASE_REF" ;;' 'pull_request) base="$BEFORE" ;;' 'FAIL pull_request compares with origin/<base_ref>'
    mutant "missing base_ref accepted" 'if [ -n "$base" ] && [ "$base" = "origin/" ]; then' 'if false; then' 'FAIL pull_request without a base_ref fails'
    mutant "missing merge_group base accepted" 'if [ "$EVENT" = merge_group ] && ! [[' 'if false && ! [[' 'FAIL merge_group without a base_sha fails'
    mutant "a CLI-version input added" '=      root:' "      claude-cli-version:${nl}        type: string${nl}      root:" 'FAIL the inputs are not exactly root and marketplace-path'
    mutant "the pin copied inline" 'claude-cli-version: ${{ steps.cli.outputs.version }}' 'claude-cli-version: 2.1.332' 'FAIL the CLI version appears more than once'
    mutant "workflow permissions widened" '=  contents: read' '  contents: write' 'FAIL workflow permissions are not contents: read'
    mutant "job permissions widened" '=    permissions:' "    permissions:${nl}      pull-requests: write" 'job permissions are not contents: read'
    mutant "a checkout persists credentials" '=          persist-credentials: false' '          persist-credentials: true' 'FAIL a checkout persists credentials'
    mutant "subdirectory root accepted" 'if [ -n "$prefix" ]; then' 'if false; then' 'FAIL root sub (a subdirectory)'
    mutant "version-bump step runs on an empty base" '=        if: steps.base.outputs.base != '"''"'' '        if: always()' 'FAIL the three version-bump steps are not skipped'
  }
fi

echo "plugin-ci: $pass passed, $fail failed"
[ "$fail" = 0 ]
