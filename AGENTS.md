# BrewMDM Linux agent

The pre-v1 Linux endpoint product for the v2 programme. There is deliberately no runtime
implementation yet; package and release work waits until the observe and enforce tasks in this repository's issues
have set the Linux source boundary.

**Never name a competing product** in code, comments, commits, docs, tests, fixtures, tasks or UI prose. A vendor BrewMDM integrates with is named plainly. The full constraint list is in `brewmdm-control-plane/AGENTS.md`.

## Tracking work

Work is tracked in this repository's GitHub issues. A pull request says `Closes #N` with the
`Acceptance evidence` table for each issue it completes, `Refs #N` for work on an issue that stays open,
or `Task: none, <reason>` on a line of its own. A pull request that changes `.github/workflows/` never
carries a closing keyword. Contributors never need the Project or the tracker tool.
`just issue BML-0001` prints the issue a legacy board id became; the ids are mapped in
`.github/tracker/id-map.json`. Do not create Linux tasks on another repository's tracker.

## Dependency lockstep

`brewmdm-protocol -> brewmdm-agent-core -> both agent products`. **Read `docs/dependency-pinning.md`
before any repin or source move.** `Package.swift` selects an immutable core release; the direct
protocol pin (full revision) must equal the revision that core release embeds. Never use a local path dependency,
pick a different protocol revision, or repin out of order. Protocol and agent-core changes are not
owned here.

## Linux boundary

Only Linux-compatible sources. No platform-specific privilege, signing, packaging or service-manager
behaviour. Schemas and generated bindings stay in protocol. Name and compile the complete Linux
target boundary before moving shared code.

## Task interface

`just check` is the full gate, deterministic and network-free, and exactly what CI enforces (split
across the `check` and `manifest` jobs). It must pass before you commit. CI may pass checked-out dependency roots to `just policy-check` to
verify their immutable HEADs and the core's embedded protocol revision.
