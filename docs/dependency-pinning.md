# Linux-agent dependency pinning

Status: bootstrap contract. This document is authoritative for the Linux
product's first dependency graph and must remain in place before product code
is moved here.

## Locked graph

The lockstep is three deep:

```text
brewmdm-protocol -> brewmdm-agent-core -> both agent products
```

The selected immutable agent-core release coordinate is `v0.1.15`. It resolves
to commit `926d80294ad6003e937a5e6ec955212ad85cced5`. That core release embeds
protocol revision `2e26a989f186d9864895265ca7e572db3bc571f5`, which is also the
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

CI's `linux-swift` job checks out the real agent-core and protocol commits from
`Package.resolved`. Read-only deploy keys are supplied only to the two checkout
steps. Roots mode checks both checkout HEADs, the core release coordinate and
the embedded revision in the immutable core manifest and checked-out copy. The
job then builds on native amd64 and arm64 using the committed lock rather than
resolving new versions. A maintainer can run the same proof on a Linux host with
`just swift-check <core root> <protocol root>` and both real checkouts. This
build fetches public packages and is not part of the offline `just check`.
