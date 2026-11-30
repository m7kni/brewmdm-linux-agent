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
repinned out of order (read `docs/dependency-pinning.md` first). The gate needs a Swift toolchain, so run
`just check` with stdin from `/dev/null` on a Mac or an orca host with swiftly.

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
