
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

# BrewMDM Linux agent

This repository is the pre-v1 Linux endpoint product for the v2 programme. The
bootstrap intentionally contains no runtime implementation yet. Package and
release work starts only after the observe and enforce tasks on this board have
established the Linux source boundary.

## Board and definition of done

Work is tracked on this repository's Backlog.md board with the immutable
`bml` prefix, four-digit IDs, and the `v2-linux` milestone. The configured
definition of done is `make check`. Do not create Linux tasks on another
repository's board, and do not hand-edit files under `backlog/`.

The board's two canonical generated documents are supplied by the shared
agent-docs registry. If they are absent, report that registry boundary rather
than copying a document from another checkout.

## Three-deep dependency lockstep

The dependency order is:

```text
brewmdm-protocol -> brewmdm-agent-core -> both agent products
```

The Linux product selects the immutable `v0.1.1` core coordinate. Its resolved
core commit is recorded in `Package.resolved`, and its direct protocol
dependency remains pinned by full revision. That direct protocol revision must
equal the revision embedded by the selected core release. The complete order,
owners, coordinates, and equality lock live in
`docs/dependency-pinning.md`; read it before any repin or source movement.

Repin in this order only:

1. The protocol owner identifies the immutable protocol revision.
2. The agent-core owner repins to it, validates the core, and publishes an
   immutable core release that embeds it.
3. Both product owners independently select that core release and update their
   direct protocol pins to the embedded revision.

Never replace the immutable package dependency with a local path dependency,
select a different direct protocol revision, or repin protocol and core out of
order. This repository does not own protocol or agent-core changes.

## Linux boundary

Only Linux-compatible sources belong here. Do not add platform-specific
privilege, signing, packaging, or service-manager behavior to the bootstrap
contract. Protocol schemas and generated bindings remain protocol-owned. A
future implementation must name and compile its complete Linux target boundary
before moving shared code.

## Gate and CI

`make check` is deterministic and network-free at bootstrap. It runs the
dependency-policy mutation test, validates the immutable manifest/lockfile
contract, parses the Swift package manifest, and checks whitespace. CI runs
the same gate and may additionally provide checked-out dependency roots so the
policy can verify their immutable HEADs and the core's embedded protocol
revision.

Keep changes scoped to this repository. Do not commit, push, tag, release, or
write Backlog state from an execution lane unless the parent explicitly owns
that action.
