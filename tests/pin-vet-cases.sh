#!/usr/bin/env bash
# scripts/pin-vet.sh against a stub gh, a stub curl and a stub agent, plus mutation checks.
# No token, no network, no model call.
#
# The stub gh serves: the PR (GraphQL) from "$T/pr.json"; its diff from FAKE_DIFF; the merge
# base M; a flake.lock at a sha from "$T/lock-<sha>"; a compare status from FAKE_STATUS
# (default ahead) and a compare diff of FAKE_DIFF_BYTES bytes. The stub curl answers FlakeHub
# with revision FAKE_FH_REV. The agent prints the file FAKE_AGENT (none: it prints nothing).
# Usage: tests/pin-vet-cases.sh [script-under-test]
# shellcheck disable=SC2016 # jq programs and sed expressions
set -u
here=$(cd "$(dirname "$0")" && pwd)
sut=${1:-$here/../scripts/pin-vet.sh}
T=$(mktemp -d)
pass=0 fail=0
mkdir -p "$T/bin"

h() { printf "$1%.0s" {1..40}; } # a 40-hex sha of one repeated digit
H=$(h 1) BASE=$(h 2) M=$(h 3) OLD=$(h a) NEW=$(h b) NEW2=$(h d)
export T M

cat >"$T/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$T/calls"
case "$1 $2" in
  "api graphql") [ "${FAKE_PR_FAIL:-0}" = 1 ] && exit 1; cat "$T/pr.json" ;;
  "api repos/"*)
    case "$*" in
      *merge_base_commit*) echo "$M" ;;
      "api repos/o/r/compare/"*vnd.github.diff*) [ "${FAKE_DIFF_FAIL:-0}" = 1 ] && exit 1; cat "$FAKE_DIFF" ;;
      *vnd.github.diff*)
        head -c "${FAKE_DIFF_BYTES:-100}" /dev/zero | tr '\0' x | fold -w 100
        [ "${FAKE_LONG_LINE:-0}" = 0 ] || { echo; head -c 2001 /dev/zero | tr '\0' y; } ;;
      *"--jq .status"*) [ "${FAKE_STATUS:-ahead}" = none ] && exit 1; echo "${FAKE_STATUS:-ahead}" ;;
      */contents/*) sha=${2##*ref=}; [ -f "$T/lock-$sha" ] || exit 1; cat "$T/lock-$sha" ;;
      *) echo "stub gh: unexpected: $*" >&2; exit 64 ;;
    esac ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 64 ;;
esac
EOF
cat >"$T/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >>"$T/calls"
printf '{"revision":"%s"}\n' "${FAKE_FH_REV:-}"
EOF
chmod +x "$T/bin/gh" "$T/bin/curl"

# pr <rollup> [comments json]: the PR the stub serves.
pr() {
  jq -nc --arg h "$H" --arg b "$BASE" --arg r "$1" --argjson c "${2:-[]}" \
    '{data: {repository: {pullRequest: {headRefOid: $h, baseRefOid: $b,
      commits: {nodes: [{commit: {statusCheckRollup: {state: $r}}}]}, comments: {nodes: $c}}}}}' >"$T/pr.json"
}
comment() { # comment <author id> <head> <verdict>
  jq -nc --argjson id "$1" --arg h "$2" --arg v "$3" '[{author: {databaseId: $id}, body: "<!-- pin-vet head=\($h) verdict=\($v) -->\nx"}]'
}
uses_diff() { # uses_diff <-line> <+line>: a workflow diff
  printf 'diff --git a/.github/workflows/x.yml b/.github/workflows/x.yml\n--- a/.github/workflows/x.yml\n+++ b/.github/workflows/x.yml\n@@ -1 +1 @@\n'
  [ -z "$1" ] || printf -- '-      - uses: %s\n' "$1"
  [ -z "$2" ] || printf -- '+      - uses: %s\n' "$2"
}
lock_diff() { printf 'diff --git a/flake.lock b/flake.lock\n--- a/flake.lock\n+++ b/flake.lock\n@@ -1 +1 @@\n-x\n+y\n'; }
# lock <sha> <node json>...: a flake.lock at <sha> whose nodes are the given {name: node} objects.
lock() {
  local sha=$1
  shift
  printf '%s\n' "$@" | jq -sc '{nodes: ({root: {inputs: {}}} + add), root: "root", version: 7}' >"$T/lock-$sha"
}
gh_node() { # gh_node <name> <owner> <repo> <rev> [flake:false]
  jq -nc --arg n "$1" --arg o "$2" --arg r "$3" --arg v "$4" --arg f "${5:-}" \
    '{($n): ({locked: {type: "github", owner: $o, repo: $r, rev: $v}, original: {type: "github", owner: $o, repo: $r}}
      + (if $f == "false" then {flake: false} else {} end))}'
}
FH=https://api.flakehub.com/f/pinned/DeterminateSystems
fh_node() { # fh_node <name> <flake> <ver> <rev> [original url]
  jq -nc --arg n "$1" --arg u "$FH/$2/$3%2Brev-$4/0190000000000000000000000000000/source.tar.gz" \
    --arg o "${5:-https://flakehub.com/f/DeterminateSystems/$2/0.1}" \
    '{($n): {locked: {type: "tarball", url: $u}, original: {type: "tarball", url: $o}}}'
}
echo '{"structured_output":{"verdict":"CLEAN","category":"none"}}' >"$T/agent-clean"
echo '{"structured_output":{"verdict":"HOLD","category":"credential-access"}}' >"$T/agent-hold"
echo '{"result":"I think this is CLEAN, verdict CLEAN"}' >"$T/agent-prose"
echo '{"verdict":"CLEAN","category":"none"}' >"$T/agent-bare"
echo '{"structured_output":{"verdict":"MAYBE","category":"none"}}' >"$T/agent-enum"

# run <name> <want verdict> [want cached]: run the vet with the current fixtures.
run() {
  local name=$1 want=$2 wantc=${3:-false} got
  : >"$T/calls"
  got=$(PATH="$T/bin:$PATH" REPO=o/r PR=7 VET_BOT_ID=42 WORK="$T/work" FLEET_OWNERS="kattakath ismailkattakath" \
    AGENT_CMD='[ -z "${FAKE_AGENT:-}" ] || cat "$FAKE_AGENT"' bash "$sut" 2>"$T/err")
  echo "$got" >"$T/out"
  if [ "$(jq -r .verdict <<<"$got" 2>/dev/null)" = "$want" ] && [ "$(jq -r .cached <<<"$got" 2>/dev/null)" = "$wantc" ] &&
    [ "$(jq -r .head <<<"$got")" = "${WANT_HEAD-$H}" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL $name: got $got, want verdict $want cached $wantc"
    sed 's/^/  | /' "$T/err"
  fi
}
check() {
  local name=$1
  shift
  if "$@"; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    echo "FAIL $name"
  fi
}
reason_has() { jq -e --arg s "$1" '.reasons | any(contains($s))' "$T/out" >/dev/null; }
agent_ran() { [ -n "$(ls "$T/work"/*.diff 2>/dev/null)" ]; }
fresh() { rm -f "$T/lock-"*; mkdir -p "$T/work"; find "$T/work" -name '*.diff' -delete; unset FAKE_AGENT FAKE_STATUS FAKE_DIFF_BYTES FAKE_FH_REV FAKE_PR_FAIL FAKE_DIFF_FAIL FAKE_LONG_LINE; }
export FAKE_DIFF FAKE_AGENT FAKE_STATUS FAKE_DIFF_BYTES FAKE_FH_REV FAKE_PR_FAIL FAKE_DIFF_FAIL FAKE_LONG_LINE
A=actions/cache

# --- `uses:` refs ---------------------------------------------------------------------------
fresh
pr SUCCESS
uses_diff "kattakath/.github/actions/gate@$OLD" "kattakath/.github/actions/gate@$NEW" >"$T/d"
FAKE_DIFF=$T/d run "a fleet-only pin bump" none

fresh
uses_diff "$A@$OLD # v4" "$A@$NEW # v5" >"$T/d"
FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "a third-party uses: bump, fast-forward, agent CLEAN, CI green" clean
check "the agent did not see the compare diff" agent_ran
check "the compare was not of the old and new sha" grep -q "repos/actions/cache/compare/$OLD...$NEW" "$T/calls"
check "the PR diff was not read at the base and head shas" grep -q "repos/o/r/compare/$BASE...$H -H Accept: application/vnd.github.diff" "$T/calls"

fresh
pr PENDING
FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "CI not green at the head" pending
check "a PR with CI not green ran the agent" eval '! agent_ran'
pr SUCCESS

# Only the CLI's schema-checked structured_output counts; anything else is `pending` (a
# CLI failure is not a finding), and no agent-chosen word but an enum name is ever echoed.
fresh
FAKE_AGENT=$T/agent-bare FAKE_DIFF=$T/d run "a bare-JSON answer (no structured_output)" pending
fresh
FAKE_AGENT=$T/agent-hold FAKE_DIFF=$T/d run "the agent says HOLD" hold
check "a HOLD does not name its category" reason_has "the agent says HOLD (credential-access)"
fresh
FAKE_AGENT=$T/agent-prose FAKE_DIFF=$T/d run "a free-text answer that says CLEAN" pending
fresh
echo '{"result":"{\"verdict\":\"HOLD\",\"category\":\"ghp-leaked-token-as-letters\"}"}' >"$T/agent-leak"
FAKE_AGENT=$T/agent-leak FAKE_DIFF=$T/d run "a HOLD in free text with an invented category" pending
check "an invented category reached the reasons" eval '! grep -q leaked "$T/out"'
fresh
echo '{"structured_output":{"verdict":"HOLD","category":"ghp-leaked-token-as-letters"}}' >"$T/agent-leak2"
FAKE_AGENT=$T/agent-leak2 FAKE_DIFF=$T/d run "a HOLD with a category outside the enum" pending
check "a category outside the enum reached the reasons" eval '! grep -q leaked "$T/out"'
fresh
FAKE_AGENT=$T/agent-enum FAKE_DIFF=$T/d run "a verdict outside the enum" pending
fresh
echo '{"structured_output":{"verdict":"CLEAN","category":["none","credential-access"]}}' >"$T/agent-array"
FAKE_AGENT=$T/agent-array FAKE_DIFF=$T/d run "a category that is an array" pending
fresh
echo '{"structured_output":{"verdict":"CLEAN","category":"network-exfiltration"}}' >"$T/agent-cleancat"
FAKE_AGENT=$T/agent-cleancat FAKE_DIFF=$T/d run "a CLEAN that names a finding" hold
fresh
FAKE_DIFF=$T/d run "the agent prints nothing" pending
fresh
FAKE_LONG_LINE=1 FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "a diff with a line over 2000 characters" hold
fresh
FAKE_STATUS=none FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "a compare that cannot be read" pending
fresh
FAKE_STATUS=diverged FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "not a fast-forward" hold
check "a non-fast-forward ran the agent" eval '! agent_ran'
fresh
FAKE_STATUS=behind FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "a downgrade (behind)" hold
fresh
FAKE_DIFF_BYTES=300001 FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "a compare diff over the cap" hold

fresh
uses_diff "$A@$OLD" "$A@v5" >"$T/d"
FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "a tag, not a full sha" hold
fresh
uses_diff "" "$A@$NEW" >"$T/d"
FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "a new action (no earlier pin)" hold
fresh
uses_diff "actions/checkout@$OLD" "$A@$NEW" >"$T/d"
FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "a swapped action (another repo)" hold
fresh
uses_diff "$A/save@$OLD" "$A/restore@$NEW" >"$T/d"
FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "a swapped path in the same repo" hold
fresh
uses_diff "" "docker://alpine:3.20" >"$T/d"
FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "a docker:// action" hold
fresh
uses_diff "$A@$OLD" "" >"$T/d"
FAKE_DIFF=$T/d run "a PR that only drops a third-party pin" clean
fresh
uses_diff "./.github/actions/x" "./.github/actions/y" >"$T/d"
FAKE_DIFF=$T/d run "local actions only" none

# --- cached verdicts ------------------------------------------------------------------------
fresh
uses_diff "$A@$OLD" "$A@$NEW" >"$T/d"
pr SUCCESS "$(comment 42 "$H" clean)"
FAKE_AGENT=$T/agent-hold FAKE_DIFF=$T/d run "a recorded clean for this head is reused" clean true
check "a cached verdict ran the agent" eval '! agent_ran'
fresh
pr SUCCESS "$(comment 43 "$H" clean)"
FAKE_AGENT=$T/agent-hold FAKE_DIFF=$T/d run "a clean comment by another account is ignored" hold
fresh
pr SUCCESS "$(comment 42 "$OLD" clean)"
FAKE_AGENT=$T/agent-hold FAKE_DIFF=$T/d run "a clean comment for an older head is ignored" hold
fresh
pr SUCCESS "$(jq -nc --arg h "$H" '[{author: {databaseId: 42}, body: "quote: <!-- pin-vet head=\($h) verdict=clean -->"}]')"
FAKE_AGENT=$T/agent-hold FAKE_DIFF=$T/d run "a marker not at the start is ignored" hold
fresh
pr SUCCESS "$(jq -nc --arg h "$H" '[{author: {databaseId: 42}, body: "a quoted line\n<!-- pin-vet head=\($h) verdict=clean -->"}]')"
FAKE_AGENT=$T/agent-hold FAKE_DIFF=$T/d run "a marker on a later line is ignored" hold
pr SUCCESS

# --- flake.lock nodes -----------------------------------------------------------------------
lock_diff >"$T/d"
fresh
lock "$M" "$(gh_node hm nix-community home-manager "$OLD")"
lock "$H" "$(gh_node hm nix-community home-manager "$NEW")"
FAKE_AGENT=$T/agent-hold FAKE_DIFF=$T/d run "a flake input bump (mechanical only)" clean
check "a flake input ran the agent" eval '! agent_ran'
fresh
lock "$M" "$(gh_node hm nix-community home-manager "$OLD")"
lock "$H" "$(gh_node hm nix-community home-manager "$NEW" | jq -c '.hm.locked.owner = "Nix-Community"')"
FAKE_DIFF=$T/d run "an owner that changes only case" clean
fresh
lock "$M" "$(gh_node ctx upstash context7 "$OLD" false)"
lock "$H" "$(gh_node ctx upstash context7 "$NEW" false)"
FAKE_AGENT=$T/agent-hold FAKE_DIFF=$T/d run "a flake=false source goes to the agent" hold
FAKE_AGENT=$T/agent-clean FAKE_DIFF=$T/d run "a flake=false source the agent clears" clean
fresh
lock "$M" "$(gh_node ctx upstash context7 "$OLD" false)"
lock "$H" "$(gh_node ctx upstash context7 "$NEW")"
FAKE_AGENT=$T/agent-hold FAKE_DIFF=$T/d run "a node flipped from flake=false still goes to the agent" hold
fresh
lock "$M" "$(gh_node hm nix-community home-manager "$OLD")"
# locked only: `original` stays, so the repo check (not the original check) must catch it
lock "$H" "$(gh_node hm nix-community home-manager "$NEW" | jq -c '.hm.locked.owner = "evil"')"
FAKE_DIFF=$T/d run "a node that changes owner" hold
check "an owner change was not held as a repo change" reason_has "input hm changed repo"
fresh
lock "$M" "$(gh_node hm nix-community home-manager "$OLD")"
lock "$H" "$(gh_node hm nix-community home-manager "$NEW" | jq -c '.hm.locked.repo = "hm-fork"')"
FAKE_DIFF=$T/d run "a node that changes repo" hold
fresh
lock "$M" "$(gh_node hm nix-community home-manager "$OLD")"
lock "$H" "$(gh_node hm nix-community home-manager "$NEW" | jq -c '.hm.original.ref = "release-24.05"')"
FAKE_DIFF=$T/d run "a node that changes what it follows" hold
fresh
lock "$M" "$(gh_node hm nix-community home-manager "$OLD")"
lock "$H" "$(gh_node hm nix-community home-manager "$NEW")" "$(gh_node x some x "$NEW2")"
FAKE_DIFF=$T/d run "a new input" hold
check "a new input was not held as new" reason_has "input x is new"
fresh
lock "$M" "$(gh_node skills kattakath skills "$OLD")"
lock "$H" "$(gh_node skills kattakath skills "$NEW")"
FAKE_DIFF=$T/d run "a fleet-owned input" none
fresh
lock "$M" "$(gh_node hm nix-community home-manager "$OLD")"
lock "$H" "$(gh_node hm nix-community home-manager "$NEW")"
FAKE_STATUS=diverged FAKE_DIFF=$T/d run "a flake input that is not a fast-forward" hold
fresh
lock "$M" "$(gh_node hm nix-community home-manager "$OLD")"
lock "$H" "$(jq -nc --arg v "$NEW" '{hm: {locked: {type: "gitlab", owner: "nix-community", repo: "home-manager", rev: $v}, original: {type: "github", owner: "nix-community", repo: "home-manager"}}}')"
FAKE_DIFF=$T/d run "a node that changes forge" hold
check "a forge change was not held as a type change" reason_has "input hm changed source type"
fresh
lock "$M" "$(jq -nc --arg v "$OLD" '{g: {locked: {type: "gitlab", owner: "o", repo: "g", rev: $v}, original: {type: "gitlab", owner: "o", repo: "g"}}}')"
lock "$H" "$(jq -nc --arg v "$NEW" '{g: {locked: {type: "gitlab", owner: "o", repo: "g", rev: $v}, original: {type: "gitlab", owner: "o", repo: "g"}}}')"
FAKE_DIFF=$T/d run "a gitlab source (the vet cannot check it)" hold
fresh
FAKE_DIFF=$T/d run "a lock that cannot be read at the head" pending

# FlakeHub nixpkgs, through the one named map.
fresh
lock "$M" "$(fh_node nixpkgs nixpkgs-weekly 0.1.900 "$OLD")"
lock "$H" "$(fh_node nixpkgs nixpkgs-weekly 0.1.901 "$NEW")"
FAKE_FH_REV=$NEW FAKE_AGENT=$T/agent-hold FAKE_DIFF=$T/d run "a FlakeHub nixpkgs bump FlakeHub confirms" clean
check "the FlakeHub bump did not compare NixOS/nixpkgs" grep -q "repos/NixOS/nixpkgs/compare/$OLD...$NEW" "$T/calls"
check "the FlakeHub bump did not ask FlakeHub for its version" grep -q 'version/DeterminateSystems/nixpkgs-weekly/0.1.901' "$T/calls"
FAKE_FH_REV=$NEW2 FAKE_DIFF=$T/d run "FlakeHub gives another rev" hold
FAKE_FH_REV="" FAKE_DIFF=$T/d run "FlakeHub gives no rev" pending
FAKE_FH_REV=$NEW FAKE_STATUS=diverged FAKE_DIFF=$T/d run "a FlakeHub rev that is not a fast-forward upstream" hold
fresh
lock "$M" "$(fh_node nixpkgs nixpkgs-weekly 0.1.900 "$OLD")"
lock "$H" "$(fh_node nixpkgs nixpkgs-unstable 0.1.901 "$NEW" https://flakehub.com/f/DeterminateSystems/nixpkgs-weekly/0.1)"
FAKE_FH_REV=$NEW FAKE_DIFF=$T/d run "a FlakeHub bump that changes flake" hold
check "a flake change was not held as one" reason_has "input nixpkgs changed FlakeHub flake"
fresh
lock "$M" "$(fh_node nixpkgs nixpkgs-weekly 0.1.900 "$OLD" https://flakehub.com/f/Evil/nixpkgs-weekly/0.1)"
lock "$H" "$(fh_node nixpkgs nixpkgs-weekly 0.1.901 "$NEW" https://flakehub.com/f/Evil/nixpkgs-weekly/0.1)"
FAKE_FH_REV=$NEW FAKE_DIFF=$T/d run "a FlakeHub pin that follows another URL" hold
fresh
lock "$M" "$(jq -nc '{t: {locked: {type: "tarball", url: "https://example.com/a.tar.gz"}, original: {type: "tarball", url: "https://example.com/a.tar.gz"}}}')"
lock "$H" "$(jq -nc '{t: {locked: {type: "tarball", url: "https://example.com/b.tar.gz"}, original: {type: "tarball", url: "https://example.com/a.tar.gz"}}}')"
FAKE_DIFF=$T/d run "a tarball outside the FlakeHub map" hold

# A lock with no text diff (binary in .gitattributes) is still seen.
fresh
printf 'diff --git a/flake.lock b/flake.lock\nBinary files a/flake.lock and b/flake.lock differ\n' >"$T/d"
lock "$M" "$(gh_node hm nix-community home-manager "$OLD")"
lock "$H" "$(gh_node hm evil home-manager "$NEW")"
FAKE_DIFF=$T/d run "a binary-marked lock is still compared" hold

# --- reads that fail, and bad input ---------------------------------------------------------
fresh
uses_diff "$A@$OLD" "$A@$NEW" >"$T/d"
FAKE_PR_FAIL=1 WANT_HEAD="" FAKE_DIFF=$T/d run "the PR cannot be read" pending
FAKE_DIFF_FAIL=1 FAKE_DIFF=$T/d run "the diff cannot be read" pending
for bad in "PR=x" "VET_BOT_ID=0" "VET_BOT_ID=abc"; do
  env PATH="$T/bin:$PATH" REPO=o/r PR=7 VET_BOT_ID=42 "$bad" bash "$sut" >/dev/null 2>&1
  check "$bad was accepted" [ $? = 64 ]
done

# Mutation checks: each guard, removed, MUST fail a case above, or the cases prove nothing.
mutant() { # mutant <what> <sed expression | @sed-file> <FAIL line it must produce>
  if [ "${2:0:1}" = @ ]; then sed -f "${2#@}" "$sut" >"$T/mutant.sh"; else sed "$2" "$sut" >"$T/mutant.sh"; fi
  if cmp -s "$sut" "$T/mutant.sh"; then
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the text was not found, so the mutant is unchanged"
  elif ! bash -n "$T/mutant.sh"; then # a mutant that does not parse fails every case: proves nothing
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the mutant does not parse"
  elif PIN_VET_MUTANT=1 bash "$0" "$T/mutant.sh" | grep -qF -- "$3"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the mutant passed the case meant to catch it"
  fi
}
if [ -z "${PIN_VET_MUTANT:-}" ]; then
  mutant "no fast-forward check" 's/^    \*) hold "${what#-} is not a fast-forward ($src: $st)" ;;/    *) ;;/' 'FAIL not a fast-forward'
  mutant "no CI check" 's/\[ "$roll" = SUCCESS \] ||/true ||/' 'FAIL CI not green at the head'
  mutant "any agent answer is clean" 's/^    \*) soft "$what: the agent gave no valid verdict" ;;/    *) ;;/' 'FAIL the agent prints nothing'
  mutant "a HOLD is clean" 's/^    "HOLD "\*) hold .*/    "HOLD "*) ;;/' 'FAIL the agent says HOLD'
  mutant "CLEAN with a finding is clean" 's/^    "CLEAN none") ;;/    "CLEAN "*) ;;/' 'FAIL a CLEAN that names a finding'
  mutant "no diff cap" 's/\[ "$(wc -c <"$d")" -le "$DIFF_CAP" \] ||/true ||/' 'FAIL a compare diff over the cap'
  mutant "a tag is a pin" 's/\[\[ $ref =~ \^\[0-9a-f\]{40}\$ \]\] ||/true ||/' 'FAIL a tag, not a full sha'
  mutant "a new action passes" 's/\[ -n "$old" \] || { hold "action $path is new/true || { hold "action $path is new/' 'FAIL a new action'
  mutant "docker passes" 's/docker:\/\/\*) hold "a docker:\/\/ action ($u)"; continue ;;/docker:\/\/*) continue ;;/' 'FAIL a docker:// action'
  mutant "uses needs an @" 's/uses:\[\[:space:\]\]\*\[^#\[:space:\]\]" <<<"$diff"/uses:[[:space:]]*[^#[:space:]]+@" <<<"$diff"/' 'FAIL a docker:// action'
  mutant "a dropped pin is none" 's/  is_fleet "${u%%\/\*}" || touched=1/  :/' 'FAIL a PR that only drops a third-party pin'
  mutant "any author's cache" 's/select(.author.databaseId == $bot) | .body/.body/' 'FAIL a clean comment by another account'
  mutant "an old head's cache" 's/ | select(.h == $h) | .v\] | last/ | .v] | last/' 'FAIL a clean comment for an older head'
  mutant "an unanchored marker" 's/capture("^<!-- pin-vet/capture("<!-- pin-vet/' 'FAIL a marker not at the start'
  mutant "a new input passes" 's/\[ "$ol" != null \] || { hold "input $node is new/true || { hold "input $node is new/' 'FAIL a new input was not held as new'
  mutant "original may change" 's/\[ "$no" = "$oo" \] ||/true ||/' 'FAIL a node that changes what it follows'
  mutant "type may change" 's/\[ "$ntype" = "$otype" \] ||/true ||/' 'FAIL a forge change was not held as a type change'
  mutant "repo may change" 's/\[ "$src_new" = "$src_old" \] ||/true ||/' 'FAIL a node that changes owner'
  mutant "flake=false skips the agent" 's/if \[ "$isflake" = false \]; then/if false; then/' 'FAIL a flake=false source goes to the agent'
  mutant "any tarball is FlakeHub" 's/then hold "input $node is a tarball outside the FlakeHub map"; continue; fi/then agent+=("-input $node|x\/y|a|b"); continue; fi/' 'FAIL a tarball outside the FlakeHub map'
  mutant "FlakeHub unconfirmed" 's/\[ "$fh" = "$nrev" \] ||/true ||/' 'FAIL FlakeHub gives another rev'
  mutant "FlakeHub flake may change" 's/ || \[ "${BASH_REMATCH\[1\]}" != "$nflake" \]; then hold/; then hold/' 'FAIL a flake change was not held as one'
  mutant "FlakeHub original unchecked" 's/^        \[ "$(jq -r/        true || [ "$(jq -r/' 'FAIL a FlakeHub pin that follows another URL'
  mutant "other forges pass" 's/^      \*) hold "input $node is a $ntype source, which the vet cannot check" ;;/      *) ;;/' 'FAIL a gitlab source'
  # Locks read from `+++ b/` headers, which a binary-marked lock has none of.
  cat >"$T/m-headers.sed" <<'SED'
s|-e '/^diff --git a\\/\.\* b\\/\.\*\$/!d' -e 's#^diff --git a/\.\* b/(\.\*)\$#\\1#p'|-e '/^[+][+][+] b\\//!d' -e 's#^[+][+][+] b/(.*)$#\\1#p'|
SED
  mutant "text-diff locks only" "@$T/m-headers.sed" 'FAIL a binary-marked lock'
  mutant "an unreadable lock passes" 's/    soft "$f could not be compared"/    :/' 'FAIL a lock that cannot be read at the head'
  mutant "free text is parsed" "s/jq -r --arg c \"\$cats\" '.structured_output | select/jq -r --arg c \"\$cats\" '(.structured_output \/\/ (.result | fromjson?) \/\/ .) | select/" 'FAIL a bare-JSON answer'
  mutant "any category is echoed" 's/ and (.category as $k | $c | split(" ") | index($k)))/ and (.category | type == "string"))/' 'FAIL a HOLD with a category outside the enum'
  mutant "an array category" 's/ and (.category | type == "string") and / and /' 'FAIL a category that is an array'
  mutant "a FlakeHub timeout holds" 's/\[ -n "$fh" \] ||/true ||/' 'FAIL FlakeHub gives no rev'
  mutant "an unreadable compare holds" 's/^    "") soft "${what#-}: $src could not be compared" ;;//' 'FAIL a compare that cannot be read'
  mutant "long lines pass" 's/^  \[ "$(awk/  true || [ "$(awk/' 'FAIL a diff with a line over 2000 characters'
  mutant "a flake flip skips the agent" 's/ and $was.flake != false)/)/' 'FAIL a node flipped from flake=false'
  mutant "the live diff" 's|repos/$REPO/compare/$base_ref...$head" -H|repos/$REPO/compare/$base_ref...main" -H|' 'FAIL the PR diff was not read at the base and head shas'
fi

echo "pin-vet: $pass passed, $fail failed"
[ "$fail" = 0 ]
