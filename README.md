# kattakath/.github

The shared landing system for every public repo in the fleet: **one required check
(`gate`), the full suite run once per PR, and auto-merge through GitHub Merge Queue where
GitHub offers one.**

## What's here

| Path | What it is |
|---|---|
| `actions/gate` | Composite action. Fails unless every job the caller's `gate` job needs ended **exactly** as expected: `success` where it should run, `skipped` where it shouldn't. |
| `.github/workflows/auto-merge.yml` | Reusable. Arms squash auto-merge on same-repo, non-draft, non-Dependabot PRs, using a GitHub App token. |
| `.github/workflows/arm-dependabot.yml` | Reusable. Arms Dependabot PRs from a schedule. A Dependabot-triggered run can't read the App key. |
| `.github/workflows/nix-flake-check.yml` | Reusable. `nix flake check` on both Linux arches with Determinate Nix and the public kattakath Cachix (read-only). One copy for every flake repo; its header has the caller snippet, with `gate` kept top-level. |
| `.github/workflows/status-labels.yml` | Reusable. Keeps `auto-merge` (green) and `merge-queue` (purple) labels in sync with the live PR state, so they show up in the PR list. Derived on every event, never trusted. Its header has the caller snippet. |
| `rulesets/main.json`, `rulesets/merge-queue.json` | The default-branch ruleset: squash only, `gate` required (from GitHub Actions only), admin bypass. Plus the queue rule. |
| `scripts/apply-ruleset.sh` | Makes a repo match the ruleset, plus its landing settings and five security settings (private vulnerability reporting included). Dry run by default. |
| `scripts/new-repo.sh` | Creates a public fleet repo that starts in shape: repo-kit's `init`, the first push, `apply-ruleset.sh --apply`, the CI bot secret for a user-owned repo (from the Keychain), and the nix-config entries to land next. |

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
are **generated** by [repo-kit](https://github.com/ismailkattakath/repo-kit). The text is
shared with [`ismailkattakath/.github`](https://github.com/ismailkattakath/.github), so change
it in repo-kit, then:

```sh
nix flake update repo-kit
nix run .#write-files
nix flake check   # fails if any file differs from what repo-kit generates
```

The design is ADR-016 in
[kattakath/nix-config](https://github.com/kattakath/nix-config/blob/main/docs/fleet-repo-shape-adr.md).

## The two tiers

GitHub offers a merge queue only on **public repos owned by an organization**. The tier is
derived from that, never chosen by hand:

| Tier | Repos | The heavy suite runs | Landing |
|---|---|---|---|
| A | org-owned + public | once, in the merge queue (`vars.QUEUE_ENABLED == 'true'`) | merge queue |
| B | everything else | once, on the PR | auto-merge |

Fork PRs run the heavy suite on the PR in both tiers. A contributor sees a real failure
before review, not a queue ejection that only a maintainer can retry.

## Adopting it in a repo

```yaml
on:
  pull_request:
  merge_group:
    types: [checks_requested]
  workflow_dispatch:
concurrency:
  group: ci-${{ github.event.pull_request.number || github.ref }}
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
1. Add the `auto-merge`, `arm-dependabot` and `status-labels` callers. Each reusable file's header has the snippet.
2. Merge that PR under the repo's current rules.
3. Run `scripts/apply-ruleset.sh OWNER/REPO` and read the diff, then re-run with `--apply`.
   - On Tier A it sets `QUEUE_ENABLED` only after the queue rule exists.
   - It refuses to replace a ruleset that requires checks other than `gate`.
4. Open WIP PRs as **drafts**. `gate` goes green on a PR in seconds, so an armed PR is queued at once.

## Pitfalls (each one measured in the rollout)

- **Never put `[skip ci]` in a branch commit.** A squash merge copies every branch commit's
  message into the merge commit, so the tag silences `main`'s push workflows too
  (deploys, publish chains). ismailkattakath/userscripts #15 skipped its `lint` push run, and
  `publish` stayed one commit behind until it was dispatched by hand.
- **A queued run can be starved of runners.** GitHub-hosted macOS arm64 capacity ran out, and
  the job "was not acquired by Runner of type hosted even after multiple attempts". After
  15 min it was cancelled, `gate` went red (correctly), and the queue ejected the PR
  (kattakath/ircc-whatsapp-bot #16). Re-run the PR's `arm` job to re-queue it. Prefer Linux
  runners for the heavy leg wherever the suite allows.
- **Expressions inside an action input's `description` are evaluated.** A `${{ … }}` in a
  description fails the action at load time.
- **Old actionlint versions reject `enqueued`/`dequeued` on `pull_request_target`.**
  GitHub's docs allow both. Use actionlint ≥ 1.7.12.

## Why this shape

- **Measured gain:** on kattakath/skills the heavy suite ran twice per PR (~96 s on the PR,
  ~101 s again on `push: main`). Under the queue it runs once: #174 ran 84 s in `merge_group`,
  and its PR run skipped it.
- **Why an aggregator:** "A job that is skipped will report its status as Success" (GitHub
  docs), so a skippable job must never be the required check. Prior art: indexmap,
  DeterminateSystems/magic-nix-cache-action. The rejected alternative was skipping the
  required job itself (boinkor/governor). It's fragile once that job gains a `needs:`.
- **The ejection is proven:** kattakath/skills #175 failed in the queue, and the queue
  removed it unmerged.

MIT licensed.
