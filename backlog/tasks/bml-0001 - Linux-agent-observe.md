---
id: BML-0001
title: 'Linux agent, observe'
status: To Do
assignee: []
created_date: '2026-08-23 21:55'
labels: []
milestone: m-0
dependencies: []
type: feature
ordinal: 1000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Build the CLI-only, headless Linux observation path after the platform/prefix authority, platform-keyed facts protocol, custody contract, and immutable shared-core prerequisites are landed. Report enrollment, device identity, platform, prefix, Homebrew inventory, and status through existing authenticated protocol paths. Observation is read-only: no socket, GUI, self-update, enforcement, or arbitrary command execution.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 Linux product builds from the immutable core and equality-locked protocol pin on the supported toolchain and architectures.
- [ ] #2 A real Linux endpoint enrolls with signed immutable platform and prefix authority.
- [ ] #3 A real endpoint produces a conformant Homebrew inventory snapshot and appears in the control plane with platform.
- [ ] #4 Missing, unavailable, unsupported, or not-applicable facts never become false passes.
- [ ] #5 The observation path has no socket, GUI, self-update, or arbitrary command execution.
- [ ] #6 Real-endpoint evidence and focused tests pass; make check is green.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 make check
<!-- DOD:END -->
