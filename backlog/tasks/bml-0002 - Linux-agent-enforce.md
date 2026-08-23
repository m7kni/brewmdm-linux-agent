---
id: BML-0002
title: 'Linux agent, enforce'
status: To Do
assignee: []
created_date: '2026-08-23 21:55'
labels: []
milestone: m-0
dependencies:
  - BML-0001
type: feature
ordinal: 2000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Extend the proven observation path with fail-closed policy enforcement through the immutable Homebrew prefix. Validate signed policy, platform, prefix ownership, inventory freshness, and custody before any mutation. Keep operations fixed and allowlisted, with no socket, GUI, self-update channel, or caller-selected command execution.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 A valid signed policy enforces formula state on a real Linux endpoint under the service-owned prefix.
- [ ] #2 Invalid, stale, mismatched, unavailable, or unauthorised inputs refuse before mutation and persist an auditable failure.
- [ ] #3 Casks and unsupported catalogue entries are reported not-applicable or refused rather than treated as installable.
- [ ] #4 Restart, replay, partial failure, and interrupted mutation cases remain idempotent and fail closed.
- [ ] #5 No privilege escalation, arbitrary command execution, socket, GUI, or self-update path exists.
- [ ] #6 Supported Linux matrix evidence, adversarial review, focused tests, and make check pass.
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 make check
<!-- DOD:END -->
