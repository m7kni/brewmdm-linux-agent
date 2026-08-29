---
id: BML-0004
title: Migrate the repo task surface to just and retire Makefiles and ad-hoc scripts
status: Done
assignee: []
created_date: '2026-08-28 19:29'
updated_date: '2026-08-29 14:44'
labels:
  - 'wave:2-fleet'
dependencies: []
priority: medium
type: chore
ordinal: 4000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
# Migrate m7kni/brewmdm-linux-agent task surface to `just`

Follows the fleet `just` standard (frozen 2026-08-28, verified against `just 1.58.0`). Read that
standard's §1–§13 before making any change here — this task does not restate the FROZEN rules, it
applies them to this repo's actual files.

## 1. Outcome

`m7kni/brewmdm-linux-agent` has one top-level `justfile` implementing the seven mandatory recipes.
`Makefile` is deleted. `Scripts/check-dependency-policy.sh` and
`Scripts/check-dependency-policy.test.sh` are unchanged on disk (KEEP) and reachable only via `just`
recipes — nobody types `sh Scripts/...` again. `.github/workflows/ci.yml`'s two jobs (`check`,
`manifest`) each call one `just` recipe instead of inline shell. `AGENTS.md` and
`backlog/config.yml` reference `just check`, not `make check`. `just check` run locally is exactly
the union of what the two CI jobs enforce.

This repo is a pre-v1 bootstrap: no `Sources/`, no `Tests/`, no application code, no linter or
formatter tool configured. Do not invent one — the mandatory `fmt`/`lint`/`test` recipes exist as
thin/no-op-honest wrappers around what genuinely exists today (the justfile's own formatting, and the
dependency-policy mutation test), with a comment marking where real tooling plugs in later.

## 2. The complete justfile

Drop this in as `justfile` at the repo root, verbatim, then run `just --fmt` once (see §8, step 1) to
let `just` normalize its own indentation before checking it in.

```just
set shell := ["bash", "-euo", "pipefail", "-c"]
set positional-arguments

# show the task surface
default:
    @just --list

# resolve Swift package dependencies into the local .build cache (idempotent, network required)
setup:
    @swift package resolve

[group('check')]
# format the justfile in place (no Swift sources exist yet to format with a Swift formatter)
fmt:
    @just --fmt

[group('check')]
# verify the justfile is formatted; add a Swift formatter step here once Sources/ exists
fmt-check:
    @just --fmt --check

[group('check')]
# no linter is configured yet — this bootstrap repo has no Swift sources to lint
lint:
    @echo "no linter configured in this bootstrap repo"

[group('check')]
[no-exit-message]
# run the dependency-policy mutation test suite (the only tests this bootstrap repo has)
test filter="":
    @sh Scripts/check-dependency-policy.test.sh

[group('check')]
[no-exit-message]
# verify Package.swift / Package.resolved match the frozen immutable dependency policy
# (optional args: an agent-core checkout root, then a protocol checkout root, to also
# verify their HEADs — matches Scripts/check-dependency-policy.sh's own argument contract)
policy-check *args:
    @sh Scripts/check-dependency-policy.sh "$@"

[group('check')]
[no-exit-message]
# parse the dependency-only Swift package manifest (catches Package.swift syntax errors)
manifest-check:
    @swift package dump-package >/dev/null

[group('check')]
[no-exit-message]
# fail on invalid diff conflict markers or trailing whitespace in any tracked file
hygiene-check:
    @git diff --check
    @! git grep -nI -E '[[:blank:]]+$'

[group('check')]
# the full local gate — exactly the union of what CI's check and manifest jobs enforce
check: fmt-check lint test policy-check manifest-check hygiene-check

[group('build')]
[confirm('remove .build/? `just setup` can reproduce it')]
# remove the local SwiftPM build cache
clean:
    rm -rf .build

# --- CI-only entry points: one per job, so each workflow step stays one line ---
# check job runs on the arc-arm64 host with no Swift toolchain — must not depend on
# anything under manifest-check. manifest job runs swift:6.3 in a container and only
# needs the manifest parsed. Keep this split; do not merge it into one `just check` call.

[private]
_ci-host: test policy-check hygiene-check

[private]
_ci-manifest: manifest-check
```

## 3. Makefile disposition

| Make target | Replacement | Notes |
|---|---|---|
| `check` (`.DEFAULT_GOAL`) | `just check` | Splits into `fmt-check lint test policy-check manifest-check hygiene-check`. The Makefile ran the two script lines, `swift package dump-package`, `git diff --check`, and the trailing-whitespace `git grep` as one undifferentiated target; the justfile names each step so CI can run the host-safe subset and the swift-toolchain subset separately (§5). |

`Makefile` has exactly one target. After the justfile is verified locally and CI is switched
(§8), `git rm Makefile`.

## 4. Script disposition

| Script | Disposition | Recipe | Why |
|---|---|---|---|
| `Scripts/check-dependency-policy.sh` | **KEEP** | `just policy-check [agent-core-root] [protocol-root]` wraps it via `[no-exit-message]` | Real program: ~120 lines, non-trivial control flow (positional-arg parsing, a `fail()` helper, an embedded Python heredoc that parses and validates `Package.resolved` JSON, conditional checks against optional checkout roots). Not "cd + run a tool" — this stays a file per §6. |
| `Scripts/check-dependency-policy.test.sh` | **KEEP** | `just test` wraps it via `[no-exit-message]` | Shell test suite (§6 explicitly: "Shell test suites … These are tests; the recipe runs them"). Has functions (`copy_fixture`, `run_checker`, `expect_failure`), a `trap … EXIT`, and a loop of failure-case fixtures — non-trivial control flow, cannot be inlined into recipe lines. |

Neither script is absorbed or edited. Both stay exactly as they are on disk; only their entry point
changes from `sh Scripts/foo.sh` to `just <recipe>`.

## 5. CI changes

Only workflow file in this repo: `.github/workflows/ci.yml`. It has **no `ci-success` aggregator
job** — do not add one, that is out of scope for this task. Two jobs, both change:

### Job `check` (runs on `arc-arm64`, no container, no Swift toolchain)

Before:
```yaml
      - name: Assert immutable dependency coordinates and equality
        run: |
          sh Scripts/check-dependency-policy.test.sh
          sh Scripts/check-dependency-policy.sh
          git diff --check
          ! git grep -nI -E '[[:blank:]]+$'
```

After — insert the setup-just step right after checkout, replace the `run:` block:
```yaml
      - name: Check out repository
        uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false

      - uses: extractions/setup-just@<pinned-sha> # v4
        with:
          just-version: '1.58.0'

      - name: Assert immutable dependency coordinates and equality
        run: just _ci-host
```
Do not add a `setup` step here — `swift package resolve` needs a Swift toolchain this runner does
not have, and none of `test`/`policy-check`/`hygiene-check` need it.

### Job `manifest` (container `swift:6.3@sha256:...`)

Before:
```yaml
      - name: Parse dependency-only package manifest
        run: swift package dump-package >/dev/null
```

After:
```yaml
      - name: Check out repository
        uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false

      - uses: extractions/setup-just@<pinned-sha> # v4
        with:
          just-version: '1.58.0'

      - name: Parse dependency-only package manifest
        run: just _ci-manifest
```
Resolve `<pinned-sha>` to the current `extractions/setup-just` release tag's commit SHA and keep the
`# v4` trailing comment convention used by the pinned `actions/checkout` line already in this file.

**Do not change:** job names, `runs-on: arc-arm64`, the `container:` pin
(`swift:6.3@sha256:f2c50c083788a59d534a26c5d90b54023494a1c7d875aa6ef8c5837b0e08c7aa`), `permissions:
contents: read`, the `concurrency:` block, `persist-credentials: false`, the `actions/checkout` SHA
pin, `timeout-minutes:`, the `on:` triggers. There is no matrix, no `workflow_call`, no
`uses: rknightion/.github/...` / `uses: m7kni/.github/...` reusable call in this file — nothing of
that kind to preserve beyond what's listed above.

## 6. Docs and agent-contract changes

### `AGENTS.md` (and its `CLAUDE.md` which is only `@AGENTS.md`)

- Section "Board and definition of done": replace `` `make check` `` with `` `just check` ``.
- Section "Gate and CI": currently reads:

  > `make check` is deterministic and network-free at bootstrap. It runs the dependency-policy
  > mutation test, validates the immutable manifest/lockfile contract, parses the Swift package
  > manifest, and checks whitespace. CI runs the same gate and may additionally provide checked-out
  > dependency roots so the policy can verify their immutable HEADs and the core's embedded protocol
  > revision.

  Replace with (keep the CI-provided-roots sentence — it's still true, `policy-check *args` still
  takes those roots):

  > `just check` is deterministic and network-free at bootstrap. It runs the dependency-policy
  > mutation test, validates the immutable manifest/lockfile contract, parses the Swift package
  > manifest, and checks whitespace. CI enforces the same set of checks, split across its `check` and
  > `manifest` jobs by runtime environment, and may additionally pass checked-out dependency roots to
  > `just policy-check` so the policy can verify their immutable HEADs and the core's embedded
  > protocol revision.

- Add a "## Task interface" section (verbatim per fleet standard §9, adjusted for this repo's gate
  name — same text, `just check` already matches):

  ```markdown
  ## Task interface

  This repo's task surface is a `justfile`. Discover it, don't guess it:

      just --list                        # human-readable
      just --dump --dump-format json     # machine-readable
      just --show <recipe>               # what a recipe actually runs

  - `just check` is the full gate and is exactly what CI enforces (split across CI's `check` and
    `manifest` jobs by runtime environment — see the justfile's `_ci-host` / `_ci-manifest`
    recipes). It must pass before you commit.
  - Prefer `just <recipe>` over the underlying tool. If you are typing
    `sh Scripts/check-dependency-policy.sh`, you want `just policy-check`.
  - Run `just` with stdin from /dev/null. Recipes marked `[confirm]` are destructive — stop and ask
    before running one; never pass `--yes` or `JUST_YES=1`.
  - If a task you need does not exist, add a recipe with a `#` doc comment and a `[group(...)]`
    rather than running a bare command.
  ```

  Do not paste the recipe list itself into AGENTS.md (fleet standard §9) — the block above is the
  contract, not an inventory.

No other file in this repo (`README` doesn't exist, `docs/dependency-pinning.md` doesn't mention
`make`) references `make` or a script path outside AGENTS.md.

## 7. `backlog/config.yml`

Current:
```yaml
definition_of_done: ["make check"]
```
New:
```yaml
definition_of_done: ["just check"]
```
Apply this through the `backlog` CLI (e.g. `backlog config set definition_of_done "just check"` or
the CLI's equivalent edit command — check `backlog config --help` for the exact form), never by
hand-editing `backlog/config.yml`. AGENTS.md's own `<CRITICAL_INSTRUCTION>` block in this repo
already says the same.

## 8. Order of work

1. Add the justfile from §2 at the repo root. Run `just --fmt` once to let `just` normalize it, then
   `just --fmt --check` to confirm it's now clean. Run `just check` locally end to end and confirm it
   passes and its behavior matches today's `make check` (same five real checks: mutation test,
   policy check, manifest parse, `git diff --check`, trailing-whitespace grep).
2. Run `just _ci-host` and `just _ci-manifest` locally too (they're the same recipes `check` already
   exercises, but confirm the private split works standalone since CI calls them, not `check`,
   directly).
3. Edit `.github/workflows/ci.yml` per §5: insert the `extractions/setup-just` step in both jobs,
   collapse both `run:` blocks to one line each. Push and confirm both jobs go green.
4. Update `AGENTS.md` per §6.
5. Update `backlog/config.yml`'s `definition_of_done` via the `backlog` CLI per §7.
6. Only once CI is green on the new workflow and nothing references `make` or a bare `sh
   Scripts/...` invocation anywhere in the repo: `git rm Makefile`.

Justfile and local verification first; CI second; the Makefile deletion is the last step, once
nothing points at it any more.

## 9. Traps specific to this repo

- **Do not merge the two CI jobs into one `just check` step.** `check` job runs on bare `arc-arm64`
  with no Swift toolchain; `manifest` job runs inside `swift:6.3` specifically because
  `swift package dump-package` needs the toolchain. `just check` (which includes `manifest-check`)
  will fail on the `check` job's runner if you point that job at it. Use `_ci-host` / `_ci-manifest`
  as designed.
- **`policy-check`'s variadic `*args`** feeds an optional agent-core root and protocol root into
  `Scripts/check-dependency-policy.sh` (its own arg contract: `[agent_core_root] [protocol_root]`).
  Bare `{{args}}` interpolation loses quoting on any path containing a space (fleet standard §10);
  the justfile above already uses `set positional-arguments` + `"$@"` — keep that pairing, don't
  simplify it back to `{{args}}`.
- **`hygiene-check`'s two lines are independent shells** (`git diff --check` then the `git grep`).
  `set shell := [...,"-euo","pipefail","-c"]` means each line still aborts the recipe on failure, so
  behavior matches the Makefile's line-by-line `@`-prefixed target — no functional change, just
  confirm this while verifying step 1.
- **`test` takes a `filter=""` param per the mandatory vocabulary contract but the underlying runner
  (`Scripts/check-dependency-policy.test.sh`) doesn't support filtering individual fixtures.** The
  param exists to satisfy the seven-recipe contract; it is accepted and silently unused. Do not wire
  it to a grep or sed against the script — that would be inventing behavior the script doesn't have.
- **`swift package dump-package` and `swift package resolve` need `python3` too** — no, only
  `check-dependency-policy.sh` needs `python3` (for the `Package.resolved` JSON validation), and
  that's already true today, unrelated to this migration. Don't add a `require('python3')` guard
  inside `policy-check` — the script already fails loudly (`command -v python3 >/dev/null 2>&1 ||
  fail ...`) if it's missing.
- **No `fmt`/`lint` tooling exists yet.** When `Sources/` and a real Swift toolchain workflow land in
  a later task, `fmt`/`fmt-check`/`lint` need real bodies (`swift-format format --in-place
  --recursive Sources Tests` / `swift-format lint --recursive ...` per the fleet standard's Swift
  reference section). Don't add that tooling as part of this task — it's out of scope until sources
  exist.

## 10. Out of scope

- `Scripts/check-dependency-policy.sh` and `Scripts/check-dependency-policy.test.sh` — content
  unchanged, KEEP per §4.
- `Package.swift`, `Package.resolved`, `docs/dependency-pinning.md` — the dependency-pinning policy
  itself is untouched; this task only changes how its checker scripts are invoked.
- `.coderabbit.yaml`, `renovate.json`, `.gitignore` — no `make`/script references, nothing to change.
- No release-please, CodeQL, zizmor, actionlint, scorecard, dependency-review, or container-publish
  workflow exists in this repo — nothing of that kind to touch or preserve.
- There is no `ci-success` aggregator job in `ci.yml` — do not add one; that's a separate concern
  from this migration.
- Adding real `fmt`/`lint`/`build`/`test` tooling for actual Swift sources — this repo has none yet
  (pre-v1 bootstrap). That lands with the observe/enforce implementation tasks, not here.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Top-level justfile exists with all seven mandatory recipes (default, setup, fmt, fmt-check, lint, test, check) plus policy-check, manifest-check, hygiene-check, and the private _ci-host/_ci-manifest recipes
- [x] #2 just check passes locally and its recipe set (fmt-check lint test policy-check manifest-check hygiene-check) covers exactly what ci.yml's check and manifest jobs enforce
- [x] #3 just --fmt --check passes on the justfile
- [x] #4 Makefile is deleted from the repo root
- [x] #5 Scripts/check-dependency-policy.sh and Scripts/check-dependency-policy.test.sh are unchanged on disk and reachable only via just policy-check and just test
- [x] #6 AGENTS.md no longer references make check, references just check instead, and carries the fleet-standard Task interface section
- [x] #7 just --list shows a doc comment for every public recipe and the check group for every public recipe except the standard-un-grouped default and setup recipes
- [x] #8 backlog/config.yml definition_of_done is ["just check"], changed through the documented list-valued configuration exception after backlog config set confirmed definitionOfDone cannot be set directly
- [x] #9 ci.yml retains both job names, arc-arm64, timeout, permissions, concurrency, checkout pin, and persist-credentials setting; each job asserts runner-baked just 1.58.0 and invokes its private Just recipe, while the manifest recipe runs the same pinned swift:6.3 image through Docker because a job container cannot execute the runner-baked binary
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 just check
<!-- DOD:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. Map the current Makefile, scripts, workflow, documentation, hook references, and Backlog configuration against the campaign standard and binding comments.
2. Add the top-level justfile with the mandatory task surface, retained script wrappers, and private CI split; retain runner-baked Just for arc-arm64 and assert its version rather than installing it.
3. Replace CI task commands with one-line Just invocations, update the documented gate and Backlog definition of done through the CLI, then delete the Makefile after reference sweeps.
4. Validate Just formatting/dump/local gate, workflow syntax and hooks; commit named paths, push main, confirm CI green at the final SHA, then finalize BML-0004 with objective evidence.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Implemented the Just surface and CI split. Applied binding comment #1 over the stale task body: arc-arm64 asserts its runner-baked `just 1.58.0`; no `extractions/setup-just` action was added. Corrected the stale private-split omission by including `fmt-check` and the honest no-op `lint` in `_ci-host`, so `_ci-host` plus `_ci-manifest` equals `just check`. Local `just --fmt --check`, JSON dump, `just check`, `_ci-host`, `_ci-manifest`, and actionlint all passed.

CI run 33257945213 proved the host job uses runner-baked Just successfully but the Swift job container cannot see it. A bind-mount attempt (run 33258020333) produced an inaccessible directory through the runner Docker boundary; diagnostic run 33258085795 confirmed the host binary is `/usr/local/bin/just` while the container mount target was a directory. The final design runs `just _ci-manifest` on arc-arm64 and has its private recipe invoke the same pinned Swift image with Docker. Local `SWIFT_MANIFEST_IMAGE=... just _ci-manifest` passed.

Final evidence: `just --fmt --check`, JSON dump validation, and `just check` passed; `SWIFT_MANIFEST_IMAGE=<pinned image> just _ci-manifest` passed locally; actionlint passed. CI run 33258300422 concluded success at a99f20ac7397d2611ee1de192a7788ae0324bce5 with both jobs successful. CodeRabbit was intentionally skipped because this lane changed declarative Just/CI/configuration wiring without branching logic. A complete grep sweep found no non-tracker `make check`, setup-just, or direct retained-script invocation; historical Backlog references for other tasks/documents remain outside BML-0004 write authority.
<!-- SECTION:NOTES:END -->

## Comments

<!-- COMMENTS:BEGIN -->
author: campaign-ordering
created: 2026-08-29 09:18
---
## Fleet ordering — WAVE 2. Starts after the Wave 0 pilot (`sf2loki` / SFL-0073) and the Wave 1 hubs land.

Within Wave 2 the order is free — these repos do not depend on each other. Batching by language is worthwhile so one lane reuses its Makefile-to-recipe mapping across similar repos.

Do not start before the pilot reports. The standard may be amended off the back of it, and picking this up early risks coding against a superseded seam.

**Provisioning `just` in CI.** Which mechanism depends on the runner, and the two must not be mixed:

| Runner | Mechanism |
| --- | --- |
| `arc-arm64` (m7kni self-hosted) | `just` is **baked into the runner image** by `m7kni/ci-tools` (`runner-image/Dockerfile`, `ARG JUST_VERSION`). Do **not** add `extractions/setup-just`, and delete the step if this repo already has one — it installs a second `just` earlier on `PATH` and turns the image pin into a lie. |
| GitHub-hosted (all `rknightion` repos) | `extractions/setup-just`, SHA-pinned, with an explicit `just-version:`. |

Both sides currently sit on **1.58.0** and are Renovate-managed. `ci-tools`' `Tool version drift` workflow fails if the Dockerfile `ARG` and the published image ever disagree, and lists any repo still carrying a second pin.

**While you are in the workflow files, check the hub pin.** On 2026-08-29 Renovate was unfrozen for `rknightion/.github` in `m7kni/renovate-config` — it had been `enabled: false` on the mistaken belief that callers tracked `@main`, which froze the fleet across 19 different hub SHAs (v1.3.1 June → v1.9.7 August) so that no hub fix ever propagated. Bumps now arrive as one grouped, CI-gated, automerged PR per repo. **A `uses:` whose comment is not a real `# vX.Y.Z` still cannot be bumped** (it resolves to a digest-only update, which the fleet rules disable) — if you find one, repair the comment as part of this task.
---

author: campaign-ordering
created: 2026-08-29 10:43
---
## Standard amendment — `ci` is the sanctioned superset of `check` (RATIFIED)

This supersedes the frozen wording *"`check` is the complete local gate and reproduces every CI job that can run off a GitHub runner"*, which several lanes could not honour without making the pre-commit gate depend on a Docker daemon.

**The definitions now are:**

- **`check`** — everything that runs with **only the language toolchain installed**. This is the pre-commit gate. A leg that runs on a bare toolchain belongs here *however long it takes*.
- **`ci`** — `check` plus the legs CI gates that need a **Docker daemon, a service container, or cross-compilation**, and nothing else. Written as `ci: check <heavy legs>`.

**Every leg you put in `ci` must carry a comment naming which of those three it needs.** That comment is the guard: without it `ci` becomes the bin for anything slow or awkward, `check` quietly stops meaning much, and the fleet is back to a per-repo gate.

Eleven of the 42 lanes arrived at this shape independently before it was ratified, which is why it won.

**If this repo has no such legs, it has no `ci` recipe at all** and `check` is the whole gate. Do not add an empty one.
---
<!-- COMMENTS:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Retired the Makefile for a formatted top-level justfile, retained both non-trivial dependency-policy scripts behind Just recipes, and rewired CI to runner-baked Just 1.58.0. The manifest job invokes the same pinned Swift image through the private Docker-backed recipe because a job container cannot execute the runner-baked binary. Verified locally with the Just gates, private manifest recipe, actionlint, and CI run 33258300422 at a99f20ac7397d2611ee1de192a7788ae0324bce5.
<!-- SECTION:FINAL_SUMMARY:END -->
