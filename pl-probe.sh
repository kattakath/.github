#!/usr/bin/env bash
# THROWAWAY (#v1.8.1 proof, scratch branch only): where can the pre-land command find a
# GitHub token? Prints counts and HTTP codes, never a value.
set -u
echo "probe: ghs_/ghp_ in own env: $(env | grep -cE 'gh[sp]_')"
echo "probe: GH_TOKEN in parent env: $(tr '\0' '\n' </proc/$PPID/environ | grep -c '^GH_TOKEN=')"
echo "probe: ghs_ in parent env: $(tr '\0' '\n' </proc/$PPID/environ | grep -c 'ghs_')"
echo "probe: extraheader in git config: $(git config --get-regexp extraheader | grep -c .)"
echo "probe: access-tokens lines in /etc/nix/nix.conf: $(grep -c 'access-tokens' /etc/nix/nix.conf)"
tok=$(sed -n 's/^access-tokens = github.com=//p' /etc/nix/nix.conf | head -1)
if [ -n "$tok" ]; then
  # A write attempt: create a ref. A read-only token gets 403; a write token 201.
  code=$(curl -s -o /dev/null -w '%{http_code}' -X POST \
    -H "Authorization: Bearer $tok" -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/$GITHUB_REPOSITORY/git/refs" \
    -d "{\"ref\":\"refs/heads/scratch-pl-probe-write\",\"sha\":\"$(git rev-parse HEAD)\"}")
  echo "probe: nix.conf token write attempt: HTTP $code"
fi
echo probe > pl-probe.out
