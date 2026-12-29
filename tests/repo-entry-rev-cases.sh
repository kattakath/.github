#!/usr/bin/env bash
# scripts/repo-entry-rev.sh against a stub gh, plus mutation checks. No token, no API call.
#
# The stub answers what the script's --jq would leave: `commits?...path=<p>` gives the newest
# commit on that path (FAKE_ENTRY for packages/github-repo-entry.nix, FAKE_SETTINGS for
# infra/github/repo-settings.nix), `compare/<a>...<b>` gives a status from FAKE_CMP (lines of
# "a...b status"; unlisted = "identical" when a = b, else the stub fails), and the nix-ci runs
# list gives FAKE_GREEN (empty = no green run). FAKE_FAIL=1 fails every call.
# Usage: tests/repo-entry-rev-cases.sh [script-under-test]
set -u
here=$(cd "$(dirname "$0")" && pwd)
sut=${1:-$here/../scripts/repo-entry-rev.sh}
t=$(mktemp -d)
pass=0 fail=0

mkdir -p "$t/bin"
cat >"$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$LOG"
[ "${FAKE_FAIL:-0}" = 1 ] && { echo "gh: HTTP 502" >&2; exit 1; }
path=$2
case "$path" in
  *"commits?"*"path=packages/github-repo-entry.nix"*) echo "$FAKE_ENTRY" ;;
  *"commits?"*"path=infra/github/repo-settings.nix"*) echo "$FAKE_SETTINGS" ;;
  *"/actions/workflows/"*"/runs?"*) echo "${FAKE_GREEN:-}" ;;
  *"/compare/"*)
    pair=${path##*/compare/}
    hit=$(printf '%s\n' "${FAKE_CMP:-}" | awk -v p="$pair" '$1 == p { print $2 }')
    if [ -n "$hit" ]; then echo "$hit"
    elif [ "${pair%%...*}" = "${pair##*...}" ]; then echo identical
    else echo "stub gh: no compare status for $pair" >&2; exit 1; fi ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 64 ;;
esac
EOF
chmod +x "$t/bin/gh"

# 40-hex SHAs: P the pin, E/S the newest schema commits, G the newest green SHA.
P=$(printf 'a%.0s' {1..40}) E=$(printf 'e%.0s' {1..40}) S=$(printf 'c%.0s' {1..40}) G=$(printf 'f%.0s' {1..40})

# run <name> <want-exit>; env FAKE_ENTRY FAKE_SETTINGS FAKE_CMP FAKE_GREEN FAKE_FAIL PIN_LINE
run() {
  local name=$1 want=$2 got
  printf 'x=1\n%s\ny=2\n' "${PIN_LINE:-REPO_ENTRY_REV=$P # nix-config: github-repo-entry}" >"$t/new-repo.sh"
  : >"$t/log"
  : >"$t/gh-out"
  LOG="$t/log" PATH="$t/bin:$PATH" FILE="$t/new-repo.sh" GITHUB_OUTPUT="$t/gh-out" \
    bash "$sut" >"$t/out" 2>&1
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
pin_is() { grep -q "^REPO_ENTRY_REV=$1 # nix-config: github-repo-entry$" "$t/new-repo.sh"; }
rev_is() { [ "$(sed -n 's/^rev=//p' "$t/gh-out")" = "$1" ]; }
export FAKE_ENTRY FAKE_SETTINGS FAKE_CMP FAKE_GREEN FAKE_FAIL PIN_LINE

# Nothing in the schema moved since the pin: no rewrite, no rev, even with a newer green SHA.
FAKE_ENTRY=$P FAKE_SETTINGS=$S FAKE_CMP="$P...$S behind" FAKE_GREEN=$G run "schema unchanged" 0
check "an unchanged schema moved the pin" pin_is "$P"
check "an unchanged schema set rev" rev_is ""
check "an unchanged schema did not say so" grep -q 'no change' "$t/out"

# A schema commit after the pin, held by the newest green SHA: bump to that green SHA.
FAKE_ENTRY=$E FAKE_SETTINGS=$S FAKE_CMP="$P...$E ahead
$P...$S behind
$E...$G ahead" FAKE_GREEN=$G run "schema changed, green holds it" 0
check "a due bump did not move the pin to the green SHA" pin_is "$G"
check "a due bump did not set rev" rev_is "$G"
check "the other lines were touched" grep -qx 'x=1' "$t/new-repo.sh"

# The change is newer than the newest green run: wait, never pin a SHA that lacks it.
FAKE_ENTRY=$E FAKE_SETTINGS=$S FAKE_CMP="$P...$E ahead
$P...$S behind
$E...$G behind" FAKE_GREEN=$G run "change not yet green" 0
check "a not-yet-green change moved the pin" pin_is "$P"
check "a not-yet-green change did not say waiting" grep -q 'waiting' "$t/out"

# The pin is off main (diverged): the newest schema commit counts as a change.
FAKE_ENTRY=$E FAKE_SETTINGS=$S FAKE_CMP="$P...$E diverged
$P...$S diverged
$E...$G ahead
$S...$G ahead" FAKE_GREEN=$G run "pin off main" 0
check "a diverged pin was not moved" pin_is "$G"

# No green nix-ci run at all: wait.
FAKE_ENTRY=$E FAKE_SETTINGS=$S FAKE_CMP="$P...$E ahead
$P...$S behind" FAKE_GREEN='' run "no green run" 0
check "no green run still moved the pin" pin_is "$P"

# Failures stop the run with nothing written.
FAKE_FAIL=1 FAKE_ENTRY=$E FAKE_SETTINGS=$S FAKE_GREEN=$G run "API fails" 1
check "a failed lookup moved the pin" pin_is "$P"
PIN_LINE='REPO_ENTRY_REV=abc123' FAKE_ENTRY=$E FAKE_SETTINGS=$S FAKE_GREEN=$G run "pin not 40-hex" 1

# Mutation checks: each guard, removed, MUST fail a case above, or the cases prove nothing.
mutant() { # mutant <what> <sed expression> <FAIL line it must produce>
  sed "$2" "$sut" >"$t/mutant.sh"
  if cmp -s "$sut" "$t/mutant.sh"; then
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the text was not found, so the mutant is unchanged"
  elif REPO_ENTRY_MUTANT=1 bash "$0" "$t/mutant.sh" | grep -qF -- "$3"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the mutant passed the case meant to catch it"
  fi
}
# shellcheck disable=SC2016 # sed expressions over script text
if [ -z "${REPO_ENTRY_MUTANT:-}" ]; then
  mutant "no green-holds-it check" 's/    ahead | identical) ;;/    *) ;;/' 'FAIL a not-yet-green change moved the pin'
  mutant "diverged is not a change" 's/    ahead | diverged) changed/    ahead) changed/' 'FAIL a diverged pin was not moved'
  mutant "every newer green moves the pin" 's/^if \[ "${#changed\[@\]}" = 0 \]; then$/if false; then/' 'FAIL an unchanged schema moved the pin'
fi

echo "repo-entry-rev: $pass passed, $fail failed"
[ "$fail" = 0 ]
