# Linux-agent dependency pinning

Status: bootstrap contract. This document is authoritative for the Linux
product's first dependency graph and must remain in place before product code
is moved here.

## Locked graph

The lockstep is three deep:

```text
brewmdm-protocol -> brewmdm-agent-core -> both agent products
```

The selected immutable agent-core release coordinate is `v0.1.1`. It resolves
to commit `5918583c2af48faa49faf180d95ed2aca39335af`. That core release embeds
protocol revision `1b8999df67e7f45f3a2b829b042a6509a9a9949d`, which is also the
Linux product's separate protocol pin. The equality is intentional and is
checked by the repository policy gate.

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
   immutable core release. Each product updates its separate protocol pin to the
   revision embedded by that release and proves equality before releasing.

A product must never select a core release and a different direct protocol
revision. A protocol change therefore completes the whole order before either
product release is repinned.

## Verification boundary

The bootstrap gate proves the committed manifest, lockfile, and written
coordinates agree. CI can pass immutable checkouts to the same checker; in
that mode it additionally proves both checkout HEADs and reads the embedded
protocol revision from the core manifest. Source implementation and package
release work are intentionally outside this bootstrap contract.
