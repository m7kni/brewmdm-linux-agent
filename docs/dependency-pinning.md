# Linux-agent dependency pinning

Status: bootstrap contract. This document is authoritative for the Linux
product's first dependency graph and must remain in place before product code
is moved here.

## Locked graph

The lockstep is three deep:

```text
brewmdm-protocol -> brewmdm-agent-core -> both agent products
```

The selected immutable agent-core release coordinate is `v0.1.34`. It resolves
to commit `6fd1ae98332a774abe0b370898ee1ea82a3f1d1c`. That core release embeds
protocol revision `7f0642708a1e306bb7ff789448a36340e0367fc6`, which is also the
Linux product's direct protocol pin. The equality is intentional and is
checked against the immutable sources in policy roots mode.

`Package.swift` selects the core release coordinate and retains a direct,
full-revision protocol dependency for imports that are not supplied by the
core. `Package.resolved` records the immutable core commit and the exact
protocol revision. Neither dependency may become a local path dependency.

## Repin ownership and order

Repinning proceeds in this order, with each owner validating its own checkout:

1. The protocol owner lands or identifies the immutable protocol revision.
2. The agent-core owner repins to that exact protocol revision, runs the core
   gate, and publishes an immutable release. The release records the protocol
   revision it embeds.
3. The macOS-agent owner and Linux-agent owner independently repin to the same
   immutable core release. Each product updates its direct protocol pin to the
   revision embedded by that release and proves equality before releasing.

A product must never select a core release and a different direct protocol
revision. A protocol change therefore completes the whole order before either
product release is repinned.

## Verification boundary

The ordinary policy gate proves that the product manifest, lockfile and written
coordinates agree. Its mutation tests exercise roots mode with synthetic Git
checkouts, offline and without credentials.

CI's `linux-swift` job checks out the real agent-core and protocol commits
that `Package.resolved` pins, persisting no credential (agent-core takes a
read-only deploy key while it is private), and runs `just policy-check` against them. Roots mode
checks both checkout HEADs, the core release coordinate and the embedded
revision in the immutable core manifest and checked-out copy. The job then
builds from those checkouts in the pinned Swift image on native amd64 and arm64
runners, using exactly the committed lock (`--force-resolved-versions`). A
maintainer runs the same proof with `just swift-check <core root> <protocol
root>`.

Two further checks run in that build. SwiftPM refuses a graph in which the
direct protocol pin and the core's protocol pin are different revisions. The
product's `PinEqualityTests` then require the manifest's direct pin and the
lock's protocol pin to equal `BrewMDMAgentBuild.compiledProtocolRevision`, the
revision the linked core release was compiled against, which catches a core
whose compiled revision drifted from its own manifest.
