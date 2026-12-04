#!/usr/bin/env bash
# scripts/apply-ruleset.sh against a stub gh, plus mutation checks. No token, no API call.
#
# The stub logs every call and answers `gh api` by method and path, applying the caller's
# REAL --jq filter to a canned body: FAKE_REPO for `repos/<r>` (GET and PATCH), FAKE_RULESETS
# for the ruleset list, FAKE_RULESET for one ruleset, `{}` for a PUT, a created ruleset for a
# POST. FAKE_FAIL names one path whose write fails (exit 1, as gh does on an HTTP error).
# Usage: tests/apply-ruleset-cases.sh [script-under-test]
set -u
here=$(cd "$(dirname "$0")" && pwd)
sut=${1:-$here/../scripts/apply-ruleset.sh}
t=$(mktemp -d)
pass=0 fail=0

mkdir -p "$t/bin"
cat >"$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$LOG"
[ "$1" = variable ] && exit 0
[ "$1" = api ] || { echo "stub gh: unexpected: $*" >&2; exit 64; }
shift
method=GET filter=. path= input=false
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method=$2; shift ;;
    --jq) filter=$2; shift ;;
    --input) input=true; shift ;;
    --paginate) ;;
    -F|-f) shift ;;
    *) [ -z "$path" ] && path=$1 ;;
  esac
  shift
done
$input && cat >/dev/null
if [ "$method" != GET ] && [ "$path" = "${FAKE_FAIL:-}" ]; then
  echo "gh: HTTP 403 (stub: $method $path)" >&2
  exit 1
fi
case "$method $path" in
  "GET "*"/rulesets?"*) body=${FAKE_RULESETS:-[]} ;;
  "GET "*"/rulesets/"*) body=$FAKE_RULESET ;;
  "POST "*"/rulesets") body='{"id":99,"rules":[{"type":"pull_request"}]}' ;;
  "PUT "*"/rulesets/"*) body='{"id":7,"rules":[{"type":"pull_request"}]}' ;;
  "PUT "*) body='{}' ;;
  *) body=$FAKE_REPO ;;
esac
printf '%s\n' "$body" | jq -r "$filter"
EOF
chmod +x "$t/bin/gh"

R=someone/new-repo
ORG_PUBLIC='{"owner":{"type":"Organization"},"visibility":"public","default_branch":"main","allow_auto_merge":true,"allow_squash_merge":true,"delete_branch_on_merge":true,"security_and_analysis":{"secret_scanning":{"status":"enabled"},"secret_scanning_push_protection":{"status":"enabled"}}}'

# run <name> <want-exit> [args...]; env: FAKE_REPO FAKE_RULESETS FAKE_RULESET FAKE_FAIL
run() {
  local name=$1 want=$2 got
  shift 2
  : >"$t/log"
  LOG="$t/log" PATH="$t/bin:$PATH" bash "$sut" "$R" "$@" >"$t/out" 2>&1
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
lacks() { ! grep -q -- "$1" "$t/log"; }
has() { grep -q -- "$1" "$t/log"; }

export FAKE_REPO FAKE_RULESETS FAKE_RULESET FAKE_FAIL

# Dry run: reads only.
FAKE_REPO=$ORG_PUBLIC FAKE_RULESETS='[]' FAKE_FAIL='' run "dry run, new repo" 0
check "a dry run wrote" lacks ' -X '

# The happy path on a new org repo: every write, the queue variable last.
FAKE_REPO=$ORG_PUBLIC FAKE_RULESETS='[]' FAKE_FAIL='' run "apply, new org repo" 0 --apply
check "no ruleset created" has '-X POST repos/someone/new-repo/rulesets'
check "QUEUE_ENABLED not set" has 'variable set QUEUE_ENABLED'
check "QUEUE_ENABLED set before the ruleset" test "$(grep -n 'variable set' "$t/log" | cut -d: -f1)" -gt "$(grep -n -- '-X POST' "$t/log" | cut -d: -f1)"

# Each security PUT failing must stop the run: non-zero, and nothing after it is written.
for p in vulnerability-alerts automated-security-fixes private-vulnerability-reporting; do
  FAKE_REPO=$ORG_PUBLIC FAKE_RULESETS='[]' FAKE_FAIL="repos/$R/$p" run "failed PUT $p" 1 --apply
  check "failed PUT $p still created the ruleset" lacks '-X POST'
  check "failed PUT $p still set QUEUE_ENABLED" lacks 'variable set'
done
FAKE_REPO=$ORG_PUBLIC FAKE_RULESETS='[]' FAKE_FAIL="repos/$R/rulesets" run "failed ruleset POST" 1 --apply
check "failed POST still set QUEUE_ENABLED" lacks 'variable set'

# Bootstrap only: a repo whose default branch already has a ruleset (every repo nix-config's
# infra/github manages) is refused in a dry run and in --apply, before any write.
HAS='[{"id":7,"target":"branch"}]'
for inc in '~DEFAULT_BRANCH' 'refs/heads/main' '~ALL'; do
  ONE="{\"conditions\":{\"ref_name\":{\"include\":[\"$inc\"]}}}"
  FAKE_REPO=$ORG_PUBLIC FAKE_RULESETS=$HAS FAKE_RULESET=$ONE FAKE_FAIL='' run "existing ruleset ($inc), dry run: refuse" 3
  FAKE_REPO=$ORG_PUBLIC FAKE_RULESETS=$HAS FAKE_RULESET=$ONE FAKE_FAIL='' run "existing ruleset ($inc), --apply: refuse" 3 --apply
  check "a refused repo was written to ($inc)" lacks ' -X '
  check "a refused repo had QUEUE_ENABLED touched ($inc)" lacks 'variable '
  check "the refusal does not point at github-apply ($inc)" grep -q 'github-apply' "$t/out"
done
# A ruleset on some other branch is not the default-branch ruleset: still a bootstrap.
OTHER='{"conditions":{"ref_name":{"include":["refs/heads/release"]}}}'
FAKE_REPO=$ORG_PUBLIC FAKE_RULESETS=$HAS FAKE_RULESET=$OTHER FAKE_FAIL='' run "ruleset on another branch: create" 0 --apply
check "a ruleset on another branch blocked the create" has '-X POST repos/someone/new-repo/rulesets'
check "an existing ruleset was updated" lacks '-X PUT repos/someone/new-repo/rulesets'
# Tier B (a user's repo): no queue rule, and QUEUE_ENABLED is removed, never set.
USER_PUBLIC=$(jq -c '.owner.type = "User"' <<<"$ORG_PUBLIC")
FAKE_REPO=$USER_PUBLIC FAKE_RULESETS='[]' FAKE_FAIL='' run "apply, new user repo" 0 --apply
check "a Tier B repo got QUEUE_ENABLED" lacks 'variable set'
check "a Tier B repo kept a stale QUEUE_ENABLED" has 'variable delete QUEUE_ENABLED'

# Mutation checks: the old `write && echo` form, put back, MUST pass a failed PUT, or the
# cases above prove nothing. The mutant runs from a copy beside the real rulesets/.
mutant() { # mutant <what> <sed expression> <FAIL line it must produce>
  mkdir -p "$t/m/scripts"
  cp -R "$here/../rulesets" "$t/m/"
  sed -z "$2" "$sut" >"$t/m/scripts/apply-ruleset.sh"
  if cmp -s "$sut" "$t/m/scripts/apply-ruleset.sh"; then
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the text was not found, so the mutant is unchanged"
  elif APPLY_RULESET_MUTANT=1 bash "$0" "$t/m/scripts/apply-ruleset.sh" | grep -qF -- "$3"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the mutant passed the case meant to catch it"
  fi
}
if [ -z "${APPLY_RULESET_MUTANT:-}" ]; then
  mutant "vulnerability-alerts PUT && echo" 's|/vulnerability-alerts" >/dev/null\n *echo|/vulnerability-alerts" >/dev/null \&\& echo|' \
    'FAIL failed PUT vulnerability-alerts: exit 0, want 1'
  mutant "private-vulnerability-reporting PUT && echo" 's|/private-vulnerability-reporting" >/dev/null\n *echo|/private-vulnerability-reporting" >/dev/null \&\& echo|' \
    'FAIL failed PUT private-vulnerability-reporting: exit 0, want 1'
  mutant "no bootstrap refusal" 's|  exit 3\n|  :\n|' \
    'FAIL existing ruleset (~DEFAULT_BRANCH), dry run: refuse: exit 0, want 3'
fi

echo "apply-ruleset: $pass passed, $fail failed"
[ "$fail" = 0 ]
