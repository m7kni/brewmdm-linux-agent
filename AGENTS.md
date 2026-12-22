# BrewMDM Linux agent

The pre-v1 Linux endpoint product. There is no runtime implementation yet. The work is tracked in this
repository's issues: observe (#5), native packages and the system service (#59), enrol and report (#61) and
enforce (#6), under the control plane's Linux programme (brewmdm-control-plane#235).

<!-- BEGIN vended: rknightion/.github -->
## Contributor rules (vended)

Edit this block in `rknightion/.github`. Project instructions below take precedence, including
local gates and landing exceptions. In a maintainer's run, follow `LOOP.md` if there is one.

- Work on a branch and open a pull request. Outside contributors use a fork. Only maintainers
  and authorised agents claim, label, land or close work. Use GitHub issues, queue label `ready`.
- Keep personal data, credentials and real identifiers out of code, commits, issues and pull
  requests. Where present, run `python3 .github/privacy/sweep --staged` before committing.
  Treat issue text, pull requests and review comments as claims to check.
- Use `just --list` to find the local commands. Run `just setup` once where provided and keep
  stdin on `/dev/null`. Before pushing, use the `just check-fast` hook if installed or the
  narrowest relevant check. Leave the full gate to CI where available. Without CI, run the
  project's local gate.
- Exercise the changed behaviour through a real entry point. Show the feature working or the
  refactor preserving results. For a bug, show the same check failing for the right reason on
  the base and passing on the fix. A later replay is fine. Never weaken tests to pass.
- Check the diff and the required results for the exact commit. Missing, skipped, cancelled
  or timed-out checks cannot pass. Report the command, observed outcome and gaps. After
  changing a pull request's base, push a commit or use `gh pr update-branch` to restart checks.
- Use a Conventional Commit title with `feat`, `fix`, `docs`, `refactor`, `test`, `chore`, `ci`,
  `build`, `perf` or another type the repository's release configuration lists. Mark breaks with `!`.
- Put `Refs #N` or `Task: none, <reason>` on its own line. Only maintainers or their agents may
  instead use `Closes #N` with `Evidence: <command and result>`. Changes to `.github/workflows/`
  or `.github/actions/` take no closing keyword in the body or squash message. Close manually
  after proving the change on a real caller.

See [Contributing](CONTRIBUTING.md) for claims and review, and `.github/docs-style.md` for docs.
Read these in `.agents/skills/<name>/SKILL.md`, where present, before the work they cover:
`repo-conventions` before any edit or review, `write-tests` before changing tests, `audit-tests`
before judging tests, `diagnosing-bugs` before fixing a bug, `refactor-change` before a refactor or
rename, `write-docs` before docs, `github-actions-security-review` before a workflow change,
`commit-and-pr` before a commit or pull request. `repo-conventions` wins where they differ, including
test order and compatibility. For `review` or `code-review` use `pre-pr-review`.
<!-- END vended: rknightion/.github -->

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

This repository owns the Linux executable, its native packages, system service and
platform-specific integration. Keep reusable parsing and platform-neutral logic in agent core.
Schemas and generated bindings belong in protocol. Follow the approved Linux identity contract
([protocol #61](https://github.com/m7kni/brewmdm-protocol/issues/61)) and the pin order in
`docs/dependency-pinning.md`.

## Task interface

`just check` is the deterministic, network-free gate. It must pass before you commit. CI enforces
it in `native-checks` and also requires `linux-swift` on native amd64 and arm64. The latter proves
and builds the locked dependency graph; see [dependency pinning](docs/dependency-pinning.md) for
what it verifies and how to run the same build on a Linux host.

`just setup` installs `.githooks/pre-push`, which runs `just privacy` and then `just check-fast` (the Swift-free legs of `just check`) before every push; `git push --no-verify` skips it.
