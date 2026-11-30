# BrewMDM Linux agent

The Linux agent is at the bootstrap stage. The [Swift package manifest](Package.swift)
defines a build-only library over the locked dependency graph. There is no `brewmdm`
executable, installer, or service to run.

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

- **CLI proof:** the native Linux CI gate builds the library and checks the pins on
  x86_64 (amd64) and arm64. A library build is not proof that the CLI runs or that a
  distribution is supported. See the [dependency pinning contract](docs/dependency-pinning.md)
  for what the checks prove and how protocol and core move together.
- **Install and report:** [native packages and a systemd unit](https://github.com/m7kni/brewmdm-linux-agent/issues/59)
  are separate from [enrolment and authenticated reporting](https://github.com/m7kni/brewmdm-linux-agent/issues/61).
  Reporting still needs Linux identity and platform-keyed facts in the pinned protocol
  and control-plane support for Linux enrolment. The
  [Linux programme](https://github.com/m7kni/brewmdm-control-plane/issues/235) starts
  endpoint proof on one Ubuntu LTS host; it does not establish a distro support matrix.
- **Enforcement:** [policy enforcement](https://github.com/m7kni/brewmdm-linux-agent/issues/6)
  is separate and depends on a proven observation path. Local inventory, native
  packaging, and authenticated reporting do not imply that policy can change a host.
