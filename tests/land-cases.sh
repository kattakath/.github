#!/usr/bin/env bash
# The `land` step of arm-dependabot.yml, auto-merge.yml, update-flake-lock.yml,
# bump-repo-entry-rev.yml and pr-steward.yml against a stub gh, plus mutation checks. The block is extracted
# from the workflow YAML with yq, so the cases test the code that runs, and the five must
# carry the SAME block (one copy, five homes).
#
# WHY NOT ONE actions/land COMPOSITE (fleet audit nw-NEW-18, rejected). A reusable workflow
# resolves `uses: ./actions/land` against the CALLER's checkout, where no such action
# exists, so the five homes would call it as kattakath/.github/actions/land@<sha>. That pin
# points at this repo's own past, so every change to the block needs a second commit to move
# the pin, which a SHA-pinned self-reference cannot do inside one release. Parity checked
# here keeps one source without that lag. Precedent: actions/pin-guard pays exactly that
# cost, because nix-config must call it too.
#
# The stub serves FAKE_GQL for `api graphql` (a second read serves FAKE_GQL_LATER, to model
# GitHub's lazy UNKNOWN merge state) and logs `pr merge` calls; FAKE_MERGE_FAIL makes that
# PR's merge fail. Node shape copied from a live read of ismailkattakath/repo-kit #1 (a CLEAN
# Dependabot PR on a base with no merge queue).
# Usage: tests/land-cases.sh [block-file]   (env YQ: a yq v4 binary, default `yq`)
set -u
here=$(cd "$(dirname "$0")" && pwd)
wf="$here/../.github/workflows"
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

extract() { "$yq" '.jobs[].steps[] | select(.id == "land") | .run' "$1"; }
if [ -n "${1:-}" ]; then
  block=$1
else
  block="$t/land.sh"
  extract "$wf/arm-dependabot.yml" >"$block"
  check "no land block in arm-dependabot.yml" test -s "$block"
  homes="arm-dependabot auto-merge update-flake-lock bump-repo-entry-rev pr-steward"
  for other in $homes; do
    extract "$wf/$other.yml" >"$t/land-$other.sh"
    check "$other.yml carries a different land block from arm-dependabot.yml" cmp -s "$block" "$t/land-$other.sh"
  done
  # Every workflow with a `land` step is a listed home, so a new copy cannot dodge the parity.
  for f in "$wf"/*.yml; do
    n=$(basename "$f" .yml)
    if [ -n "$(extract "$f")" ]; then
      case " $homes " in *" $n "*) ;; *) bad "$n.yml has a land step that is not in this test's homes list" ;; esac
    fi
  done
fi

mkdir -p "$t/bin"
cat >"$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$LOG"
case "$1 $2" in
  "api graphql")
    n=$(cat "$LOG.reads" 2>/dev/null || echo 0); echo $((n + 1)) > "$LOG.reads"
    if [ "$n" -ge 1 ] && [ -n "${FAKE_GQL_LATER:-}" ]; then printf '%s\n' "$FAKE_GQL_LATER"; else printf '%s\n' "$FAKE_GQL"; fi ;;
  "pr merge")
    for a in "$@"; do last=$a; done
    [ "${FAKE_MERGE_FAIL:-}" = "$last" ] && { echo "GraphQL: Pull request is in clean status" >&2; exit 1; }
    : ;;
esac
EOF
chmod +x "$t/bin/gh"

# node <number> <author> <mergeStateStatus> [key=value ...]: one PR node as GraphQL returns it.
# keys: queue (isMergeQueueEnabled), inqueue, armed, gate (gate conclusion or none), draft
node() {
  local n=$1 who=$2 st=$3 queue=false inqueue=false armed=false gate=SUCCESS draft=false kv
  shift 3
  for kv in "$@"; do local "$kv"; done
  jq -n --argjson n "$n" --arg who "$who" --arg st "$st" --argjson q "$queue" --argjson iq "$inqueue" \
    --argjson armed "$armed" --arg gate "$gate" --argjson draft "$draft" '{
      number: $n, isDraft: $draft, author: {login: $who}, headRefOid: ("oid\($n)"),
      mergeStateStatus: $st, isInMergeQueue: $iq, isMergeQueueEnabled: $q,
      autoMergeRequest: (if $armed then {enabledAt: "2026-11-28T00:00:00Z"} else null end),
      commits: {nodes: [{commit: {statusCheckRollup: {contexts: {nodes: (
        [{__typename: "CheckRun", name: "lint", conclusion: "SUCCESS"}]
        + (if $gate == "none" then [] else [{__typename: "CheckRun", name: "gate", conclusion: $gate}] end))}}}}]}}'
}
gql() { jq -n --slurpfile nodes <(printf '%s\n' "$@") '{data: {repository: {pullRequests: {nodes: $nodes}}}}'; }

# land <name> <want-exit> <want-merge-calls> ; env FAKE_GQL FAKE_GQL_LATER FAKE_MERGE_FAIL PR_NUMBER
land() {
  local name=$1 want=$2 calls=$3 got c
  : >"$t/log"
  rm -f "$t/log.reads"
  LOG="$t/log" PATH="$t/bin:$PATH" GH_REPO=o/r LAND_RETRY_SECONDS=0 PR_NUMBER="${PR_NUMBER:-}" \
    bash "$block" >"$t/out" 2>&1
  got=$?
  c=$(grep '^pr merge' "$t/log" | sed 's/^pr merge --squash //' | paste -sd';' -)
  if [ "$got" = "$want" ] && [ "$c" = "$calls" ]; then ok; else
    bad "$name: exit $got merges [$c], want $want [$calls]"
  fi
}
export FAKE_GQL FAKE_GQL_LATER FAKE_MERGE_FAIL PR_NUMBER
DEP=dependabot

FAKE_GQL=$(gql "$(node 1 $DEP CLEAN)") land "clean, no queue, gate passed: merge now, pinned" 0 "--match-head-commit oid1 1"
FAKE_GQL=$(gql "$(node 1 $DEP CLEAN gate=none)") land "clean, no queue, no gate result: leave it" 0 ""
check "clean without gate does not warn" grep -q '::warning::#1 is clean but its gate' "$t/out"
FAKE_GQL=$(gql "$(node 1 $DEP CLEAN gate=FAILURE)") land "clean, no queue, gate failed: leave it" 0 ""
FAKE_GQL=$(gql "$(node 1 $DEP BLOCKED)") land "blocked: arm" 0 "--auto 1"
FAKE_GQL=$(gql "$(node 1 $DEP BEHIND)") land "behind: arm" 0 "--auto 1"
FAKE_GQL=$(gql "$(node 1 $DEP CLEAN queue=true inqueue=true)") land "in the merge queue: nothing" 0 ""
FAKE_GQL=$(gql "$(node 1 $DEP BLOCKED armed=true)") land "already armed: nothing" 0 ""
FAKE_GQL=$(gql "$(node 1 $DEP CLEAN queue=true)") land "clean on a merge-queue base: arm (queue path unchanged)" 0 "--auto 1"
FAKE_GQL=$(gql "$(node 1 $DEP CLEAN draft=true)") land "draft: nothing" 0 ""
FAKE_GQL=$(gql "$(node 3 someone CLEAN)" "$(node 1 app/dependabot BLOCKED)") land "sweep: only Dependabot PRs" 0 "--auto 1"
PR_NUMBER=3 FAKE_GQL=$(gql "$(node 3 someone CLEAN)" "$(node 1 $DEP BLOCKED)") land "one PR (auto-merge.yml): that PR only" 0 "--match-head-commit oid3 3"
FAKE_GQL=$(gql "$(node 1 $DEP UNKNOWN)") FAKE_GQL_LATER=$(gql "$(node 1 $DEP CLEAN)") land "unknown, then clean: re-read and merge" 0 "--match-head-commit oid1 1"
FAKE_GQL=$(gql "$(node 1 $DEP UNKNOWN)") land "unknown after every re-read: arm" 0 "--auto 1"
check "unknown was not re-read 3 times" test "$(cat "$t/log.reads")" = 3
FAKE_MERGE_FAIL=1 FAKE_GQL=$(gql "$(node 1 $DEP CLEAN)" "$(node 2 $DEP BLOCKED)") land "one PR fails: finish the sweep, then exit 1" 1 "--match-head-commit oid1 1;--auto 2"
FAKE_GQL=$(gql) land "no open PRs: nothing" 0 ""

# Mutation checks: each guard, removed, MUST fail its case, or the case proves nothing.
mutant() { # mutant <what> <sed expression> <FAIL line it must produce>
  sed "$2" "$block" >"$t/mutant.sh"
  if cmp -s "$block" "$t/mutant.sh"; then bad "mutation ($1): the text was not found"
  elif LAND_MUTANT=1 bash "$0" "$t/mutant.sh" | grep -qF -- "$3"; then ok
  else bad "mutation ($1): the mutant passed the case meant to catch it"; fi
}
if [ -z "${LAND_MUTANT:-}" ]; then
  # shellcheck disable=SC2016 # sed expressions over jq text
  {
    mutant "no direct merge" 's/(\.isMergeQueueEnabled | not) and \.mergeStateStatus == "CLEAN"/false/' \
      'FAIL clean, no queue, gate passed'
    mutant "no gate guard" 's/if \$gate then/if true then/' 'FAIL clean, no queue, no gate result'
    mutant "no queue check" 's/(\.isMergeQueueEnabled | not) and //' 'FAIL clean on a merge-queue base'
    mutant "no head pin" 's/ --match-head-commit "\$oid"//' 'FAIL clean, no queue, gate passed'
  }
fi

echo "land: $pass passed, $fail failed"
[ "$fail" = 0 ]
