#!/usr/bin/env bash
# Every create-github-app-token step in .github/workflows is preceded by a step that fails
# closed when its private key is empty (v3.5.0 falls back to OIDC on an empty key). The check
# step must read the SAME secret the token step uses, as a boolean (never the key itself), and
# its run block, extracted with yq, must fail on false and pass on true. Plus mutation checks.
# Usage: tests/app-key-cases.sh [workflows-dir]   (env YQ: a yq v4 binary, default `yq`)
set -u
here=$(cd "$(dirname "$0")" && pwd)
wf=${1:-$here/../.github/workflows}
yq=${YQ:-yq}
t=$(mktemp -d)
pass=0 fail=0
bad() {
  fail=$((fail + 1))
  echo "FAIL $1"
}

seen=0
for f in "$wf"/*.yml; do
  n=$(basename "$f")
  # job<TAB>index<TAB>private-key expression, one line per token step
  # shellcheck disable=SC2016 # yq expression
  # (mikefarah yq prints an empty line per job with no match; the loop skips those.)
  "$yq" -r '.jobs | to_entries[] | .key as $j | (.value.steps // []) | to_entries[]
    | select((.value.uses // "") | test("^actions/create-github-app-token@"))
    | [$j, .key, .value.with["private-key"]] | @tsv' "$f" >"$t/steps"
  while IFS=$'\t' read -r job i key; do
    [ -n "$job" ] || continue
    seen=$((seen + 1))
    secret=$(sed -nE 's/^\$\{\{ *(secrets\.[A-Za-z0-9_-]+) *\}\}$/\1/p' <<<"$key")
    if [ -z "$secret" ] || [ "$i" -lt 1 ]; then
      bad "$n/$job: the token step reads no plain secret, or has no step before it"
      continue
    fi
    prev=$((i - 1))
    has=$("$yq" -r ".jobs.\"$job\".steps[$prev].env.HAS_KEY // \"\"" "$f")
    want="\${{ $secret != '' }}"
    if [ "$has" != "$want" ]; then
      bad "$n/$job: the step before the token step does not pass HAS_KEY: $want (got '$has')"
      continue
    fi
    "$yq" -r ".jobs.\"$job\".steps[$prev].run" "$f" >"$t/run.sh"
    # CLIENT_ID: bump-repo-entry-rev's check tests the client id in the same step.
    if CLIENT_ID=x HAS_KEY=false bash "$t/run.sh" >/dev/null 2>&1; then bad "$n/$job: the key check passes on an empty key"; else pass=$((pass + 1)); fi
    if CLIENT_ID=x HAS_KEY=true bash "$t/run.sh" >/dev/null 2>&1; then pass=$((pass + 1)); else bad "$n/$job: the key check fails on a set key"; fi
  done <"$t/steps"
done
# The four reusables that mint an App token today; a fifth is checked as soon as it exists.
if [ "$seen" -ge 4 ]; then pass=$((pass + 1)); else bad "found $seen token steps, want at least 4"; fi

if [ -z "${APP_KEY_MUTANT:-}" ]; then
  mutant() { # mutant <what> <file> <yq edit> <FAIL text it must produce>
    mkdir -p "$t/m"
    cp "$wf"/*.yml "$t/m/"
    "$yq" -i "$3" "$t/m/$2"
    if APP_KEY_MUTANT=1 bash "$0" "$t/m" | grep -cF -- "$4" >/dev/null; then pass=$((pass + 1)); else bad "mutation ($1): the mutant passed"; fi
    rm -f "$t"/m/*.yml
  }
  # shellcheck disable=SC2016 # yq expressions, not shell
  mutant "check step removed" auto-merge.yml 'del(.jobs.arm.steps[0])' 'FAIL auto-merge.yml/arm: the token step reads no plain secret, or has no step before it'
  # shellcheck disable=SC2016 # yq expressions, not shell
  mutant "check passes on empty" arm-dependabot.yml '(.jobs[].steps[0].run) = "true"' 'passes on an empty key'
  # shellcheck disable=SC2016 # yq expressions, not shell
  mutant "check reads another secret" update-flake-lock.yml '(.jobs[].steps[] | select(.name == "Fail closed on a missing App key") | .env.HAS_KEY) = "${{ secrets.OTHER != '"''"' }}"' 'does not pass HAS_KEY'
fi

echo "app-key: $pass passed, $fail failed"
[ "$fail" = 0 ]
