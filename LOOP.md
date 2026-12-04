# Loop: brewmdm-linux-agent
guarded-paths: .github/workflows/**, justfile, LOOP.md
tier: guarded
gate: just check
ci-required: ci-success, pr-metadata-success
ci-budget: 22m
grafana-stack: none
tracker: github
landing: pr

A pre-v1 bootstrap repository: a Swift package with one build-only target, `BrewMDMLinuxAgent`, over the
pinned agent-core and protocol, and the policy checks that pin them. Protocol and agent-core changes are not owned here, and nothing is ever
repinned out of order (read `docs/dependency-pinning.md` first). Before pushing, changed-file
formatting and light lint only (`just --fmt --check`, `git diff --check`, `actionlint` on changed
workflows) may run locally; no tests, no compiles, no typechecks, no full-repo lint, no Swift, Docker
or packaging gates, and no local-load or concurrency caps (all stay in hosted CI's `ci-success`).

CI waits: auto-merge waits for required checks, so arm and move on. Wait (the run's one `run-drive wait`) only when the next step needs the result: a red proof, an open stacked base, a repair log, a deploy or stage proof of a merged change, or the closing `ci-required:` check.

Red proof runs in hosted CI, started by the root: push the red commit as a scratch draft PR on `<lane branch>-red-never-merge` titled `[never merge]`, open the real PR ready at the same time with `--no-auto`, arm it once the red run fails for the right reason, then close the scratch PR and delete its branch. Local test runs are not a red proof.

Main between landings: before each landing read main's latest required-check state once, never waiting; red main takes only its fix or a listed flake with an open fix issue; at stop check `ci-required:` once on final main.

Re-sync per run.md plus: dependency repins (agent-core and protocol, in lockstep order).

Maintainers: the tracker working model is `~/repos/agent-docs/docs/github-tracker.md`.

## Queue

- The queue is open GitHub issues labelled `ready`. The retired board is historical only.
- Only the root writes issues and labels, using `gh`. A lane reports its proposed
  label changes and acceptance evidence.
- A queue row names `#N`; a legacy id (`BML-0001`) resolves with `just issue <ID>`.
- Never queue the Dependency Dashboard (#2) or a `blocked`, `needs-owner` or `needs-triage` issue.

## Traps

- Dependency lockstep: `brewmdm-protocol -> brewmdm-agent-core -> both agent products`. Never use a local
  path dependency or pick a different protocol revision.
- `hygiene-check` fails on trailing whitespace in any tracked file, so every file a change adds is gated.
- The policy checker pins `Package.swift`, `Scripts/` and `docs/dependency-pinning.md` exactly; a change
  to any of them is a repin and follows the lockstep order.
