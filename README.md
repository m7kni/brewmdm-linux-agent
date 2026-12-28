# BrewMDM Linux agent - Homebrew inventory for Linux machines

[![CI](https://github.com/m7kni/brewmdm-linux-agent/actions/workflows/ci.yml/badge.svg)](https://github.com/m7kni/brewmdm-linux-agent/actions/workflows/ci.yml)
[![Swift 6.2](https://img.shields.io/badge/Swift-6.2-003f40?style=flat)](Package.swift)
[![Linux amd64 | arm64](https://img.shields.io/badge/Linux-amd64%20%7C%20arm64-003f40?style=flat)](docs/packages.md)
[![BrewMDM](https://img.shields.io/badge/BrewMDM-brewmdm.app-003f40?style=flat)](https://brewmdm.app)

The BrewMDM Linux agent collects Homebrew formula inventory on Linux. Run the read-only
`brewmdm observe` command locally or [enrol the machine](docs/enrol.md) to send inventory
reports to a self-hosted [BrewMDM control plane](https://github.com/m7kni/brewmdm-control-plane).
Pre-v1 Debian and RPM packages are available for amd64 and arm64.

![brewmdm observe data flow. brewmdm observe is an unprivileged Swift command. It runs fixed, read-only probes against the Linux Homebrew installation, which can use an optional staged API cache for offline metadata. The command uses the shared parser in brewmdm-agent-core and the v1 and v2 snapshot schemas in brewmdm-protocol, and the shared parser uses the same protocol package. It writes the inventory snapshot to standard output as one JSON line.](docs/assets/diagrams/observe-flow.svg)

## Status

| Capability | Status | Details |
| --- | --- | --- |
| Local Homebrew formula observation | Implemented | `brewmdm observe` (v1 default and `--format=v2`) via fixed read-only probes; see [Observe Homebrew on Linux](docs/observe.md) |
| Native packages and systemd service | Implemented | `.deb` and `.rpm` packaging with hardened `brewmdm.service` on amd64 and arm64; see [Native Linux packages](docs/packages.md) |
| Enrolment | Implemented | `brewmdm enrol` with an enrolment token; see [Enrol a Linux machine](docs/enrol.md) |
| Authenticated reporting | Implemented | An enrolled machine reports its inventory every hour; see [Reports](docs/enrol.md#reports) |
| Ubuntu security updates | Read-only | Open **Inventory** on an enrolled Ubuntu 24.04 device, or run [`brewmdm updates`](docs/packages.md#check-for-ubuntu-security-updates) as an ordinary user on Ubuntu 24.04 with the native package installed. |
| Formula version locks | Local preview | [Read the Linux dependencies and bottle availability](docs/enrol.md#read-a-formula-version-lock) with `brewmdm locks`. |
| Formula policy preview | Local preview | [Compare signed policy with recent inventory](docs/enrol.md#preview-a-signed-formula-policy) without changing packages. |
| Formula operations | Opt in | [Install, upgrade or remove a core formula](docs/packages.md#check-or-stop-formula-operations) through the isolated service account. |

## Usage

Download a Debian or RPM package from [GitHub releases](https://github.com/m7kni/brewmdm-linux-agent/releases).
Follow the [package guide](docs/packages.md#download-and-verify-a-package) to verify the download,
install the agent and check the service. You can run the observation commands below as an ordinary user
before setting up enrolment.

```sh
# List formulae, installed versions and Linux bottle availability from the local catalogue
brewmdm formulae
brewmdm formulae --outdated

# Emit a v1 Homebrew formula inventory snapshot (one JSON line on stdout)
brewmdm observe

# Emit the control-plane v2 wire format (includes local outdated-package checks)
brewmdm observe --format=v2
```

When installed from a native package, trigger an isolated oneshot observation through systemd:

```sh
sudo systemctl start brewmdm.service
systemctl show brewmdm.service -p Result -p ActiveState
```

Expect `Result=success` and `ActiveState=inactive` after the one-shot service finishes.
The service discards its output. [Enrolment](docs/enrol.md) starts a separate inventory report.

To run the local verification gates from a checkout (see [dependency pinning](docs/dependency-pinning.md)
for the required core and protocol checkouts):

```sh
just check-fast
just swift-check /path/to/brewmdm-agent-core /path/to/brewmdm-protocol
```

## What observation means

The [headless CLI](docs/observe.md) uses fixed, read-only probes of the local Homebrew
installation. The inventory source is the
[version 2 JSON for installed packages from `brew info`](https://docs.brew.sh/Manpage#info-abv-options-formulacask-),
not an operating-system package database or a remote catalogue. The shared agent core
projects that output into inventory content; protocol owns the normalised wire contract.
The parser in the shared dependency is not a Linux collector in this repository.

The initial target is Homebrew under its [standard Linux prefix](https://docs.brew.sh/Homebrew-on-Linux).
An unavailable observation is not an empty inventory or a compliance pass. Apple-only
facts do not apply on Linux, and the Linux observer reports formulae only. Observation does not
install or update packages, apply policy, or take commands from callers. It does not require a
local socket, companion app, GUI, or self-update channel.

Native CI proves offline observation on amd64 and arm64 with synthetic Homebrew. See the
[dependency pinning contract](docs/dependency-pinning.md) for how protocol and core move together.

## What still needs to land

- **Distribution support:** the [package checks](docs/packages.md) cover specific test environments.
  There is no distribution support policy yet.

## About BrewMDM

[BrewMDM](https://brewmdm.app/) is an open-source, self-hosted MDM for Mac, iPhone and iPad with Homebrew management built in. It is pre-release. See [what is built and what is planned](https://brewmdm.app/features/) and the [other BrewMDM repositories](https://github.com/brewmdm).

## Documentation

- [Observe Homebrew on Linux](docs/observe.md) - execution boundary, Homebrew 7 staged API cache, and failure semantics
- [Enrol a Linux machine](docs/enrol.md) - tokens, what enrolment stores, and how to start again
- [Check a Linux device](docs/support.md) - offline devices, stale reports and copied images
- [Native Linux packages](docs/packages.md) - `.deb` and `.rpm` packaging, systemd unit hardening, and service lifecycle
- [Authorised Ubuntu 24.04 security updates (design)](docs/ubuntu-security-updates.md) - approved design for server-signed, reviewed Ubuntu security updates through a separate root package-manager job
- [Dependency pinning](docs/dependency-pinning.md) - immutable lockstep contract across protocol, agent core, and this agent
- [Contributing](CONTRIBUTING.md) - contributor workflow and pull request checks
