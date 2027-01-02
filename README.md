# kattakath/.github

[![ci: build status on main](https://github.com/kattakath/.github/actions/workflows/ci.yml/badge.svg?branch=main&event=push)](https://github.com/kattakath/.github/actions/workflows/ci.yml)
[![license: MIT](https://img.shields.io/github/license/kattakath/.github)](LICENSE)

> The fleet's shared landing system: one required gate check, reusable CI workflows, rulesets and community defaults.

Every public repo in the fleet requires exactly one check, `gate`. The operator lands changes
by a direct push to `main`; bot and fork PRs land through GitHub Merge Queue where GitHub
offers one, and auto-merge everywhere else. Why it has this shape:
[`docs/explanation/landing-system.md`](docs/explanation/landing-system.md).

## Install

Adopt it in a repo with a CI workflow shaped like this one. A real quick/heavy caller,
pinned by SHA: kattakath/skills'
[`validate.yml`](https://github.com/kattakath/skills/blob/main/.github/workflows/validate.yml).
This repo's own `ci.yml` calls its reusables by local path, so it is not the shape a caller copies:

```yaml
on:
  pull_request:
  merge_group:
    types: [checks_requested]
  push:                     # the operator's direct pushes get the same suite
    branches: [main]
  workflow_dispatch:
concurrency:
  # A push run is keyed on its sha, so a newer push never cancels an older one's run.
  group: ci-${{ github.event.pull_request.number || (github.event_name == 'push' && github.sha) || github.ref }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}   # never cancel a queue run
permissions:
  contents: read            # no secrets in CI: merge_group runs fork code in base-repo context
jobs:
  quick:                    # optional, cheap, never required
    if: github.event_name == 'pull_request'
  heavy:                    # the repo's real suite; any number of jobs with this if:
    if: github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name != github.repository || vars.QUEUE_ENABLED != 'true'
  gate:                     # THE ONLY REQUIRED CHECK; never rename it
    if: ${{ !cancelled() }}
    needs: [quick, heavy]
    runs-on: ubuntu-24.04
    steps:
      - uses: kattakath/.github/actions/gate@<sha>
        with:
          needs: ${{ toJSON(needs) }}
          # A deliberate second copy of heavy's if:. If the two copies drift, gate goes red.
          expect: >-
            {"quick": ${{ github.event_name == 'pull_request' }},
             "heavy": ${{ github.event_name != 'pull_request' || github.event.pull_request.head.repo.full_name != github.repository || vars.QUEUE_ENABLED != 'true' }}}
```

Then:

1. Add the `auto-merge`, `arm-dependabot` and `status-labels` callers. Each reusable file's
   header has the snippet.
2. Land that change under the repo's current rules.
3. Run `scripts/apply-ruleset.sh OWNER/REPO` and read what it will create, then re-run with
   `--apply`.
   - It only bootstraps: it refuses a repo whose default branch already has a ruleset.
   - On Tier A it sets `QUEUE_ENABLED` only after the queue rule exists.
4. From then on, `kattakath/nix-config`'s terranix github stack owns the ruleset, the landing
   settings and `QUEUE_ENABLED`. Add the repo to `infra/github/repos.nix` and
   `repo-settings.nix`, then run `github-plan` (imports only, plus a user repo's missing CI bot secret) and `github-apply`. A repo that
   already has a ruleset goes straight to this step.
5. Open WIP PRs as **drafts**. `gate` goes green on a PR in seconds, so an armed PR is queued
   at once.

**Pin a release, not a bare commit.** Write every `uses:` of this repo as
`@<sha> # vX.Y.Z`, taking the SHA of a tag from [Releases](https://github.com/kattakath/.github/releases).
Keep a `github-actions` entry in the repo's `dependabot.yml`:
- A pin on a tagged SHA gets a bump PR for each new release.
- A pin on an untagged SHA jumps to the head of `main` instead.
- With no tag at all, a pin is never bumped.

`release.yml` cuts a tag after `ci` passes on `main` whenever [`VERSION`](VERSION) is new. Bump
`VERSION` in the commit that changes what callers get; `ci` fails if you forget.

A new repo can start in shape instead: `scripts/new-repo.sh` (below). Measured failure modes:
[`docs/reference/pitfalls.md`](docs/reference/pitfalls.md).

## API

| Path | What it is |
|---|---|
| `actions/gate` | Composite action. Fails unless every job the caller's `gate` job needs ended **exactly** as expected: `success` where it should run, `skipped` where it shouldn't. |
| `actions/pin-guard` | Composite action. Decides whether a PR may be auto-armed: `allowed=false` when its diff changes a `uses:` ref or a flake.lock input whose owner is not `kattakath` or `ismailkattakath`. It fails closed (an unreadable diff or lock refuses). Opt-in `vet-bot-id`: a `clean` pin-vet comment by that bot for the PR's current head lifts a refusal (never a fail-closed one), and `vetted=true` says so. A refusal is a notice, never a red job. `auto-merge.yml` gates `land` on it; nix-config's own auto-merge calls it by SHA. |
| `actions/steward-clock` | Composite action: a second clock for `pr-steward.yml`, whose hourly cron GitHub never fired. `mode: kick` (run by `auto-merge.yml`'s `kick` job on each same-repo, non-Dependabot PR event) dispatches the steward unless a run is queued or running. `mode: tick` (run by `arm-dependabot.yml`'s `clock` job on each schedule) dispatches it when its newest run is over 60 min old, and keeps one "PR steward has not run" issue open here while no steward run has succeeded for 3 h. It needs an App token for this repo; both call sites are continue-on-error, so they never turn a caller red. |
| `actions/issue-keeper` | Composite action. Keeps ONE open issue, matched by exact title, in step with a check: `state: problem` opens it, or comments once when `body` changes; `state: ok` closes it. `assignee-id` is assigned only if it resolves to a User account. Bad input fails before any API call. The caller job needs `issues: write`. |
| `.github/workflows/auto-merge.yml` | Reusable. Arms squash auto-merge on same-repo, non-draft PRs authored by the operator (`vars.OPERATOR_ID`, numeric id; unset fails closed), using a GitHub App token. |
| `.github/workflows/arm-dependabot.yml` | Reusable. Arms Dependabot PRs from a schedule. A Dependabot-triggered run can't read the App key. GitHub under-delivers the schedule, so a PR can wait hours to arm (dispatch the caller to arm at once). One job per PR runs `actions/pin-guard` first, so a third-party Actions or flake.lock bump waits for a human merge; npm/pip and fleet-owned bumps still arm. |
| `.github/workflows/nix-flake-check.yml` | Reusable. `nix flake check` on both Linux arches with upstream Nix (the fleet's Nix) and the public kattakath Cachix (read-only). One copy for every flake repo; its header has the caller snippet, with `gate` kept top-level. |
| `.github/workflows/gitleaks.yml` | Reusable. The gitleaks CLI (pinned image, not the licence-gated action) over the whole history, `--redact`, with the repo's `.gitleaks.toml` when it has one. Its header has the caller snippet. |
| `.github/workflows/update-flake-lock.yml` | Reusable. Weekly flake input bump with the CI App token: `update-flake-lock` opens the PR and the shared `land` step arms or merges it. Optional `inputs-exclude`; `inputs-include`, `branch` and `land: false` for a second, human-review lane from the same caller; `ref: <branch>` to bump that branch's current head instead of the trigger commit; a heartbeat, `runs-on`, and `pre-land-run`: a command run on the bump branch before `land`, in a job of its own that never holds the App token; a later job applies its change as a patch and pushes it with the token. Its header has the caller snippet. |
| `.github/workflows/promote-stable.yml` | Reusable. Fast-forwards a release-channel branch (default `stable`) to the caller's green main, with a CI App token for the caller's repo only (Contents + Workflows: write). Mints only on a push to main and fails closed otherwise; a same-SHA run is a 200 no-op; 422 means ahead or diverged, and is a notice only when ahead or identical (measured: runs 53027240819 and 53027384249). `test: true` works only in this repo, on a `scratch-*` branch. Its header has the caller snippet. |
| `.github/workflows/lego-dispatch.yml` | Reusable. Rings a lego's consumer (default `nix-config`) with a `lego-bump` `repository_dispatch` carrying `client_payload.input`. Refuses an `input-name` that is not one line of `^[a-z0-9][a-z0-9-]*$`, or a `target-repo` that is not one plain name, before minting; the token is for that one repo, Contents: write only. Mints only on a push to main; `test: true` works only in this repo, aimed at `.github`. Its header has the caller snippet. |
| `.github/workflows/plugin-ci.yml` | Reusable. The two plugin-marketplace checks a Nix sandbox cannot run, for a lego that ships Claude Code plugins: `validate` (Anthropic's validate-plugins action) and `version-bump` (plugin-lib's `plugin-checks version-bump`: every changed plugin raises its version; the base is `origin/<base_ref>` on a PR, the group's base on merge_group, `event.before` on a push, and a new branch or a dispatch skips with a notice). Inputs `root` and `marketplace-path`; no secrets; `contents: read`. The Claude CLI pin and the plugin-lib rev live once, in its `env`; raise either on a change of its own. Shape and deps checks stay in the lego's `nix flake check` (plugin-lib's `lib.pluginChecks`). Its header has the caller snippet. |
| `.github/workflows/pr-steward.yml` | This repo's own scheduled job (hourly, plus `workflow_dispatch` with `dry-run`), not a reusable. It reads every open PR in nix-config's fleet list and arms native auto-merge through the shared `land` block on each same-repo, non-draft PR from the operator, Dependabot, the CI App or the agent-sandbox App (numeric ids), after `actions/pin-guard`. It never arms a fork's PR. Per repo it keeps one issue-keeper issue, "PR steward: PRs that need a fix", that lists red PRs with their failing checks and PRs stuck for over 6 hours. Its own failure opens "PR steward is failing" here. Every App token names its repos. A third-party pin bump is no longer left for a human: a `vet` job with read-only tokens runs `scripts/pin-vet.sh` (same source, a fast-forward, FlakeHub nixpkgs through one named map, CI green at the head, and a Claude CLI agent with a fixed-schema answer for `uses:` refs and `flake = false` sources). `arm` records the verdict as the CI App's comment bound to the head sha, pin-guard honours only that, and a vetted pin lands only through a merge queue or a head-pinned merge. A HOLD goes in the repo's steward issue. Logic: `scripts/pr-steward-plan.sh`, `scripts/pin-vet.sh`. |
| `.github/workflows/status-labels.yml` | Reusable. Keeps `auto-merge` (green) and `merge-queue` (purple) labels in sync with the live PR state, so they show up in the PR list. Derived on every event, never trusted. Its header has the caller snippet. |
| `rulesets/main.json`, `rulesets/merge-queue.json` | The default-branch ruleset: squash only, `gate` required (from GitHub Actions only), admin bypass. Plus the queue rule. |
| `scripts/apply-ruleset.sh` | Bootstraps a new repo: creates its first ruleset, its landing settings and its security settings (private vulnerability reporting included). Refuses a repo that already has a ruleset; nix-config's terranix github stack owns the ruleset, the landing settings and the five security settings from then on. Dry run by default. |
| `scripts/new-repo.sh` | Creates a public fleet repo that starts in shape: repo-kit's `init` and a flake check first (a failed check creates nothing), then the create and the first push, `apply-ruleset.sh --apply`, and the nix-config entries to land next (whose `github-apply` also sets a user-owned repo's CI bot secret from the Keychain). |
| `scripts/repo-entry-rev.sh` | Run weekly by `bump-repo-entry-rev.yml`: moves `new-repo.sh`'s pin of nix-config's `github-repo-entry` app, only when the entry schema changed, and only to a nix-config SHA whose nix-ci passed. The bump PR is armed by the shared `land` step. |

## Community health defaults

GitHub serves the files in [`.github/`](.github) to every public `kattakath` repository
that has no copy of its own
([GitHub docs](https://docs.github.com/en/communities/setting-up-your-project-for-healthy-contributions/creating-a-default-community-health-file)):

| File | Purpose |
|---|---|
| [`CODE_OF_CONDUCT.md`](.github/CODE_OF_CONDUCT.md) | Contributor Covenant 3.0 |
| [`CONTRIBUTING.md`](.github/CONTRIBUTING.md) | How to propose a change |
| [`SECURITY.md`](.github/SECURITY.md) | How to report a vulnerability privately |
| [`SUPPORT.md`](.github/SUPPORT.md) | Where questions go |
| [`ISSUE_TEMPLATE/`](.github/ISSUE_TEMPLATE) | Bug, feature and question forms |
| [`pull_request_template.md`](.github/pull_request_template.md) | The pull request checklist |

These files, plus `LICENSE`, `.envrc`, `.editorconfig` and `.devcontainer/devcontainer.json`,
are **generated** by [repo-kit](https://github.com/ismailkattakath/repo-kit). Never edit them
here. The text is shared with [`ismailkattakath/.github`](https://github.com/ismailkattakath/.github),
so change it in repo-kit, then:

```sh
nix flake update repo-kit
nix run .#write-files
nix flake check   # fails if any file differs from what repo-kit generates
```

The design is ADR-016 in
[kattakath/nix-config](https://github.com/kattakath/nix-config/blob/main/docs/fleet-repo-shape-adr.md).

## Contributing

See [`.github/CONTRIBUTING.md`](.github/CONTRIBUTING.md). A change to the shared community text
belongs in [repo-kit](https://github.com/ismailkattakath/repo-kit).

## License

[MIT](LICENSE).
