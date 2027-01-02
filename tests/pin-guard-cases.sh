#!/usr/bin/env bash
# actions/pin-guard/pin-guard.sh against a stub gh, plus mutation checks. No token, no API call.
#
# The stub serves the PR diff from the file FAKE_DIFF (FAKE_DIFF_FAIL=1: the read fails),
# `pr view` as base B / head H, the merge base M from `compare`, and a flake.lock at a sha
# from the file "$FIX/lock-<sha>" (FAKE_LOCK_FAIL=1: every read fails). Fixtures model the
# real cases: free-rag #7 (a peter-evans/create-pull-request pin bump that merged itself),
# kattakath/.github #7 (a fleet-owned issue-keeper pin bump), and a nixpkgs lock bump.
# Usage: tests/pin-guard-cases.sh [script-under-test]
set -u
here=$(cd "$(dirname "$0")" && pwd)
sut=${1:-$here/../actions/pin-guard/pin-guard.sh}
t=$(mktemp -d)
FIX=$t/fix
pass=0 fail=0
mkdir -p "$t/bin" "$FIX"

cat >"$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$LOG"
case "$1 $2" in
  "pr diff") [ "${FAKE_DIFF_FAIL:-0}" = 1 ] && { echo "HTTP 406: diff too large" >&2; exit 1; }; cat "$FAKE_DIFF" ;;
  "pr view") echo "B H" ;;
  "pr merge") exit "${FAKE_DISABLE_FAIL:-0}" ;;
  "api graphql")
    case "$*" in
      *dequeuePullRequest*) exit "${FAKE_DEQ_FAIL:-0}" ;;
      *comments*) [ -n "${FAKE_VET:-}" ] || exit 1; cat "$FAKE_VET" ;;
      *) [ "${FAKE_STATE_FAIL:-0}" = 1 ] && exit 1; echo "${FAKE_STATE:-PR_x false false}" ;;
    esac ;;
  "api repos/"*/compare/*) echo M ;;
  "api repos/"*/contents/*)
    [ "${FAKE_LOCK_FAIL:-0}" = 1 ] && { echo "HTTP 502" >&2; exit 1; }
    sha=${2##*ref=}; f="$FIX/lock-$sha"
    [ -f "$f" ] || { echo "stub gh: no lock at $sha" >&2; exit 1; }
    cat "$f" ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 64 ;;
esac
EOF
chmod +x "$t/bin/gh"

# diff <file> <lines...>: a unified diff of one file, lines given with their +/- sign.
diff_of() {
  local f=$1
  shift
  printf 'diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1,3 +1,3 @@\n' "$f" "$f" "$f" "$f"
  printf '%s\n' "$@"
}
# lock <node=owner:rev>...: a flake.lock with those github nodes (root + inputs).
lock() {
  local kv args=()
  for kv in "$@"; do args+=("$kv"); done
  printf '%s\n' "${args[@]}" | jq -Rn '[inputs | capture("(?<n>[^=]+)=(?<o>[^:]+):(?<r>.*)")]
    | {nodes: ({root: {inputs: (map({(.n): .n}) | add)}}
       + (map({(.n): {locked: {type: "github", owner: .o, repo: .n, rev: .r}}}) | add)), root: "root", version: 7}'
}

# run <name> <want: allowed true|false> ; env FAKE_DIFF FAKE_DIFF_FAIL FAKE_LOCK_FAIL
run() {
  local name=$1 want=$2 got
  : >"$t/log"
  : >"$t/out.gh"
  LOG="$t/log" PATH="$t/bin:$PATH" GH_REPO=o/r PR_NUMBER=7 GITHUB_OUTPUT="$t/out.gh" FIX="$FIX" \
    bash "$sut" >"$t/out" 2>&1
  got=$?
  local allowed
  allowed=$(sed -n 's/^allowed=//p' "$t/out.gh")
  if [ "$got" = 0 ] && [ "$allowed" = "$want" ]; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    echo "FAIL $name: exit $got allowed=$allowed, want 0 allowed=$want"
    sed 's/^/  | /' "$t/out"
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
export FAKE_DIFF FAKE_DIFF_FAIL FAKE_LOCK_FAIL FIX DISARM FAKE_STATE FAKE_STATE_FAIL FAKE_DISABLE_FAIL FAKE_DEQ_FAIL
W=.github/workflows/x.yml

# Third-party `uses:` pin bump (free-rag #7): refuse, and the log names the action.
diff_of "$W" '-        uses: peter-evans/create-pull-request@5f6978faf089d4d20b00c7766989d076bb2fc7f1 # v8.1.1' \
  '+        uses: peter-evans/create-pull-request@197560e40247a4a511e4a792e6dbcfbcabd37b03 # v8.1.4' >"$t/d1"
FAKE_DIFF=$t/d1 run "third-party uses: bump" false
check "the refusal does not name the action" grep -q 'not arming #7: uses: peter-evans/create-pull-request@' "$t/out"
check "the refusal does not say it waits for pin-vet" grep -q 'held until pin-vet says CLEAN for its head' "$t/out"
check "a refusal did not write vetted=false" grep -qx 'vetted=false' "$t/out.gh"

# pin-vet (opt-in, VET_BOT_ID): only the bot's `clean` comment for the CURRENT head lifts a
# refusal, and never a fail-closed one.
H40=ffffffffffffffffffffffffffffffffffffffff O40=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee
vet() { # vet <author id> <head in the marker> <verdict>
  jq -nc --argjson id "$1" --arg h "$2" --arg v "$3" --arg cur "$H40" \
    '{data: {repository: {pullRequest: {headRefOid: $cur, comments: {nodes: [
       {author: {databaseId: 1}, body: "unrelated"},
       {author: {databaseId: $id}, body: "<!-- pin-vet head=\($h) verdict=\($v) -->\n**pin-vet**"}]}}}}}' >"$t/vet.json"
}
export VET_BOT_ID FAKE_VET
vet 42 "$H40" clean
FAKE_VET=$t/vet.json VET_BOT_ID=42 FAKE_DIFF=$t/d1 run "a clean vet for this head by the bot" true
check "a vetted allow did not write vetted=true" grep -qx 'vetted=true' "$t/out.gh"
FAKE_VET=$t/vet.json VET_BOT_ID="" FAKE_DIFF=$t/d1 run "a clean vet, but vet-bot-id unset" false
vet 43 "$H40" clean
FAKE_VET=$t/vet.json VET_BOT_ID=42 FAKE_DIFF=$t/d1 run "a clean vet by another account" false
vet 42 "$O40" clean
FAKE_VET=$t/vet.json VET_BOT_ID=42 FAKE_DIFF=$t/d1 run "a clean vet for an older head" false
vet 42 "$H40" hold
FAKE_VET=$t/vet.json VET_BOT_ID=42 FAKE_DIFF=$t/d1 run "a hold vet" false
vet 42 "$H40" clean
FAKE_VET="" VET_BOT_ID=42 FAKE_DIFF=$t/d1 run "a vet read that fails" false
FAKE_VET=$t/vet.json VET_BOT_ID=42 FAKE_DIFF=$t/d1 FAKE_DIFF_FAIL=1 run "a clean vet over a fail-closed refusal" false
vet 0 "$H40" clean # an unset org variable must never match an id-less author
FAKE_VET=$t/vet.json VET_BOT_ID=0 FAKE_DIFF=$t/d1 run "vet-bot-id 0" false

# Fleet-owned pin bump (kattakath/.github #7): arm, both owners, any case.
diff_of "$W" '-      - uses: kattakath/.github/actions/issue-keeper@aaaa # v1.0.2' \
  '+      - uses: kattakath/.github/actions/issue-keeper@bbbb # v1.1.0' \
  '+      - uses: IsmailKattakath/repo-kit/.github/workflows/x.yml@cccc' >"$t/d2"
FAKE_DIFF=$t/d2 run "fleet-owned uses: bump" true

# A comment naming a third-party action, and a local path: not pins. Arm.
diff_of "$W" '+# uses: peter-evans/create-pull-request@v9 is the upstream' \
  '+      - uses: ./.github/workflows/auto-merge.yml' '+    run: echo hi' >"$t/d3"
FAKE_DIFF=$t/d3 run "comment and local path" true

# A container image is third-party.
diff_of "$W" '+      - uses: docker://alpine:3.20' >"$t/d4"
FAKE_DIFF=$t/d4 run "docker image" false

# flake.lock: a fleet input bumped, a third-party one untouched: arm.
lock "repo-kit=ismailkattakath:r1" "nixpkgs=NixOS:n1" >"$FIX/lock-M"
lock "repo-kit=ismailkattakath:r2" "nixpkgs=NixOS:n1" >"$FIX/lock-H"
diff_of flake.lock '-      "rev": "r1",' '+      "rev": "r2",' >"$t/d5"
FAKE_DIFF=$t/d5 run "fleet flake input bumped" true
# ... and the third-party one bumped too: refuse, naming the input.
lock "repo-kit=ismailkattakath:r2" "nixpkgs=NixOS:n2" >"$FIX/lock-H"
FAKE_DIFF=$t/d5 run "third-party flake input bumped" false
check "the refusal does not name nixpkgs" grep -q 'flake.lock input nixpkgs (owner NixOS)' "$t/out"
check "the fleet input was refused" sh -c "! grep -q 'input repo-kit' '$t/out'"
# A lock that compares against the merge base, not the base tip.
check "the lock was not read at the merge base" grep -q 'contents/flake.lock?ref=M' "$t/log"

# A new flake.lock: every input is new, so a third-party one refuses.
printf 'diff --git a/sub/flake.lock b/sub/flake.lock\nnew file mode 100644\n--- /dev/null\n+++ b/sub/flake.lock\n@@ -0,0 +1 @@\n+{}\n' >"$t/d6"
FAKE_DIFF=$t/d6 run "new lock with a third-party input" false

# FAIL CLOSED: an unreadable diff or lock refuses.
FAKE_DIFF=$t/d1 FAKE_DIFF_FAIL=1 run "diff unreadable" false
lock "repo-kit=ismailkattakath:r2" "nixpkgs=NixOS:n1" >"$FIX/lock-H"
FAKE_DIFF=$t/d5 FAKE_LOCK_FAIL=1 run "lock unreadable" false

# A lock with no text diff (binary or -diff in .gitattributes) is seen from the header: refuse.
printf 'diff --git a/flake.lock b/flake.lock\nindex 1..2 100644\nBinary files a/flake.lock and b/flake.lock differ\n' >"$t/d7"
FAKE_DIFF=$t/d7 run "binary lock" false

# Owners: a gitlab node's owner is another forge's namespace; a look-alike host is not
# github.com; a git URL on github.com under a fleet owner is fleet.
node() { # node <name> <locked json>: a lock with one node
  jq -n --arg n "$1" --argjson l "$2" '{nodes: {root: {inputs: {($n): $n}}, ($n): {locked: $l}}, root: "root", version: 7}'
}
node x '{"type":"gitlab","owner":"kattakath","repo":"x","rev":"1"}' >"$FIX/lock-M"
node x '{"type":"gitlab","owner":"kattakath","repo":"x","rev":"2"}' >"$FIX/lock-H"
FAKE_DIFF=$t/d5 run "gitlab owner kattakath" false
node x '{"type":"tarball","url":"https://notgithub.com/kattakath/x/archive/1.tar.gz"}' >"$FIX/lock-M"
node x '{"type":"tarball","url":"https://notgithub.com/kattakath/x/archive/2.tar.gz"}' >"$FIX/lock-H"
FAKE_DIFF=$t/d5 run "look-alike host" false
node x '{"type":"git","url":"git+https://github.com/kattakath/x","rev":"1"}' >"$FIX/lock-M"
node x '{"type":"git","url":"git+https://github.com/kattakath/x","rev":"2"}' >"$FIX/lock-H"
FAKE_DIFF=$t/d5 run "git URL on github.com, fleet owner" true

# DISARM: a refused PR armed earlier is disarmed, and taken out of the merge queue.
FAKE_DIFF=$t/d1 DISARM=true FAKE_STATE="PR_x true false" run "refused, armed" false
check "an armed refused PR was not disarmed" grep -qxF 'pr merge 7 --repo o/r --disable-auto' "$t/log"
FAKE_DIFF=$t/d1 DISARM=true FAKE_STATE="PR_x false true" run "refused, queued" false
check "a queued refused PR was not dequeued" grep -q 'dequeuePullRequest' "$t/log"
check "a PR that was not armed was disarmed" sh -c "! grep -q 'pr merge' '$t/log'"
FAKE_DIFF=$t/d2 DISARM=true FAKE_STATE="PR_x true true" run "allowed, armed" true
check "an allowed PR was disarmed" sh -c "! grep -qE 'pr merge|graphql' '$t/log'"
FAKE_DIFF=$t/d1 FAKE_STATE="PR_x true false" run "refused, DISARM unset" false
check "DISARM unset still disarmed" sh -c "! grep -q 'pr merge' '$t/log'"
# A refused PR left armed is red.
red() { # red <name>: the run must exit non-zero
  : >"$t/log"
  if LOG="$t/log" PATH="$t/bin:$PATH" GH_REPO=o/r PR_NUMBER=7 FIX="$FIX" bash "$sut" >"$t/out" 2>&1; then
    fail=$((fail + 1))
    echo "FAIL $1: exit 0, want red"
  else pass=$((pass + 1)); fi
}
FAKE_DIFF=$t/d1 DISARM=true FAKE_STATE="PR_x true false" FAKE_DISABLE_FAIL=1 red "disarm failed"
FAKE_DIFF=$t/d1 DISARM=true FAKE_STATE="PR_x false true" FAKE_DEQ_FAIL=1 red "dequeue failed"
FAKE_DIFF=$t/d1 DISARM=true FAKE_STATE_FAIL=1 red "arm state unreadable"
FAKE_DIFF=$t/d1 DISARM=true FAKE_STATE="null false false" red "PR not found"

# Bad input is an error, not a decision.
: >"$t/log"
LOG="$t/log" PATH="$t/bin:$PATH" GH_REPO=o/r PR_NUMBER='7; rm' bash "$sut" >/dev/null 2>&1
check "a non-numeric PR_NUMBER was accepted" test $? = 64

# The wiring (yq): auto-merge.yml and arm-dependabot.yml run pin-guard by full SHA before
# `land`, and `land` runs only when it allowed. arm-dependabot.yml runs one `arm` job per
# listed PR, and pin-guard and land must both read that job's PR. Skipped for a mutant run
# (it tests the script, not the workflow).
# wiring <file> <pr expression>: prints one FAIL line per broken wire, nothing when sound.
wiring() {
  local f=$1 pr=$2 n
  n=$(basename "$f")
  # shellcheck disable=SC2016 # yq expressions
  {
    [ "$("$yq" '[.jobs.arm.steps[].id | select(. != null)] | join(" ")' "$f")" = "app-token pin-guard land" ] ||
      echo "FAIL $n: arm's steps are not app-token, pin-guard, land"
    grep -qE '^ +uses: kattakath/\.github/actions/pin-guard@[0-9a-f]{40} ' "$f" ||
      echo "FAIL $n: pin-guard is not pinned by a full SHA"
    [ "$("$yq" '.jobs.arm.steps[] | select(.id == "land") | .if' "$f")" = "steps.pin-guard.outputs.allowed == 'true'" ] ||
      echo "FAIL $n: land is not gated on pin-guard"
    [ "$("$yq" '.jobs.arm.steps[] | select(.id == "pin-guard") | .with.pr-number' "$f")" = "$pr" ] ||
      echo "FAIL $n: pin-guard does not read $pr"
    [ "$("$yq" '.jobs.arm.steps[] | select(.id == "pin-guard") | .with.disarm' "$f")" = true ] ||
      echo "FAIL $n: pin-guard does not disarm"
  }
}
if [ -z "${1:-}" ]; then
  yq=${YQ:-yq}
  wfd="$here/../.github/workflows"
  am="$wfd/auto-merge.yml"
  ad="$wfd/arm-dependabot.yml"
  # shellcheck disable=SC2016 # GitHub expressions, not shell
  {
    check "auto-merge.yml's wiring" test -z "$(wiring "$am" '${{ github.event.pull_request.number }}' | tee /dev/stderr)"
    check "arm-dependabot.yml's wiring" test -z "$(wiring "$ad" '${{ matrix.pr }}' | tee /dev/stderr)"
    check "arm-dependabot.yml's land does not read the matrix PR" test \
      "$("$yq" '.jobs.arm.steps[] | select(.id == "land") | .env.PR_NUMBER' "$ad")" = '${{ matrix.pr }}'
    check "arm-dependabot.yml's matrix is not the listed PRs" test \
      "$("$yq" '.jobs.arm.strategy.matrix.pr' "$ad")" = '${{ fromJSON(needs.list.outputs.prs) }}'
    # Wiring mutants: each broken wire must be reported.
    wmut() { # wmut <what> <yq edit> <FAIL text>
      "$yq" "$2" "$ad" >"$t/ad.yml"
      if wiring "$t/ad.yml" '${{ matrix.pr }}' | grep -cF -- "$3" >/dev/null; then pass=$((pass + 1)); else
        fail=$((fail + 1))
        echo "FAIL wiring mutation ($1): not reported"
      fi
    }
    wmut "land ungated" 'del(.jobs.arm.steps[] | select(.id == "land") | .if)' 'land is not gated'
    wmut "pin-guard removed" 'del(.jobs.arm.steps[] | select(.id == "pin-guard"))' "arm's steps are not"
    wmut "pin-guard reads another PR" '(.jobs.arm.steps[] | select(.id == "pin-guard") | .with.pr-number) = "1"' 'does not read'
    wmut "no disarm" '(.jobs.arm.steps[] | select(.id == "pin-guard") | .with.disarm) = "false"' 'does not disarm'
  }
fi

# Mutation checks: each guard, removed, MUST fail a case above, or the cases prove nothing.
mutant() { # mutant <what> <sed expression> <FAIL line it must produce>
  sed "$2" "$sut" >"$t/mutant.sh"
  if cmp -s "$sut" "$t/mutant.sh"; then
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the text was not found, so the mutant is unchanged"
  elif ! bash -n "$t/mutant.sh"; then # a mutant that does not parse fails every case: proves nothing
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the mutant does not parse"
  elif PIN_GUARD_MUTANT=1 bash "$0" "$t/mutant.sh" | grep -qF -- "$3"; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the mutant passed the case meant to catch it"
  fi
}
# shellcheck disable=SC2016 # sed expressions over script text
if [ -z "${PIN_GUARD_MUTANT:-}" ]; then
  mutant "every owner is fleet" 's/^is_fleet() {.*/is_fleet() { return 0; }/' 'FAIL third-party uses: bump'
  mutant "a diff error fails open" 's/  reasons+=("its diff could not be read (fail closed)")/  :/' 'FAIL diff unreadable'
  mutant "a lock error fails open" 's/      reasons+=("$f could not be compared (fail closed)")/      :/' 'FAIL lock unreadable'
  mutant "no disarm" 's/; then disarm; fi$/; then :; fi/' 'FAIL an armed refused PR was not disarmed'
  mutant "a failed disarm is green" 's/--disable-auto ||$/--disable-auto || true ||/' 'FAIL disarm failed'
  mutant "a null PR reads as unarmed" 's/  if \[ -z "$id" \] || \[ "$id" = null \]; then/  if false; then/' 'FAIL PR not found'
  mutant "a binary lock is unseen" 's/      reasons+=("$f has no text diff (fail closed)")/      :/' 'FAIL binary lock'
  mutant "any forge owner is trusted" 's/if .locked.type == "github" then .locked.owner else null end/.locked.owner/' 'FAIL gitlab owner kattakath'
  mutant "any author's vet counts" 's/select(.author.databaseId == $bot) | .body/.body/' 'FAIL a clean vet by another account'
  mutant "an old head's vet counts" 's/ | select(.h == $h) | .v\] | last/ | .v] | last/' 'FAIL a clean vet for an older head'
  mutant "a hold vet counts" 's/  \[ "$h" = clean \]$/  [ -n "$h" ]/' 'FAIL a hold vet'
  mutant "a vet lifts fail-closed" "s/if ! grep -qF '(fail closed)' <<<\"\$reason\" \&\& vetted_clean; then/if vetted_clean; then/" 'FAIL a clean vet over a fail-closed refusal'
  mutant "vet on without an id" 's/  \[\[ ${VET_BOT_ID:-} =~ ^\[1-9\]\[0-9\]\*$ \]\] || return 1/  :/' 'FAIL vet-bot-id 0'
  mutant "unanchored github.com" 's/capture("^\[a-z+\]+:\/\/(\[^\/@\]+@)?github/capture("github/' 'FAIL look-alike host'
  mutant "comments count" 's/(-\[\[:space:\]\]+)?uses:/(#[[:space:]]*)?(-[[:space:]]+)?uses:/' 'FAIL comment and local path'
fi

echo "pin-guard: $pass passed, $fail failed"
[ "$fail" = 0 ]
