# Loop: brewmdm-linux-agent
guarded-paths: .github/workflows/**, justfile, LOOP.md
tier: guarded
gate: just check
ci-required: ci-success
grafana-stack: none
tracker: github
landing: pr

A pre-v1 bootstrap repository: a Swift package with one build-only target, `BrewMDMLinuxAgent`, over the
pinned agent-core and protocol, and the policy checks that pin them. Protocol and agent-core changes are not owned here, and nothing is ever
repinned out of order (read `docs/dependency-pinning.md` first). Before pushing, changed-file
formatting and light lint only (`just --fmt --check`, `git diff --check`, `actionlint` on changed
workflows) may run locally; no tests, no compiles, no typechecks, no full-repo lint, no Swift, Docker
or packaging gates, and no local-load or concurrency caps (all stay in hosted CI's `ci-success`).

Open ready pull requests without waiting in draft for red proofs (run any red proof in parallel),
do not wait for `main`'s merge run between landings (check `main` and stop landing only if `main`
goes red), and do not re-sync branches on unrelated `main` moves (re-sync only for conflicts,
overlapping files or dependency repins).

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
