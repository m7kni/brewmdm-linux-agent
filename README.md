# BrewMDM Linux agent

The Linux agent is at the bootstrap stage. The [Swift package manifest](Package.swift)
locks the dependency graph but defines no product target. There is no `brewmdm`
executable, installer, or service to run. The current CI checks dependency policy and
parses the manifest; it does not build or run a Linux agent.

## What observation means

The [first milestone](https://github.com/m7kni/brewmdm-linux-agent/issues/5) is a
headless CLI that prints a local Homebrew inventory snapshot. It will use fixed,
read-only probes of the local Homebrew installation. The inventory source is the
[version 2 JSON for installed packages from `brew info`](https://docs.brew.sh/Manpage#info-abv-options-formulacask-),
not an operating-system package database or a remote catalogue. The shared agent core
projects that output into inventory content; protocol owns the normalised wire contract.
The parser in the shared dependency is not a Linux collector in this repository.

The initial target is Homebrew under its [standard Linux prefix](https://docs.brew.sh/Homebrew-on-Linux).
An unavailable observation is not an empty inventory or a compliance pass. Apple-only
facts do not apply on Linux. Observation does not install or update packages, apply
policy, or take commands from callers. It does not require a local socket, companion
app, GUI, or self-update channel.

## What still needs to land

- **Build proof:** the proposed [native Linux CI](https://github.com/m7kni/brewmdm-linux-agent/pull/53)
  targets x86_64 (amd64) and arm64, and the proposed
  [first product library](https://github.com/m7kni/brewmdm-linux-agent/pull/54) gives it
  a target to build. Neither is in the bootstrap checkout. A library build is not proof
  that the CLI runs or that a distribution is supported. See the
  [dependency pinning contract](docs/dependency-pinning.md) for what the current
  checks prove and how protocol and core move together.
- **Install and report:** [native packages and a systemd unit](https://github.com/m7kni/brewmdm-linux-agent/issues/59)
  are separate from [enrolment and authenticated reporting](https://github.com/m7kni/brewmdm-linux-agent/issues/61).
  Reporting still needs Linux identity and platform-keyed facts in the pinned protocol
  and control-plane support for Linux enrolment. The
  [Linux programme](https://github.com/m7kni/brewmdm-control-plane/issues/235) starts
  endpoint proof on one Ubuntu LTS host; it does not establish a distro support matrix.
- **Enforcement:** [policy enforcement](https://github.com/m7kni/brewmdm-linux-agent/issues/6)
  is separate and depends on a proven observation path. Local inventory, native
  packaging, and authenticated reporting do not imply that policy can change a host.
