#!/usr/bin/env bash
# scripts/new-repo.sh against stub gh, nix and git push, plus mutation checks. No token, no
# network, nothing created.
#
# The stubs log every call. gh answers `repo view` from FAKE_VIS (empty = the repo does not
# exist) and `api repos/<r>/branches` from FAKE_BRANCHES (a count). nix fails `flake check`
# when FAKE_FLAKE_FAIL=1 and writes one file for repo-kit's `init`. git logs and swallows
# `push` and answers `config user.name`; every other git call runs the real git. The script
# runs from a copy beside a stub apply-ruleset.sh that exits FAKE_APPLY_RC.
# Usage: tests/new-repo-cases.sh [script-under-test]
set -u
here=$(cd "$(dirname "$0")" && pwd)
sut=${1:-$here/../scripts/new-repo.sh}
t=$(mktemp -d)
pass=0 fail=0
real_git=$(command -v git)

mkdir -p "$t/bin" "$t/tree/scripts"
cp "$sut" "$t/tree/scripts/new-repo.sh"
cat >"$t/tree/scripts/apply-ruleset.sh" <<'EOF'
#!/usr/bin/env bash
echo "apply-ruleset $*" >> "$LOG"
exit "${FAKE_APPLY_RC:-0}"
EOF
cat >"$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >> "$LOG"
case "$1 $2" in
  "repo view") [ -n "${FAKE_VIS:-}" ] || exit 1; echo "$FAKE_VIS" ;;
  "repo create") ;;
  "api repos/"*/branches) echo "${FAKE_BRANCHES:-0}" ;;
  "api repos/"*/rulesets) echo 7 ;;
  "api repos/"*) echo '    "x" = { };' ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 64 ;;
esac
EOF
cat >"$t/bin/nix" <<'EOF'
#!/usr/bin/env bash
echo "nix $*" >> "$LOG"
case "$*" in
  "flake check"*) [ "${FAKE_FLAKE_FAIL:-0}" = 1 ] && exit 1 ;;
  *"#init"*) echo "# x" > README.md ;;
esac
exit 0
EOF
cat >"$t/bin/git" <<EOF
#!/usr/bin/env bash
case " \$* " in
  *" push "*) echo "git \$*" >> "\$LOG"; exit 0 ;;
  " config user.name ") echo Tester; exit 0 ;;
esac
exec "$real_git" "\$@"
EOF
chmod +x "$t/bin/"* "$t/tree/scripts/"*.sh
export GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@example.invalid
export FAKE_VIS FAKE_BRANCHES FAKE_FLAKE_FAIL FAKE_APPLY_RC

# run <name> <want-exit>; env: FAKE_VIS FAKE_BRANCHES FAKE_FLAKE_FAIL FAKE_APPLY_RC
run() {
  local name=$1 want=$2 got
  : >"$t/log"
  LOG="$t/log" PATH="$t/bin:$PATH" bash "$t/tree/scripts/new-repo.sh" someone/new-repo "A test repo" >"$t/out" 2>&1
  got=$?
  if [ "$got" = "$want" ]; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    echo "FAIL $name: exit $got, want $want"
    sed 's/^/  | /' "$t/out"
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
has() { grep -q -- "$1" "$t/log"; }
lacks() { ! grep -q -- "$1" "$t/log"; }
line() { grep -n -- "$1" "$t/log" | head -1 | cut -d: -f1; }

# A red flake check on a new repo creates nothing: the check runs before the create.
FAKE_VIS='' FAKE_BRANCHES=0 FAKE_FLAKE_FAIL=1 FAKE_APPLY_RC=0 run "absent, red flake check" 1
check "a red flake check still created the repo" lacks 'gh repo create'
check "a red flake check still pushed" lacks 'git .* push'

# The happy path: check, then create, then push, then bootstrap.
FAKE_VIS='' FAKE_BRANCHES=0 FAKE_FLAKE_FAIL=0 FAKE_APPLY_RC=0 run "absent, happy path" 0
check "no repo created" has 'gh repo create someone/new-repo --public'
check "the create ran before the flake check" test "$(line 'nix flake check')" -lt "$(line 'gh repo create')"
check "the push ran before the create" test "$(line 'gh repo create')" -lt "$(line ' push ')"
check "apply-ruleset not run" has 'apply-ruleset someone/new-repo --apply'

# Resume after a failed push: the repo exists with no branch, so push without re-creating.
FAKE_VIS=PUBLIC FAKE_BRANCHES=0 FAKE_FLAKE_FAIL=0 FAKE_APPLY_RC=0 run "empty repo: resume" 0
check "an existing repo was re-created" lacks 'gh repo create'
check "the resume did not push" has ' push '

# Resume after the push: never rebuild or overwrite a pushed tree.
FAKE_VIS=PUBLIC FAKE_BRANCHES=1 FAKE_FLAKE_FAIL=0 FAKE_APPLY_RC=0 run "pushed repo: resume" 0
check "a pushed repo was re-created" lacks 'gh repo create'
check "a pushed repo was pushed over" lacks ' push '
check "a pushed repo was rebuilt" lacks 'nix '

# Already bootstrapped: apply-ruleset's exit 3 means done.
FAKE_VIS=PUBLIC FAKE_BRANCHES=1 FAKE_FLAKE_FAIL=0 FAKE_APPLY_RC=3 run "bootstrapped repo: resume" 0
check "step 4 did not print the entries" grep -q 'repos.nix' "$t/out"
# Any other apply-ruleset failure stops the run.
FAKE_VIS=PUBLIC FAKE_BRANCHES=1 FAKE_FLAKE_FAIL=0 FAKE_APPLY_RC=1 run "apply-ruleset fails" 1

# A private repo of that name is not a fleet repo: refuse before any write.
FAKE_VIS=PRIVATE FAKE_BRANCHES=1 FAKE_FLAKE_FAIL=0 FAKE_APPLY_RC=0 run "private repo: refuse" 1
check "a private repo was written to" lacks 'apply-ruleset'

# Mutation checks: each guard, removed, MUST fail a case above, or the cases prove nothing.
mutant() { # mutant <what> <sed expression> <FAIL line it must produce>
  sed "$2" "$sut" >"$t/mutant.sh" # one-line edits: plain sed, so BSD and GNU sed agree
  if cmp -s "$sut" "$t/mutant.sh"; then
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the text was not found, so the mutant is unchanged"
  elif NEW_REPO_MUTANT=1 bash "$0" "$t/mutant.sh" | grep -qF -- "$3"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the mutant passed the case meant to catch it"
  fi
}
# shellcheck disable=SC2016  # the $state in each sed expression is literal script text
if [ -z "${NEW_REPO_MUTANT:-}" ]; then
  mutant "create even when the repo exists" 's|if \[ "$state" = absent \]; then|if true; then|' \
    'FAIL an existing repo was re-created'
  mutant "exit 3 is a failure" 's|  3) echo|  9) echo|' \
    'FAIL bootstrapped repo: resume: exit 3, want 0'
  mutant "no pushed-repo skip" 's|if \[ "$state" != pushed \]; then|if true; then|' \
    'FAIL a pushed repo was pushed over'
fi

echo "new-repo: $pass passed, $fail failed"
[ "$fail" = 0 ]
