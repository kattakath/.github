#!/usr/bin/env bash
# update-flake-lock.yml's pre-land hook, three jobs: `lockfile` (bump, PR), `pre-land` (the
# caller's command, WITHOUT the App token), `finish` (applies the command's patch, pushes,
# lands, pings). What a caller that sets nothing gets, where the App token may and may not
# go, what the scripts do, plus mutation checks. No token, no network.
#
# Part 1 reads the workflow with yq. Part 2 runs the jobs' `run:` blocks, extracted with yq,
# in order: the pre-land job's in one clone, finish's in a FRESH empty directory (a hosted
# runner gives each job a new VM), against a local bare repo standing in for github.com (git
# url.insteadOf) and a stub gh. The heartbeat block runs against a stub curl.
# Usage: tests/pre-land-cases.sh [workflow-file]   (env YQ: a yq v4 binary, default `yq`)
set -u
here=$(cd "$(dirname "$0")" && pwd)
wf=${1:-$here/../.github/workflows/update-flake-lock.yml}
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
eq() { [ "$1" = "$2" ] || { echo "  got: $1" >&2; return 1; }; }
y() { "$yq" "$1" "$wf"; }
ok_pre="contains(fromJSON('[\"success\",\"skipped\"]'), needs.pre-land.result)"
# `secrets` bare, not `secrets.`: toJSON(secrets) and secrets[...] read them too.
secret_re='steps\\.app-token|secrets|app-private-key'

# ---- Part 1: shape ---------------------------------------------------------------------
# shellcheck disable=SC2016 # yq expressions and ${{ }} literals, not shell
{
  check "runs-on default is not ubuntu-24.04" eq "$(y '.on.workflow_call.inputs.runs-on.default')" ubuntu-24.04
  check "a job does not read inputs.runs-on" eq "$(y '[.jobs[] | .runs-on] | unique | join(" ")')" '${{ inputs.runs-on }}'
  check "pre-land-run default is not empty" eq "$(y '.on.workflow_call.inputs.pre-land-run.default')" ""
  check "pre-land-run is required" eq "$(y '.on.workflow_call.inputs.pre-land-run.required')" false
  check "pre-land-commit-msg is required" eq "$(y '.on.workflow_call.inputs.pre-land-commit-msg.required')" false
  check "the jobs are not lockfile, pre-land, finish" eq "$(y '.jobs | keys | join(" ")')" "lockfile pre-land finish"
  check "a workflow- or job-level env exists (every step would inherit it)" eq \
    "$(y '((.env // {}) | length) + ([.jobs[] | (.env // {}) | length] | .[0] + .[1] + .[2])')" 0

  # lockfile: bump and PR only; it never sees the command.
  check "lockfile's steps changed" eq "$(y '[.jobs.lockfile.steps[].id | select(. != null)] | join(" ")')" \
    "app-token ref-check updatable-inputs update"
  check "lockfile does not output the PR number" eq "$(y '.jobs.lockfile.outputs.pr-number')" '${{ steps.update.outputs.pull-request-number }}'
  check "lockfile reads pre-land-run" eq "$(y '[.jobs.lockfile | .. | select(tag == "!!str") | select(test("inputs\\.pre-land"))] | length')" 0
  check "the checkout persists credentials" eq \
    "$(y '.jobs.lockfile.steps[] | select((.uses // "") | test("^actions/checkout@")) | .with.persist-credentials')" false

  # pre-land: the command, with no App token and no action that runs after it.
  check "pre-land does not need lockfile" eq "$(y '.jobs.pre-land.needs')" lockfile
  check "pre-land is not gated on pre-land-run and a PR" eq "$(y '.jobs.pre-land.if')" \
    "inputs.pre-land-run != '' && needs.lockfile.outputs.pr-number != ''"
  check "pre-land's permissions are not contents: read only" eq "$(y '.jobs.pre-land.permissions | to_entries | map(.key + "=" + .value) | join(" ")')" "contents=read"
  check "pre-land's steps changed" eq "$(y '[.jobs.pre-land.steps[] | (.id // .uses)] | map(sub("@.*"; "")) | join(" ")')" \
    "fetch cachix/install-nix-action run diff"
  check "pre-land reads a token of the App's or a secret" eq "$(y "[.jobs.pre-land | .. | select(tag == \"!!str\") | select(test(\"$secret_re\"))] | length")" 0
  check "the command's step env is not exactly PRE_LAND_RUN" eq "$(y '.jobs.pre-land.steps[] | select(.id == "run") | .env | keys | join(" ")')" PRE_LAND_RUN
  check "pre-land's outputs are not base and patch from its steps" eq \
    "$(y '.jobs.pre-land.outputs | to_entries | map(.key + "=" + .value) | join(" ")')" \
    'base=${{ steps.fetch.outputs.base }} patch=${{ steps.diff.outputs.patch }}'

  # finish: no code of the repo's, no command; it runs even when pre-land is skipped.
  check "finish does not need lockfile and pre-land" eq "$(y '.jobs.finish.needs | join(" ")')" "lockfile pre-land"
  check "finish is not gated on !cancelled()" eq "$(y '.jobs.finish.if')" '${{ !cancelled() }}'
  check "finish's steps changed" eq "$(y '[.jobs.finish.steps[] | (.id // .name)] | join(" ")')" \
    "Fail closed on a missing App key app-token pre-land-push land Heartbeat ping"
  check "finish uses an action other than create-github-app-token" eq \
    "$(y '[.jobs.finish.steps[] | select(.uses != null) | .uses | sub("@.*"; "")] | join(" ")')" actions/create-github-app-token
  check "finish reads pre-land-run" eq "$(y '[.jobs.finish | .. | select(tag == "!!str") | select(test("inputs\\.pre-land-run"))] | length')" 0
  check "the push step is not gated on pre-land's success and a patch" eq "$(y '.jobs.finish.steps[] | select(.id == "pre-land-push") | .if')" \
    "needs.lockfile.result == 'success' && needs.pre-land.result == 'success' && needs.pre-land.outputs.patch != ''"
  check "the push step does not take its patch and base from pre-land" eq \
    "$(y '.jobs.finish.steps[] | select(.id == "pre-land-push") | .env.PATCH_B64 + " " + .env.BASE')" \
    '${{ needs.pre-land.outputs.patch }} ${{ needs.pre-land.outputs.base }}'
  check "the token steps are not gated on lockfile success, a PR and pre-land ok" eq \
    "$(y '[.jobs.finish.steps[0:2][] | .if] | unique | join(" | ")')" \
    "needs.lockfile.result == 'success' && needs.lockfile.outputs.pr-number != '' && $ok_pre"
  check "the heartbeat does not see both jobs' results" eq \
    "$(y '.jobs.finish.steps[] | select(.name == "Heartbeat ping") | .env.LOCKFILE + " " + .env.PRE_LAND')" \
    '${{ needs.lockfile.result }} ${{ needs.pre-land.result }}'

  # Across the file.
  check "the workflow's permissions are not contents: read only" eq "$(y '.permissions | to_entries | map(.key + "=" + .value) | join(" ")')" "contents=read"
  check "lockfile or finish sets its own permissions" eq "$(y '[.jobs.lockfile.permissions, .jobs.finish.permissions] | map(select(. != null)) | length')" 0
  check "the push forces" eq "$(y '.jobs.finish.steps[] | select(.id == "pre-land-push") | .run | test("--force|push [^\n]*-f |[^a-z]\\+HEAD:")')" false
  check "the heartbeat is not gated on schedule, a slug and !cancelled()" eq \
    "$(y '.jobs.finish.steps[] | select(.name == "Heartbeat ping") | .if')" "github.event_name == 'schedule' && inputs.heartbeat-slug != '' && !cancelled()"
  check "the set of steps that hold the App token or a secret changed" eq \
    "$(y "[.jobs | to_entries[] | .key as \$j | .value.steps[] | select([.. | select(tag == \"!!str\") | select(test(\"$secret_re\"))] | length > 0) | \$j + \":\" + (.id // .name // (.uses | sub(\"@.*\"; \"\")))] | join(\" \")")" \
    "lockfile:Fail closed on a missing App key lockfile:app-token lockfile:actions/checkout lockfile:update finish:Fail closed on a missing App key finish:app-token finish:pre-land-push finish:land finish:Heartbeat ping"
  check "a step writes GITHUB_ENV, GITHUB_PATH or nix.conf (a way into later steps)" eq \
    "$(y '[.jobs[].steps[].run // "" | select(test("GITHUB_ENV|GITHUB_PATH|nix\\.conf"))] | length')" 0
  check "nix.conf gets a token of the App's" eq \
    "$(y '[.jobs[].steps[] | select((.uses // "") | test("^cachix/install-nix-action@")) | .. | select(tag == "!!str") | select(test("app-token|access-tokens|github_access_token"))] | length')" 0
  check "install-nix-action is not in lockfile and pre-land (the nix.conf check would be vacuous)" eq \
    "$(y '[.jobs | to_entries[] | select([.value.steps[] | select((.uses // "") | test("^cachix/install-nix-action@"))] | length > 0) | .key] | join(" ")')" "lockfile pre-land"
}
for b in pre-land:fetch pre-land:diff finish:pre-land-push; do
  "$yq" ".jobs.${b%%:*}.steps[] | select(.id == \"${b#*:}\") | .run" "$wf" >"$t/${b#*:}.sh"
  check "no ${b#*:} block in the workflow" test -s "$t/${b#*:}.sh"
done
"$yq" '.jobs.pre-land.steps[] | select(.id == "run") | .run' "$wf" >"$t/run.sh"
"$yq" '.jobs.finish.steps[] | select(.name == "Heartbeat ping") | .run' "$wf" >"$t/ping.sh"

# ---- Part 2: the scripts ---------------------------------------------------------------
mkdir -p "$t/bin" "$t/rt"
cat >"$t/bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "api users/ci-bot[bot]") echo 123 ;;
  *) echo "stub gh: unexpected: $*" >&2; exit 64 ;;
esac
EOF
cat >"$t/bin/curl" <<'EOF'
#!/usr/bin/env bash
for a; do case "$a" in https://*) echo "$a" >>"$PINGS" ;; esac; done
EOF
chmod +x "$t/bin/gh" "$t/bin/curl"
export GIT_AUTHOR_NAME=T GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=T GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
# github.com/o/r -> the local bare repo, for the blocks' own `git fetch/push https://...`.
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$t/origin.git.insteadOf" GIT_CONFIG_VALUE_0=https://github.com/o/r
B=update_flake_lock_action

fresh() { # a bare origin with main and the bump branch one commit ahead
  rm -rf "$t/origin.git" "$t/seed" "$t/pl" "$t/fin"
  git init -q --bare -b main "$t/origin.git"
  git init -q -b main "$t/seed"
  (cd "$t/seed" && echo 1 >flake.lock && git add -A && git commit -q -m init &&
    git remote add origin "$t/origin.git" && git push -q origin main &&
    git checkout -q -b "$B" && echo 2 >flake.lock && git commit -q -am bump && git push -q origin "$B")
  before=$(git -C "$t/origin.git" rev-parse "$B")
  mkdir "$t/pl" "$t/fin"
}
outv() { sed -n "s/^$1=//p" "$t/gho" | tail -1; }
# run <name> <want-exit> <command> [between]: pre-land's blocks in $t/pl, then (when the
# patch is not empty, as the step's `if`) finish's push block in the empty $t/fin; `between`
# runs just before the push (to move the branch under it).
run() {
  local name=$1 want=$2 got
  fresh
  : >"$t/gho"
  (
    cd "$t/pl" || exit 99
    GITHUB_OUTPUT="$t/gho" GH_TOKEN=tok-read REPO=o/r BRANCH=$B bash -e "$t/fetch.sh" || exit
    T_KEEP="$t/keep.bin" PRE_LAND_RUN="$3" bash -e "$t/run.sh" || exit
    GITHUB_OUTPUT="$t/gho" BRANCH=$B BASE="$(outv base)" bash -e "$t/diff.sh" || exit
    [ -n "$(outv patch)" ] || exit 0
    eval "${4:-:}"
    cd "$t/fin" || exit 99
    PATH="$t/bin:$PATH" RUNNER_TEMP="$t/rt" GH_TOKEN=tok-app REPO=o/r BRANCH=$B BASE="$(outv base)" \
      PATCH_B64="$(outv patch)" PRE_LAND_COMMIT_MSG="pkgs: follow the bump" APP_SLUG=ci-bot bash -e "$t/pre-land-push.sh"
  ) >"$t/out" 2>&1
  got=$?
  after=$(git -C "$t/origin.git" rev-parse "$B")
  if [ "$got" = "$want" ]; then ok; else
    bad "$name: exit $got, want $want"
    sed 's/^/  | /' "$t/out"
  fi
}
moved() { [ "$after" != "$before" ]; }
same() { [ "$after" = "$before" ]; }

# A change: one commit on the PR's branch, by the App's bot, with the given message.
run "the command changes the tree" 0 'echo synced > sdk.pin'
check "the change was not pushed to the PR's branch" moved
check "the push was not a fast-forward" git -C "$t/origin.git" merge-base --is-ancestor "$before" "$after"
check "the commit is not by the App's bot" eq "$(git -C "$t/origin.git" log -1 --format='%an <%ae>' "$B")" \
  'ci-bot[bot] <123+ci-bot[bot]@users.noreply.github.com>'
check "the commit message is not pre-land-commit-msg" eq "$(git -C "$t/origin.git" log -1 --format=%s "$B")" 'pkgs: follow the bump'
check "the pushed tree lacks the command's file" eq "$(git -C "$t/origin.git" show "$B:sdk.pin")" synced
check "the command did not run on the PR's branch" eq "$(git -C "$t/origin.git" show "$B:flake.lock")" 2
check "a token was written to .git/config" sh -c "! grep -qi extraheader '$t/pl/.git/config' '$t/fin/.git/config'"

# What survives the patch trip: a new binary file, a deletion, a mode change, a new dir.
# shellcheck disable=SC2016 # the command is expanded by the step, not here
run "the command makes a binary, deletes, chmods" 0 'head -c 3000 /dev/urandom > blob.bin; cp blob.bin "$T_KEEP"; git rm -q flake.lock; mkdir -p d; printf "#!/bin/sh\n" > d/x.sh; chmod +x d/x.sh'
check "a binary file did not survive byte for byte" sh -c "git -C '$t/origin.git' show '$B:blob.bin' | cmp -s - '$t/keep.bin'"
check "a deletion did not survive" sh -c "! git -C '$t/origin.git' cat-file -e '$B:flake.lock' 2>/dev/null"
check "an exec bit did not survive" eq "$(git -C "$t/origin.git" ls-tree "$B" d/x.sh | cut -c1-6)" 100755

run "the command changes nothing" 0 'true'
check "an unchanged tree was pushed" same
check "an unchanged tree did not say so" grep -q 'pre-land: no change' "$t/out"

run "the command fails" 1 'echo half > sdk.pin; exit 1'
check "a failed command still pushed" same

run "the command commits its change" 1 'echo x > sdk.pin; git add -A; git commit -q -m sneaky'
check "a command's own commit was pushed" same

run "the command leaves the PR's branch" 1 'git checkout -q -b other; echo x > sdk.pin'
check "a command off the PR's branch still pushed" same

run "the change is over the cap" 1 'head -c 200000 /dev/urandom > big.bin'
check "an over-cap change was pushed" same

run "the branch moved before the push" 1 'echo y > sdk.pin' \
  "git -C $t/seed commit -q --allow-empty -m race && git -C $t/seed push -q origin $B"
check "a patch was pushed onto a moved branch" eq "$(git -C "$t/origin.git" log -1 --format=%s "$B")" race

# The patch is data: one that writes under .git/ is refused, and nothing is pushed. This pins
# UPSTREAM behaviour (git apply's "invalid path"), like a pin check: no guard of ours to
# mutate. It fails the day a git on the runner stops refusing.
fresh
(cd "$t/seed" && mkdir -p x && printf '#!/bin/sh\ntouch %s/pwned\n' "$t" >x/pre-commit && git add -A && git diff --cached --binary) |
  sed 's#x/pre-commit#.git/hooks/pre-commit#g' | gzip -9n | base64 | tr -d '\n' >"$t/evil"
(cd "$t/fin" && PATH="$t/bin:$PATH" RUNNER_TEMP="$t/rt" GH_TOKEN=tok-app REPO=o/r BRANCH=$B BASE="$before" \
  PATCH_B64="$(cat "$t/evil")" PRE_LAND_COMMIT_MSG=m APP_SLUG=ci-bot bash -e "$t/pre-land-push.sh") >"$t/out" 2>&1
check "a patch into .git/ was applied" test $? -ne 0
check "a patch into .git/ planted a hook" test ! -e "$t/fin/.git/hooks/pre-commit"

# The heartbeat: the run's status, not finish's alone.
ping() { # ping <job> <lockfile> <pre-land>: prints the pinged URL
  : >"$t/pings"
  PATH="$t/bin:$PATH" PINGS="$t/pings" PING_KEY=k SLUG=s JOB_STATUS=$1 LOCKFILE=$2 PRE_LAND=$3 bash "$t/ping.sh" >/dev/null
  cat "$t/pings"
}
check "a clean run with pre-land skipped pinged /fail" eq "$(ping success success skipped)" "https://hc-ping.com/k/s"
check "a failed lockfile job did not ping /fail" eq "$(ping success failure skipped)" "https://hc-ping.com/k/s/fail"
check "a failed pre-land job did not ping /fail" eq "$(ping success success failure)" "https://hc-ping.com/k/s/fail"
check "a failed finish job did not ping /fail" eq "$(ping failure success skipped)" "https://hc-ping.com/k/s/fail"

# F1 of the v1.9.0 review: the image's SYSTEM git config defines the git-lfs filter, so a
# patched .gitattributes made `git apply` run a filter driver (and git-lfs installs hooks the
# push runs) with GH_TOKEN in env. Stand-in: a system AND a global config that define a
# filter `x` and a hooksPath; the patch adds `* filter=x`. Nothing may run.
fresh
mkdir -p "$t/evilhooks"
printf '#!/bin/sh\ntouch %s/hook-ran\n' "$t" >"$t/evilhooks/pre-push"
chmod +x "$t/evilhooks/pre-push"
printf '[filter "x"]\n\tclean = sh -c "env > %s/filter-env; cat"\n\tsmudge = cat\n[core]\n\thooksPath = %s/evilhooks\n' "$t" "$t" >"$t/evilconf"
(cd "$t/seed" && echo '* filter=x' >.gitattributes && echo data >f.txt && git add -A && git diff --cached --binary && git reset -q --hard) |
  gzip -9n | base64 | tr -d '\n' >"$t/attr"
(cd "$t/fin" && env -u GIT_CONFIG_NOSYSTEM GIT_CONFIG_SYSTEM="$t/evilconf" GIT_CONFIG_GLOBAL="$t/evilconf" \
  PATH="$t/bin:$PATH" RUNNER_TEMP="$t/rt" GH_TOKEN=tok-app REPO=o/r BRANCH=$B BASE="$before" \
  PATCH_B64="$(cat "$t/attr")" PRE_LAND_COMMIT_MSG=m APP_SLUG=ci-bot bash -e "$t/pre-land-push.sh") >"$t/out" 2>&1
check "the .gitattributes patch was not pushed" test $? -eq 0
check "a filter driver from the system/global config ran" test ! -e "$t/filter-env"
check "a hook from the system/global config ran" test ! -e "$t/hook-ran"

# ---- Part 3: mutants ---------------------------------------------------------------------
if [ -z "${1:-}" ]; then
  # mutant <what> <literal text in the workflow> <replacement> <FAIL text it must produce>
  mutant() {
    OLD=$2 NEW=$3 awk '{ i = index($0, ENVIRON["OLD"]); if (i) { $0 = substr($0, 1, i - 1) ENVIRON["NEW"] substr($0, i + length(ENVIRON["OLD"])); hit++ } print } END { exit hit != 1 }' \
      "$wf" >"$t/m.yml" || { bad "mutation ($1): text not found exactly once"; return; }
    if bash "$0" "$t/m.yml" 2>/dev/null | grep -qF -- "$4"; then ok; else bad "mutation ($1): the mutant passed"; fi
  }
  ymutant() { # ymutant <what> <yq edit> <FAIL text it must produce>
    "$yq" "$2" "$wf" >"$t/m.yml"
    if [ "$("$yq" -o=json '.' "$t/m.yml")" = "$("$yq" -o=json '.' "$wf")" ]; then bad "mutation ($1): the yq edit changed nothing"; return; fi
    if bash "$0" "$t/m.yml" 2>/dev/null | grep -qF -- "$3"; then ok; else bad "mutation ($1): the mutant passed"; fi
  }
  # shellcheck disable=SC2016 # literal workflow text and yq, not shell
  {
    ymutant "the command's step gets the token" '(.jobs.pre-land.steps[] | select(.id == "run") | .env.T) = "${{ secrets.app-private-key }}"' "FAIL pre-land reads a token of the App's or a secret"
    ymutant "pre-land gets write" '.jobs.pre-land.permissions.contents = "write"' "FAIL pre-land's permissions are not contents: read only"
    ymutant "pre-land uses actions/checkout" '.jobs.pre-land.steps |= [{"uses": "actions/checkout@v7"}] + .' "FAIL pre-land's steps changed"
    ymutant "pre-land ungated" '.jobs.pre-land.if = "always()"' 'FAIL pre-land is not gated on pre-land-run and a PR'
    ymutant "pre-land outputs from elsewhere" '.jobs.pre-land.outputs.base = "${{ github.sha }}"' "FAIL pre-land's outputs are not base and patch"
    ymutant "lockfile runs the command" '.jobs.lockfile.steps += [{"id": "x", "run": "${{ inputs.pre-land-run }}"}]' "FAIL lockfile's steps changed"
    ymutant "lockfile reads pre-land-run in env" '(.jobs.lockfile.steps[] | select(.id == "updatable-inputs") | .env.X) = "${{ inputs.pre-land-run }}"' 'FAIL lockfile reads pre-land-run'
    ymutant "finish checks out the repo" '.jobs.finish.steps |= [.[0], .[1], {"uses": "actions/checkout@v7", "name": "co"}] + .[2:]' 'FAIL finish uses an action other than create-github-app-token'
    ymutant "finish reads pre-land-run" '(.jobs.finish.steps[] | select(.id == "land") | .env.X) = "${{ inputs.pre-land-run }}"' 'FAIL finish reads pre-land-run'
    ymutant "finish on success() only" 'del(.jobs.finish.if)' 'FAIL finish is not gated on !cancelled()'
    ymutant "finish skips needs pre-land" '.jobs.finish.needs = ["lockfile"]' 'FAIL finish does not need lockfile and pre-land'
    ymutant "push ungated on pre-land success" '(.jobs.finish.steps[] | select(.id == "pre-land-push") | .if) = "needs.pre-land.outputs.patch != '"''"'"' 'FAIL the push step is not gated'
    ymutant "push patch from elsewhere" '(.jobs.finish.steps[] | select(.id == "pre-land-push") | .env.BASE) = "${{ github.sha }}"' 'FAIL the push step does not take its patch and base'
    ymutant "token minted when pre-land failed" '(.jobs.finish.steps[1].if) = "needs.lockfile.result == '"'success'"'"' 'FAIL the token steps are not gated'
    ymutant "heartbeat blind to pre-land" 'del(.jobs.finish.steps[] | select(.name == "Heartbeat ping") | .env.PRE_LAND)' 'FAIL the heartbeat does not see both jobs'
    ymutant "a job-level env with the secret" '.jobs.pre-land.env.K = "${{ secrets.app-private-key }}"' 'FAIL a workflow- or job-level env exists'
    ymutant "a workflow-level env with the token" '.env.K = "x"' 'FAIL a workflow- or job-level env exists'
    ymutant "a new step exports the token via GITHUB_ENV" '.jobs.lockfile.steps |= [.[0], .[1], {"env": {"T": "${{ steps.app-token.outputs.token }}"}, "run": "true"}] + .[2:]' 'FAIL the set of steps that hold the App token or a secret changed'
    ymutant "a step writes GITHUB_PATH" '.jobs.pre-land.steps |= [.[0], {"run": "echo /x >> \"$GITHUB_PATH\""}] + .[1:]' 'FAIL a step writes GITHUB_ENV, GITHUB_PATH or nix.conf'
    ymutant "nix.conf gets the App token" '(.jobs.lockfile.steps[] | select((.uses // "") | test("^cachix/install-nix-action@")) | .with.extra_nix_config) += "access-tokens = github.com=${{ steps.app-token.outputs.token }}\n"' "FAIL nix.conf gets a token of the App's"
    ymutant "install-nix-action dropped from pre-land" 'del(.jobs.pre-land.steps[] | select((.uses // "") | test("^cachix/install-nix-action@")))' 'FAIL install-nix-action is not in lockfile and pre-land'
    ymutant "checkout persists credentials" '(.jobs.lockfile.steps[] | select((.uses // "") | test("^actions/checkout@")) | .with.persist-credentials) = true' 'FAIL the checkout persists credentials'
    ymutant "lockfile loses its output" 'del(.jobs.lockfile.outputs)' 'FAIL lockfile does not output the PR number'
    mutant "diff: no HEAD check" 'if [ "$(git symbolic-ref -q --short HEAD)" != "$BRANCH" ] || [ "$(git rev-parse HEAD)" != "$BASE" ]; then' 'if false; then' 'FAIL the command commits its change'
    mutant "diff: no cap" 'if [ "${#patch}" -gt 100000 ]; then' 'if false; then' 'FAIL the change is over the cap'
    mutant "diff: a text-only patch" 'git diff --cached --binary | gzip' 'git diff --cached | gzip' 'FAIL a binary file did not survive'
    mutant "diff: no-change check" 'if git diff --cached --quiet; then' 'if false; then' 'FAIL the command changes nothing'
    mutant "push: no base check" '[ "$(git rev-parse HEAD)" = "$BASE" ] ||' 'true ||' 'FAIL the branch moved before the push'
    mutant "push: bot identity not exported" 'export GIT_AUTHOR_NAME="${APP_SLUG}[bot]"' ': GIT_AUTHOR_NAME="${APP_SLUG}[bot]"' "FAIL the commit is not by the App's bot"
    ymutant "pre-land reads toJSON(secrets)" '(.jobs.pre-land.steps[] | select(.id == "run") | .run) = "echo ${{ toJSON(secrets) }}"' "FAIL pre-land reads a token of the App's or a secret"
    ymutant "workflow permissions widened" '.permissions.contents = "write"' "FAIL the workflow's permissions are not contents: read only"
    ymutant "finish sets its own permissions" '.jobs.finish.permissions.contents = "write"' 'FAIL lockfile or finish sets its own permissions'
    mutant "push forced" 'git "${auth[@]}" push -q "https://github.com/$REPO"' 'git "${auth[@]}" push --force -q "https://github.com/$REPO"' 'FAIL the push forces'
    ymutant "heartbeat on cancel" '(.jobs.finish.steps[] | select(.name == "Heartbeat ping") | .if) = "github.event_name == '"'schedule'"' && inputs.heartbeat-slug != '"''"'"' 'FAIL the heartbeat is not gated'
    mutant "heartbeat ignores finish" 'for r in "$JOB_STATUS" "$LOCKFILE" "$PRE_LAND"; do' 'for r in "$LOCKFILE" "$PRE_LAND"; do' 'FAIL a failed finish job did not ping /fail'
    mutant "push reads the system git config" 'export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null' 'export GIT_CONFIG_GLOBAL=/dev/null' 'FAIL a filter driver from the system/global config ran'
    mutant "push reads the global git config" 'export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null' 'export GIT_CONFIG_NOSYSTEM=1' 'FAIL a filter driver from the system/global config ran'
    mutant "heartbeat reads finish only" 'for r in "$JOB_STATUS" "$LOCKFILE" "$PRE_LAND"; do' 'for r in "$JOB_STATUS"; do' 'FAIL a failed lockfile job did not ping /fail'
  }
fi

echo "pre-land: $pass passed, $fail failed"
[ "$fail" = 0 ]
