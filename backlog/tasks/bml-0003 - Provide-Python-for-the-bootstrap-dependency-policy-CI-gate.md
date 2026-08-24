---
id: BML-0003
title: Provide Python for the bootstrap dependency-policy CI gate
status: Parked
assignee: []
created_date: '2026-08-24 09:15'
labels: []
milestone: m-0
dependencies: []
references:
  - 'https://github.com/m7kni/brewmdm-linux-agent/pull/1'
priority: medium
type: bug
ordinal: 3000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Linux onboarding pull request 1 cannot run the bootstrap dependency-policy gate because the CI image lacks python3, which the checked-in policy script requires. Keep the task within the v2 bootstrap boundary.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 The bootstrap CI image supplies python3 required by the dependency-policy checker
- [ ] #2 The Bootstrap gate passes for pull request 1 or its successor without changing the locked dependency graph
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [ ] #1 make check
<!-- DOD:END -->
