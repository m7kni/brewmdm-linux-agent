# Loop: brewmdm-linux-agent
guarded-paths: .github/workflow-policy/**, .github/privacy/**, .github/workflows/release-please.yml, LOOP.md
tier: guarded
gate: just check
ci-required: ci-success, pr-metadata-success
ci-budget: 18m
grafana-stack: none
tracker: github
landing: pr

A pre-v1 bootstrap repository: a Swift package with one build-only target, `BrewMDMLinuxAgent`, over the
pinned agent-core and protocol, and the policy checks that pin them. Protocol and agent-core changes are not owned here, and nothing is ever
repinned out of order (read `docs/dependency-pinning.md` first). Before pushing, changed-file
formatting and light lint only (`just --fmt --check`, `git diff --check`, `actionlint` on changed
workflows) may run locally; no tests, no compiles, no typechecks, no full-repo lint, no Swift, Docker
or packaging gates, and no local-load or concurrency caps (all stay in hosted CI's `ci-success`).

Every pull request job runs on a standard GitHub-hosted image (see `.github/hosted-ci.md`); never add a self-hosted label.
Use the shared landing rules for CI waits and main. When red proof is required, run it in hosted CI. Local runs cannot replace it.

Re-sync per run.md plus: dependency repins (agent-core and protocol, in lockstep order).

## Queue

- The queue is open GitHub issues labelled `ready`. The retired board is historical only.
- A queue row names `#N`; a legacy id (`BML-0001`) resolves with `just issue <ID>`.
- Never queue the Dependency Dashboard (#2) or a `blocked`, `needs-owner` or `needs-triage` issue.

## Traps

- Dependency lockstep: `brewmdm-protocol -> brewmdm-agent-core -> both agent products`. Never use a local
  path dependency or pick a different protocol revision.
- `hygiene-check` fails on trailing whitespace in any tracked file, so every file a change adds is gated.
- The policy checker pins `Package.swift`, `Scripts/` and `docs/dependency-pinning.md` exactly; a change
  to any of them is a repin and follows the lockstep order.
