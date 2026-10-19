# BrewMDM Linux agent

The pre-v1 Linux endpoint product for the v2 programme. There is deliberately no runtime
implementation yet; package and release work waits until the observe and enforce tasks on this board
have set the Linux source boundary.

Loops: the protocol lives in `~/repos/agent-docs/sources/loop/` (this board's "Loop protocol pointer" doc points there); this repository's loop facts are in `LOOP.md`.

**Never name a competing product** in code, comments, commits, docs, tests, fixtures, tasks or UI prose. A vendor BrewMDM integrates with is named plainly. The full constraint list is in `brewmdm-control-plane/AGENTS.md`.

## Board

Prefix `bml` (immutable, four-digit IDs), milestone `v2-linux`. Do not create Linux tasks on another repo's board.
If the board's "Loop protocol pointer" doc is missing, report it; do not copy one from another
checkout.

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

<!-- BACKLOG.MD GUIDELINES START -->
<!-- backlog.md-instructions-version: 1.50.1 -->
<CRITICAL_INSTRUCTION>

## Backlog.md Workflow

This project uses Backlog.md for task and project management.

**For every user request in this project, run `backlog instructions overview` before answering or taking action.**

Use the overview to decide whether to search, read, create, or update Backlog tasks.

Before task lifecycle actions, read the matching detailed guide:
- `backlog instructions task-creation` before creating or splitting tasks
- `backlog instructions task-execution` before planning, changing status or assignee, adding a plan or implementation notes, or implementing task work
- `backlog instructions task-finalization` before checking acceptance criteria, writing final summaries, or moving tasks to terminal statuses

Use `backlog <command> --help` before running unfamiliar commands. Help shows options, fields, and examples.

Do not edit Backlog task, draft, document, decision, or milestone markdown files directly. Use the `backlog` CLI so metadata, relationships, and history stay consistent.

</CRITICAL_INSTRUCTION>
<!-- BACKLOG.MD GUIDELINES END -->
