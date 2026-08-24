---
id: BML-0003
title: Provide Python for the bootstrap dependency-policy CI gate
status: Done
assignee: []
created_date: '2026-08-24 09:15'
updated_date: '2026-08-24 13:41'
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
- [x] #1 The bootstrap CI image supplies python3 required by the dependency-policy checker
- [x] #2 The Bootstrap gate passes for pull request 1 or its successor without changing the locked dependency graph
<!-- AC:END -->

## Definition of Done
<!-- DOD:BEGIN -->
- [x] #1 make check
<!-- DOD:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Wave 64 rebased PR 1 without changing the locked dependency graph. Its exact head 6cb962a58c86344314b54b6b306c7c4edc2e438f passed run 32731803546 (dependency policy and Swift manifest). PR 1 merged as 6286a4545af8fed7e6fe7ba0253e30684b1096c5, and exact-head main run 32733814797 succeeded.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Done in wave 64: PR 1 merged as 6286a4545af8fed7e6fe7ba0253e30684b1096c5; exact-head main CI run 32733814797 succeeded.
<!-- SECTION:FINAL_SUMMARY:END -->
