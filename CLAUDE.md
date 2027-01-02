# kattakath/.github

The fleet's shared landing system: the `gate` action, reusable workflows, rulesets, the
community-health defaults and the new-repo bootstrap. Callers pin it by SHA, so a change
here reaches the fleet only through a release. The map is in [README.md](README.md).

## Rules for this repo

- **Release what callers get.** A change to `actions/` or to any `workflow_call` workflow
  needs a `VERSION` bump in the same push. `actions/check-version` fails CI without one.
  `release.yml` tags it once `ci` passes on `main`.
- **One `land` block, five homes.** The `land` step is byte-identical in every workflow that
  has one. `tests/land-cases.sh` fails if they differ, or if a new copy is not on its list.
- **Every guard has a case, and every case has a mutant.** The `tests/*-cases.sh` suites run
  scripts and extracted `run:` blocks against stubs, and each one removes a guard to prove a
  case catches it. Add both when you add a guard. CI runs them all (`ci.yml`).
- **Generated files are not hand-edited.** `.envrc`, `.editorconfig`, `.gitignore`,
  `.devcontainer/`, `LICENSE`, the community files and `.github/dependabot.yml` come from
  repo-kit: change `flake.nix` (`repoKit.*`), then `nix run .#write-files`.
- **Ownership stops at bootstrap.** `scripts/apply-ruleset.sh` and `scripts/new-repo.sh`
  create a repo's first ruleset and settings. After that, kattakath/nix-config's terranix
  github stack is their one writer.
- **Land** with ci-watch's `ci-land` (leak gates, then a direct push to `main`).

## Checks before a push

- `shellcheck scripts/*.sh actions/*/*.sh tests/*.sh`
- `bash tests/<suite>-cases.sh` for each suite you touched. A yq v4 binary is needed for
  `land-cases`, `pre-land-cases`, `flake-lock-lanes-cases`, `flake-lock-ref-cases`, `pin-guard-cases`,
  `app-key-cases`, `lego-reusables-cases`, `plugin-ci-cases` and `pr-steward-cases`.
- `actionlint` and `zizmor --offline .github/workflows/`
