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
export FAKE_DIFF FAKE_DIFF_FAIL FAKE_LOCK_FAIL FIX
W=.github/workflows/x.yml

# Third-party `uses:` pin bump (free-rag #7): refuse, and the log names the action.
diff_of "$W" '-        uses: peter-evans/create-pull-request@5f6978faf089d4d20b00c7766989d076bb2fc7f1 # v8.1.1' \
  '+        uses: peter-evans/create-pull-request@197560e40247a4a511e4a792e6dbcfbcabd37b03 # v8.1.4' >"$t/d1"
FAKE_DIFF=$t/d1 run "third-party uses: bump" false
check "the refusal does not name the action" grep -q 'not arming #7: uses: peter-evans/create-pull-request@' "$t/out"
check "the refusal does not say a human merges it" grep -q 'a human merges it' "$t/out"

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

# Bad input is an error, not a decision.
: >"$t/log"
LOG="$t/log" PATH="$t/bin:$PATH" GH_REPO=o/r PR_NUMBER='7; rm' bash "$sut" >/dev/null 2>&1
check "a non-numeric PR_NUMBER was accepted" test $? = 64

# The wiring (yq): auto-merge.yml runs pin-guard by full SHA before `land`, and `land` runs
# only when it allowed. Skipped for a mutant run (it tests the script, not the workflow).
if [ -z "${1:-}" ]; then
  am="$here/../.github/workflows/auto-merge.yml"
  yq=${YQ:-yq}
  # shellcheck disable=SC2016 # yq expressions
  {
    check "auto-merge.yml's steps are not app-token, pin-guard, land" test \
      "$("$yq" '[.jobs.arm.steps[].id] | join(" ")' "$am")" = "app-token pin-guard land"
    check "pin-guard is not pinned by a full SHA" grep -qE '^ +uses: kattakath/\.github/actions/pin-guard@[0-9a-f]{40} ' "$am"
    check "land is not gated on pin-guard" test \
      "$("$yq" '.jobs.arm.steps[] | select(.id == "land") | .if' "$am")" = "steps.pin-guard.outputs.allowed == 'true'"
  }
fi

# Mutation checks: each guard, removed, MUST fail a case above, or the cases prove nothing.
mutant() { # mutant <what> <sed expression> <FAIL line it must produce>
  sed "$2" "$sut" >"$t/mutant.sh"
  if cmp -s "$sut" "$t/mutant.sh"; then
    fail=$((fail + 1))
    echo "FAIL mutation ($1): the text was not found, so the mutant is unchanged"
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
  mutant "comments count" 's/(-\[\[:space:\]\]+)?uses:/(#[[:space:]]*)?(-[[:space:]]+)?uses:/' 'FAIL comment and local path'
fi

echo "pin-guard: $pass passed, $fail failed"
[ "$fail" = 0 ]
