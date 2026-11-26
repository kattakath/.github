# Why the landing system has this shape

The README covers adopting it. This page covers the tiers and why the design beat the
alternatives.

## The two tiers

GitHub offers a merge queue only on **public repos owned by an organization**. The tier is
derived from that, never chosen by hand:

| Tier | Repos | The heavy suite runs | Landing |
|---|---|---|---|
| A | org-owned + public | once, in the merge queue (`vars.QUEUE_ENABLED == 'true'`) | merge queue |
| B | everything else | once, on the PR | auto-merge |

Fork PRs run the heavy suite on the PR in both tiers. A contributor sees a real failure
before review, not a queue ejection that only a maintainer can retry.

The operator's own changes skip both: they land by a direct push to `main` (admin bypass),
and the `push: branches: [main]` trigger gives that push the same suite behind the same
`gate`.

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
