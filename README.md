# BrewMDM Linux agent

The Linux agent provides `brewmdm observe`, a one-shot command that prints a local
Homebrew inventory snapshot. The [Swift package manifest](Package.swift) builds it over
the locked dependency graph. [Native packages](docs/packages.md) install the command and
an on-demand systemd service.

## What observation means

The [headless CLI](docs/observe.md) uses fixed, read-only probes of the local Homebrew
installation. The inventory source is the
[version 2 JSON for installed packages from `brew info`](https://docs.brew.sh/Manpage#info-abv-options-formulacask-),
not an operating-system package database or a remote catalogue. The shared agent core
projects that output into inventory content; protocol owns the normalised wire contract.
The parser in the shared dependency is not a Linux collector in this repository.

The initial target is Homebrew under its [standard Linux prefix](https://docs.brew.sh/Homebrew-on-Linux).
An unavailable observation is not an empty inventory or a compliance pass. Apple-only
facts do not apply on Linux. Observation does not install or update packages, apply
policy, or take commands from callers. It does not require a local socket, companion
app, GUI, or self-update channel.

Native CI proves offline observation on amd64 and arm64 with synthetic Homebrew. See the
[dependency pinning contract](docs/dependency-pinning.md) for how protocol and core move together.

## What still needs to land

- **Enrol and report:** [authenticated reporting](https://github.com/m7kni/brewmdm-linux-agent/issues/61)
  is separate from packaging. Reporting still needs Linux identity and platform-keyed facts
  in the pinned protocol and control-plane support for Linux enrolment. The
  [Linux programme](https://github.com/m7kni/brewmdm-control-plane/issues/235) starts
  endpoint proof on one Ubuntu LTS host; it does not establish a distro support matrix.
- **Enforcement:** [policy enforcement](https://github.com/m7kni/brewmdm-linux-agent/issues/6)
  is separate and depends on a proven observation path. Local inventory, native
  packaging, and authenticated reporting do not imply that policy can change a host.
