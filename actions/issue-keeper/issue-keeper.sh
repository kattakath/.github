#!/usr/bin/env bash
# Keep ONE open GitHub issue in step with a check's verdict. Run by action.yml. The same
# logic first lived in kattakath/skills (markup-lsp pin-watch.sh) and kattakath/nix-config
# (bump-watch), where the two copies drifted; this file is now the one copy.
#   problem, no open issue      -> create it (assigned only to a User account, else unassigned)
#   problem, issue already says -> no write (judged on the keeper's own posts, not replies)
#   problem, a different word   -> ONE comment
#   ok, open issue              -> close it with a comment
#   ok, no issue                -> nothing
#   bad input                   -> exit 1 before any gh call
#   BODY is the message and the dedupe key; DETAILS (a runbook, say) goes in the opening
#   issue only, so it is neither repeated in comments nor part of the match.
# Env: TITLE STATE BODY DETAILS ASSIGNEE_ID (optional numeric id); gh reads GH_REPO, GH_TOKEN.
set -uo pipefail
TITLE=${TITLE:-} STATE=${STATE:-} BODY=${BODY:-} DETAILS=${DETAILS:-} ASSIGNEE_ID=${ASSIGNEE_ID:-}

bad() {
  echo "::error title=issue-keeper::$1"
  exit 1
}
# Bodies run to 60,000 chars, so every string test below is linear: a glob or regex search,
# never ${x//pat/} or an extglob ${x%%+(...)}, which bash runs in quadratic time (measured,
# bash 5.3: the old trim took 51 s on a 32,000-char body and timed a 60,000-char run out).
[[ $TITLE == *[![:space:]]* ]] || bad "title is empty"
case "$STATE" in
  problem) [[ $BODY == *[![:space:]]* ]] || bad "state=problem needs a non-empty body" ;;
  ok) ;;
  *) bad "state must be 'problem' or 'ok', got '$STATE'" ;;
esac
# `body: |` in YAML ends in a newline, but $(gh issue view) strips trailing newlines; trim
# here so the "already says this" match below still holds on the next run.
if [[ $BODY =~ [[:space:]]+$ ]]; then BODY=${BODY:0:${#BODY}-${#BASH_REMATCH}}; fi
# Not a number -> no lookup at all (it goes into an API path), and the issue opens unassigned.
if [ -n "$ASSIGNEE_ID" ] && ! [[ "$ASSIGNEE_ID" =~ ^[0-9]+$ ]]; then
  echo "::warning title=issue-keeper::assignee-id '$ASSIGNEE_ID' is not a numeric account id; the issue opens unassigned"
  ASSIGNEE_ID=""
fi

# Exact title match over the open issues; never `--search`, whose fuzzy match can hit a
# look-alike title. gh issue list excludes pull requests and paginates up to --limit.
list=$(gh issue list --state open --limit 1000 --json number,title) || bad "gh issue list failed"
open=$(jq -r --arg t "$TITLE" 'map(select(.title == $t)) | .[0].number // empty' <<<"$list") ||
  bad "could not parse the issue list"

if [ "$STATE" = ok ]; then
  if [ -n "$open" ]; then
    gh issue close "$open" --comment "${BODY:-The check passes again; closing.}" || bad "gh issue close #$open failed"
    echo "closed #$open"
  else
    echo "no open issue titled '$TITLE'; nothing to do"
  fi
  exit 0
fi

if [ -z "$open" ]; then
  who=""
  if [ -n "$ASSIGNEE_ID" ]; then # resolve the login now; never assign a bot
    who=$(gh api "user/$ASSIGNEE_ID" --jq 'select(.type == "User") | .login' 2>/dev/null) || who=""
    [ -n "$who" ] || echo "::warning title=issue-keeper::account $ASSIGNEE_ID did not resolve to a User; opening the issue unassigned"
  fi
  args=(issue create --title "$TITLE" --body "$BODY
${DETAILS:+
$DETAILS
}
Kept by kattakath/.github/actions/issue-keeper (workflow: ${GITHUB_WORKFLOW:-unknown}), which closes this issue once the check passes.")
  [ -n "$who" ] && args+=(--assignee "$who")
  gh "${args[@]}" || bad "gh issue create failed"
  exit 0
fi

# Compare with the keeper's OWN last word: the issue body plus comments by the issue's author
# (the token that opened it). A human reply in between must not make the next run repost.
# Author, not a hidden marker: issues opened before this version carry no marker.
# gh names a bot differently in the two places (measured on bot-opened public issues):
# the issue author is `app/github-actions`, a comment author is `github-actions`.
# shellcheck disable=SC2016 # $me is a jq variable, not a shell one
last=$(gh issue view "$open" --json author,body,comments --jq \
  'def who: .author.login | sub("^app/"; "");
   who as $me | ([.body] + [.comments[] | select(who == $me) | .body]) | last') ||
  bad "gh issue view #$open failed"
case "$last" in
  *"$BODY"*) echo "issue #$open already says this" ;;
  *) gh issue comment "$open" --body "$BODY" || bad "gh issue comment #$open failed" ;;
esac
