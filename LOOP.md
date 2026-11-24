# Loop: brewmdm-linux-agent
guarded-paths: .github/workflows/**, justfile, LOOP.md
tier: guarded
gate: just check
ci-required: ci-success
grafana-stack: none
tracker: github
landing: pr

A pre-v1 bootstrap repository with no product sources: a dependency-only Swift package manifest and the
policy checks that pin it. Protocol and agent-core changes are not owned here, and nothing is ever
repinned out of order (read `docs/dependency-pinning.md` first). The gate needs a Swift toolchain, so run
`just check` with stdin from `/dev/null` on a Mac or an orca host with swiftly.

Maintainers: the tracker working model is `~/repos/agent-docs/docs/github-tracker.md`.

## Queue

- The queue is `just tracker queue`: open issues of `m7kni/brewmdm-linux-agent` at Status `Ready` on the
  m7kni Project (number 2). `backlog/` is frozen history, never the queue.
- A charter selects work by labels and Project fields (Status, `Lane`, type, `Priority`), never by a
  list of legacy ids.
- Only the root writes issues and the Project, through `just tracker`. A lane returns the status
  change and the AC ticks it wants.
- A queue row names the issue as `#N`. A legacy id (`BML-0001`) resolves with `just issue <ID>`.
- Never queue the Renovate Dependency Dashboard (#2) or a `needs-triage` issue.

## Traps

- Dependency lockstep: `brewmdm-protocol -> brewmdm-agent-core -> both agent products`. Never use a local
  path dependency or pick a different protocol revision.
- `hygiene-check` fails on trailing whitespace in any tracked file, so every file a change adds is gated.
- The policy checker pins `Package.swift`, `Scripts/` and `docs/dependency-pinning.md` exactly; a change
  to any of them is a repin and follows the lockstep order.
