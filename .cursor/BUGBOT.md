# Review the Linux agent bootstrap

## What this is

This repository defines the Linux agent's Swift package dependencies and checks their bootstrap policy. It has no product targets yet. The shared implementation and generated protocol bindings belong to their source repositories.

## What must stay true

- Follow the order in `docs/dependency-pinning.md`. Select an immutable core release and keep the direct protocol revision equal to the one that release embeds. Keep `Package.swift` and `Package.resolved` aligned. Verify pins against the published package coordinates.
- Keep the target boundary compatible with Linux. Check the full target boundary when moving shared code. Keep privilege, signing, packaging and service management in their appropriate product layers.

## Where to look hardest

- In `Scripts/check-dependency-policy.sh`, preserve the checks of the manifest, lockfile and pinned policy inputs. For a repin with checked-out dependencies, verify both exact revisions and the selected core's protocol equality.
- In `Scripts/check-dependency-policy.test.sh`, retain negative cases that prove a pin or policy change fails. When changing CI, keep both the policy and Swift manifest outcomes visible and require both in `ci-success`.

## What CI already reports

The checks report formatting, whitespace, manifest parse and policy failures. Review pin ownership, cross-repository compatibility and failure cases the tests do not cover.

## How changes are verified

`just check` runs the policy mutation tests, validates the dependency policy and parses the Swift manifest as well as checking repository hygiene. CI runs the native policy and manifest steps and adds the PR evidence, backlog freeze and Zizmor checks to the required aggregate.
