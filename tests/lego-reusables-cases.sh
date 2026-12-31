#!/usr/bin/env bash
# promote-stable.yml and lego-dispatch.yml: they mint an App token only on a push to main
# (or a kattakath/.github test with a scratch-* branch / a .github target), refuse a bad
# input-name or target-repo BEFORE minting, and mint for one repo with the stated
# permissions. Part 1 reads each workflow's shape with yq. Part 2 runs each `guard` step's
# `run:` block, extracted with yq, against event/input combinations. Part 3 mutates one
# guard at a time and proves a case catches it. No token, no network.
# Usage: tests/lego-reusables-cases.sh [workflows-dir]   (env YQ: a yq v4 binary, default `yq`)
set -u
here=$(cd "$(dirname "$0")" && pwd)
wf=${1:-$here/../.github/workflows}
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

ps="$wf/promote-stable.yml"
ld="$wf/lego-dispatch.yml"
nl=$'\n'

# ---- Part 1: shape ---------------------------------------------------------------------
# shellcheck disable=SC2016 # yq expressions and ${{ }} literals, not shell
shape() { # shape <file> <job>
  local f=$1 j=$2 n
  n=$(basename "$f")
  check "$n: workflow permissions are not {}" eq "$("$yq" -o=json -I=0 '.permissions' "$f")" '{}'
  check "$n: job permissions are not {}" eq "$("$yq" -o=json -I=0 ".jobs.$j.permissions" "$f")" '{}'
  check "$n: only workflow_call triggers it" eq "$("$yq" '.on | keys | join(" ")' "$f")" workflow_call
  check "$n: steps are not guard, key check, token, then the API call" eq \
    "$("$yq" "[.jobs.$j.steps[] | (.id // .name)] | .[0:3] | join(\"|\")" "$f")" \
    "guard|Fail closed on a missing App key|app-token"
  check "$n: the guard step has an if: (a skip would read as green)" eq "$("$yq" ".jobs.$j.steps[0].if // \"none\"" "$f")" none
  check "$n: the key check or token step has an if:" eq \
    "$("$yq" "[.jobs.$j.steps[1:3][] | select(has(\"if\"))] | length" "$f")" 0
  check "$n: continue-on-error on the job or a step (a refusal would reach the mint)" eq \
    "$("$yq" "[(.jobs.$j, .jobs.$j.steps[]) | select(has(\"continue-on-error\"))] | length" "$f")" 0
  check "$n: more than one token step" eq \
    "$("$yq" "[.jobs.$j.steps[] | select((.uses // \"\") | test(\"create-github-app-token\"))] | length" "$f")" 1
  check "$n: test does not default to false" eq "$("$yq" '.on.workflow_call.inputs.test.default' "$f")" false
  check "$n: a run block interpolates \${{ }} (inputs go by env)" eq \
    "$("$yq" "[.jobs.$j.steps[].run // \"\" | select(test(\"[\$][{][{]\"))] | length" "$f")" 0
}
if [ -z "${LEGO_MUTANT:-}" ] || [ "${LEGO_MUTANT}" = shape ]; then
  shape "$ps" promote
  shape "$ld" dispatch
  # shellcheck disable=SC2016
  {
    check "promote-stable: the token is not for the caller's repo only" eq \
      "$("$yq" '.jobs.promote.steps[2].with | [.owner, .repositories] | join(" ")' "$ps")" \
      '${{ github.repository_owner }} ${{ steps.guard.outputs.repo-name }}'
    check "promote-stable: the token permissions are not contents+workflows write" eq \
      "$("$yq" '.jobs.promote.steps[2].with | to_entries | map(select(.key | test("^permission-"))) | map(.key + "=" + .value) | join(" ")' "$ps")" \
      "permission-contents=write permission-workflows=write"
    check "lego-dispatch: the token is not for kattakath/<target-repo> only" eq \
      "$("$yq" '.jobs.dispatch.steps[2].with | [.owner, .repositories] | join(" ")' "$ld")" \
      'kattakath ${{ inputs.target-repo }}'
    check "lego-dispatch: the token permissions are not contents write only" eq \
      "$("$yq" '.jobs.dispatch.steps[2].with | to_entries | map(select(.key | test("^permission-"))) | map(.key + "=" + .value) | join(" ")' "$ld")" \
      "permission-contents=write"
    check "lego-dispatch: target-repo does not default to nix-config" eq "$("$yq" '.on.workflow_call.inputs.target-repo.default' "$ld")" nix-config
    check "promote-stable: branch does not default to stable" eq "$("$yq" '.on.workflow_call.inputs.branch.default' "$ps")" stable
  }
fi

# ---- Part 2: the guards ----------------------------------------------------------------
"$yq" '.jobs.promote.steps[] | select(.id == "guard") | .run' "$ps" >"$t/ps.sh"
"$yq" '.jobs.dispatch.steps[] | select(.id == "guard") | .run' "$ld" >"$t/ld.sh"
check "no guard block in promote-stable.yml" test -s "$t/ps.sh"
check "no guard block in lego-dispatch.yml" test -s "$t/ld.sh"

# run_guard <script> <want pass|fail> <name> VAR=value...
run_guard() {
  local script=$1 want=$2 name=$3 got
  shift 3
  : >"$t/out"
  if env -i PATH="$PATH" GITHUB_OUTPUT="$t/out" "$@" bash "$script" >"$t/log" 2>&1; then got=pass; else got=fail; fi
  if [ "$got" = "$want" ]; then ok; else
    bad "$name: want $want, got $got"
    sed 's/^/  | /' "$t/log"
  fi
}
main=(EVENT=push REF=refs/heads/main)

# promote-stable
P() { run_guard "$t/ps.sh" "$@"; }
P pass "ps: push to main" "${main[@]}" REPO=kattakath/skills TEST=false BRANCH=stable
check "ps: repo-name output is not the caller's repo" eq "$(cat "$t/out")" "repo-name=skills"
P fail "ps: push to a branch" EVENT=push REF=refs/heads/feature REPO=kattakath/skills TEST=false BRANCH=stable
P fail "ps: dispatch on main" EVENT=workflow_dispatch REF=refs/heads/main REPO=kattakath/skills TEST=false BRANCH=stable
P fail "ps: pull_request" EVENT=pull_request REF=refs/pull/1/merge REPO=kattakath/skills TEST=false BRANCH=stable
P pass "ps: test in .github on a scratch branch" EVENT=push REF=refs/heads/t REPO=kattakath/.github TEST=true BRANCH=scratch-x
P fail "ps: test outside .github" EVENT=push REF=refs/heads/t REPO=kattakath/skills TEST=true BRANCH=scratch-x
P fail "ps: test outside .github, even on a push to main" "${main[@]}" REPO=kattakath/skills TEST=true BRANCH=scratch-x
P fail "ps: test in .github on a non-scratch branch" EVENT=push REF=refs/heads/t REPO=kattakath/.github TEST=true BRANCH=stable
P fail "ps: branch with a slash" "${main[@]}" REPO=kattakath/skills TEST=false BRANCH=a/b
P fail "ps: branch with a newline" "${main[@]}" REPO=kattakath/skills TEST=false "BRANCH=stable${nl}x"
P fail "ps: empty branch" "${main[@]}" REPO=kattakath/skills TEST=false BRANCH=
P fail "ps: test neither true nor false" "${main[@]}" REPO=kattakath/skills TEST=yes BRANCH=stable

# lego-dispatch
L() { run_guard "$t/ld.sh" "$@"; }
L pass "ld: push to main" "${main[@]}" REPO=kattakath/nix-egress TEST=false INPUT_NAME=nix-egress TARGET=nix-config
L fail "ld: push to a branch" EVENT=push REF=refs/heads/feature REPO=kattakath/nix-egress TEST=false INPUT_NAME=nix-egress TARGET=nix-config
L fail "ld: dispatch on main" EVENT=workflow_dispatch REF=refs/heads/main REPO=kattakath/nix-egress TEST=false INPUT_NAME=nix-egress TARGET=nix-config
L fail "ld: input-name 'bad name'" "${main[@]}" REPO=kattakath/nix-egress TEST=false "INPUT_NAME=bad name" TARGET=nix-config
L fail "ld: input-name with a newline" "${main[@]}" REPO=kattakath/nix-egress TEST=false "INPUT_NAME=a${nl}b" TARGET=nix-config
L fail "ld: input-name with a trailing newline" "${main[@]}" REPO=kattakath/nix-egress TEST=false "INPUT_NAME=nix-egress${nl}" TARGET=nix-config
L fail "ld: input-name upper case" "${main[@]}" REPO=kattakath/nix-egress TEST=false INPUT_NAME=Nix TARGET=nix-config
L fail "ld: input-name leading dash" "${main[@]}" REPO=kattakath/nix-egress TEST=false INPUT_NAME=-x TARGET=nix-config
L fail "ld: empty input-name" "${main[@]}" REPO=kattakath/nix-egress TEST=false INPUT_NAME= TARGET=nix-config
L fail "ld: target with a comma (two-repo token)" "${main[@]}" REPO=kattakath/nix-egress TEST=false INPUT_NAME=nix-egress TARGET=nix-config,skills
L fail "ld: target with a newline (two-repo token)" "${main[@]}" REPO=kattakath/nix-egress TEST=false INPUT_NAME=nix-egress "TARGET=nix-config${nl}skills"
L fail "ld: target with a slash" "${main[@]}" REPO=kattakath/nix-egress TEST=false INPUT_NAME=nix-egress TARGET=other/nix-config
L fail "ld: target .." "${main[@]}" REPO=kattakath/nix-egress TEST=false INPUT_NAME=nix-egress TARGET=..
L pass "ld: test in .github at .github" EVENT=push REF=refs/heads/t REPO=kattakath/.github TEST=true INPUT_NAME=probe TARGET=.github
L fail "ld: test in .github at nix-config" EVENT=push REF=refs/heads/t REPO=kattakath/.github TEST=true INPUT_NAME=probe TARGET=nix-config
L fail "ld: test outside .github" EVENT=push REF=refs/heads/t REPO=kattakath/nix-egress TEST=true INPUT_NAME=probe TARGET=.github
L fail "ld: test outside .github, even on a push to main" "${main[@]}" REPO=kattakath/nix-egress TEST=true INPUT_NAME=probe TARGET=.github
L fail "ld: test neither true nor false" "${main[@]}" REPO=kattakath/nix-egress TEST=1 INPUT_NAME=nix-egress TARGET=nix-config

# ---- Part 2b: the API steps, against a stub gh ------------------------------------------
# STUB_EXISTS=1|0 (GET git/ref), STUB_POST=ok|fail, STUB_PATCH=200|422|403|500|none,
# STUB_COMPARE=<status>|fail, STUB_DISPATCH=204|404|none.
"$yq" '.jobs.promote.steps[] | select(.name == "Fast-forward the branch to this green commit") | .run' "$ps" >"$t/ff.sh"
"$yq" '.jobs.dispatch.steps[] | select(.name == "Ring the target with lego-bump") | .run' "$ld" >"$t/ring.sh"
check "no fast-forward block in promote-stable.yml" test -s "$t/ff.sh"
check "no ring block in lego-dispatch.yml" test -s "$t/ring.sh"
mkdir -p "$t/bin"
cat >"$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
a=" $* "
status() { [ "$1" = none ] && exit 1; echo "HTTP/2.0 $1 X"; [ "$1" = "$2" ] || exit 1; }
case "$a" in
  *" -X PATCH "*) status "$STUB_PATCH" 200 ;;
  *" -X POST "*dispatches*) status "$STUB_DISPATCH" 204 ;;
  *" -X POST "*) [ "$STUB_POST" = ok ] ;;
  *"/compare/"*) echo "$a" >>"$STUB_LOG"; [ "$STUB_COMPARE" = fail ] && exit 1; echo "$STUB_COMPARE" ;;
  *"/git/ref/heads/"*) [ "$STUB_EXISTS" = 1 ] ;;
  *) echo "unexpected gh $*" >&2; exit 9 ;;
esac
EOF
chmod +x "$t/bin/gh"
# api_case <script> <want pass|fail> <name> <grep text the log must hold, or ""> VAR=value...
api_case() {
  local script=$1 want=$2 name=$3 text=$4 got
  shift 4
  : >"$t/stub.log"
  if env -i PATH="$t/bin:$PATH" STUB_LOG="$t/stub.log" GH_TOKEN=x REPO=kattakath/skills SHA=abc BRANCH=stable \
    TARGET=nix-config INPUT_NAME=nix-egress "$@" bash "$script" >"$t/log" 2>&1; then got=pass; else got=fail; fi
  if [ "$got" != "$want" ]; then
    bad "$name: want $want, got $got"
    sed 's/^/  | /' "$t/log"
  elif [ -n "$text" ] && ! grep -qF -- "$text" "$t/log"; then
    bad "$name: log lacks '$text'"
    sed 's/^/  | /' "$t/log"
  else ok; fi
}
F() { api_case "$t/ff.sh" "$@"; }
F pass "ff: missing branch is created" "created stable at abc" STUB_EXISTS=0 STUB_POST=ok
F fail "ff: create fails" "creating stable at abc failed" STUB_EXISTS=0 STUB_POST=fail
F pass "ff: fast-forward 200" "stable -> abc" STUB_EXISTS=1 STUB_PATCH=200
F pass "ff: 422 and ahead is a notice" "::notice::" STUB_EXISTS=1 STUB_PATCH=422 STUB_COMPARE=ahead
F pass "ff: 422 and identical is a notice" "::notice::" STUB_EXISTS=1 STUB_PATCH=422 STUB_COMPARE=identical
F fail "ff: 422 and diverged fails" "a diverged stable never fast-forwards" STUB_EXISTS=1 STUB_PATCH=422 STUB_COMPARE=diverged
F fail "ff: 422 and behind fails" "::error::" STUB_EXISTS=1 STUB_PATCH=422 STUB_COMPARE=behind
F fail "ff: 422 and compare fails" "compare failed" STUB_EXISTS=1 STUB_PATCH=422 STUB_COMPARE=fail
F fail "ff: 403 names Workflows: write" "Workflows: write" STUB_EXISTS=1 STUB_PATCH=403
F fail "ff: 500 fails" "HTTP 500" STUB_EXISTS=1 STUB_PATCH=500
F fail "ff: no response fails" "HTTP no response" STUB_EXISTS=1 STUB_PATCH=none
F pass "ff: compare reads the branch ref, not a same-named tag" "" STUB_EXISTS=1 STUB_PATCH=422 STUB_COMPARE=ahead
check "ff: compare is not against heads/<branch>" grep -qF "compare/abc...heads/stable" "$t/stub.log"
G() { api_case "$t/ring.sh" "$@"; }
G pass "ring: 204" "HTTP 204" STUB_DISPATCH=204
G fail "ring: 404 fails" "HTTP 404" STUB_DISPATCH=404
G fail "ring: no response fails" "HTTP no response" STUB_DISPATCH=none

# ---- Part 3: mutants -------------------------------------------------------------------
if [ -z "${LEGO_MUTANT:-}" ]; then
  # mutant <what> <file> <literal text in the file> <replacement> <FAIL text it must produce>
  mutant() {
    mkdir -p "$t/m"
    cp "$ps" "$ld" "$t/m/"
    OLD=$3 NEW=$4 awk '{ i = index($0, ENVIRON["OLD"]); if (i) { $0 = substr($0, 1, i - 1) ENVIRON["NEW"] substr($0, i + length(ENVIRON["OLD"])); hit = 1 } print } END { exit !hit }' \
      "$t/m/$2" >"$t/m/x" || { bad "mutation ($1): text not found in $2"; return; }
    mv "$t/m/x" "$t/m/$2"
    if LEGO_MUTANT=${6:-guard} bash "$0" "$t/m" 2>/dev/null | grep -qF -- "$5"; then ok; else bad "mutation ($1): the mutant passed"; fi
  }
  # shellcheck disable=SC2016 # literal workflow text, not shell
  {
    mutant "ps: main check dropped" promote-stable.yml '{ [ "$EVENT" = push ] && [ "$REF" = refs/heads/main ]; } ||' 'true ||' 'FAIL ps: push to a branch'
    mutant "ps: test repo check dropped" promote-stable.yml '[ "$REPO" = kattakath/.github ] ||' 'true ||' 'FAIL ps: test outside .github'
    mutant "ps: scratch check dropped" promote-stable.yml '[[ "$BRANCH" == scratch-* ]] ||' 'true ||' 'FAIL ps: test in .github on a non-scratch branch'
    mutant "ps: branch check dropped" promote-stable.yml 'if ! [[ "$BRANCH" =~' 'if false && [[ "$BRANCH" =~' 'FAIL ps: branch with a slash'
    mutant "ld: main check dropped" lego-dispatch.yml '{ [ "$EVENT" = push ] && [ "$REF" = refs/heads/main ]; } ||' 'true ||' 'FAIL ld: push to a branch'
    mutant "ld: name check made line-based (grep)" lego-dispatch.yml 'if ! [[ "$INPUT_NAME" =~ ^[a-z0-9][a-z0-9-]*$ ]]; then' "if ! grep -Eq '^[a-z0-9][a-z0-9-]*\$' <<<\"\$INPUT_NAME\"; then" 'FAIL ld: input-name with a newline'
    mutant "ld: target check dropped" lego-dispatch.yml 'if ! [[ "$TARGET" =~' 'if false && [[ "$TARGET" =~' 'FAIL ld: target with a comma'
    mutant "ld: test target check dropped" lego-dispatch.yml '[ "$TARGET" = .github ] ||' 'true ||' 'FAIL ld: test in .github at nix-config'
    mutant "ld: test repo check dropped" lego-dispatch.yml '[ "$REPO" = kattakath/.github ] ||' 'true ||' 'FAIL ld: test outside .github'
    mutant "ld: token widened" lego-dispatch.yml '          permission-contents: write' "          permission-contents: write${nl}          permission-pull-requests: write" 'FAIL lego-dispatch: the token permissions' shape
    mutant "ps: token for the whole installation" promote-stable.yml '          repositories: ${{ steps.guard.outputs.repo-name }}' '' "FAIL promote-stable: the token is not for the caller's repo only" shape
    mutant "ps: test value not checked" promote-stable.yml '    elif [ "$TEST" = false ]; then' '    elif true; then' 'FAIL ps: test neither true nor false'
    mutant "ld: test value not checked" lego-dispatch.yml '    elif [ "$TEST" = false ]; then' '    elif true; then' 'FAIL ld: test neither true nor false'
    mutant "ld: .. target allowed" lego-dispatch.yml '|| [ "$TARGET" = .. ]' '' 'FAIL ld: target ..'
    mutant "ff: diverged taken as a notice" promote-stable.yml '                ahead|identical)' '                ahead|identical|diverged)' 'FAIL ff: 422 and diverged fails' guard
    mutant "ff: 403 not named" promote-stable.yml 'elif [ "$status" = 403 ]; then' 'elif false; then' 'FAIL ff: 403 names Workflows: write'
    mutant "ff: compare by bare name" promote-stable.yml 'compare/$SHA...heads/$BRANCH' 'compare/$SHA...$BRANCH' 'FAIL ff: compare is not against heads/<branch>'
    mutant "ring: any status accepted" lego-dispatch.yml 'if [ "$status" = 204 ]; then' 'if true; then' 'FAIL ring: 404 fails'
    mutant "ld: owner not kattakath" lego-dispatch.yml '          owner: kattakath' '          owner: ${{ github.repository_owner }}' 'FAIL lego-dispatch: the token is not for kattakath/<target-repo> only' shape
    mutant "ld: job permissions widened" lego-dispatch.yml '    permissions: {}' '    permissions: { contents: write }' 'FAIL lego-dispatch.yml: job permissions' shape
    mutant "ps: token permissions widened" promote-stable.yml '          permission-workflows: write' "          permission-workflows: write${nl}          permission-actions: write" 'FAIL promote-stable: the token permissions' shape
    mutant "ps: guard may continue on error" promote-stable.yml '      - id: guard' "      - id: guard${nl}        continue-on-error: true" 'FAIL promote-stable.yml: continue-on-error' shape
    mutant "ld: step order swapped" lego-dispatch.yml '      - id: guard' '      - id: guard-moved' 'FAIL lego-dispatch.yml: steps are not guard' shape
    mutant "ps: job permissions widened" promote-stable.yml '    permissions: {}' '    permissions: { contents: write }' 'FAIL promote-stable.yml: job permissions' shape
  }
fi

echo "lego-reusables: $pass passed, $fail failed"
[ "$fail" = 0 ]
