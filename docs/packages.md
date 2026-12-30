---
description: Download, verify, install, upgrade and remove the Linux agent on Ubuntu or Fedora.
kind: guide
reader: operator
---

# Native Linux packages

[GitHub releases](https://github.com/m7kni/brewmdm-linux-agent/releases) carry Debian
and RPM packages for amd64 and arm64. The packages include the Swift libraries they need.
The release checks run on Ubuntu 24.04, Ubuntu 26.04 and Fedora 44. Other distributions
may require different dependencies or package signatures. There is no package repository.

On amd64 and arm64 the gate also installs the Debian package on the hosted Ubuntu 24.04 runner,
beside a fresh Homebrew from the official installer, and starts `brewmdm.service` under systemd. It
fails if the unit's private network did not apply. No other distribution is covered by that run.

The package provides `brewmdm observe`, an on-demand `brewmdm.service`, and a timer that
refreshes [Homebrew's metadata](observe.md#standard-homebrew-7-installs) as the Homebrew owner.
The first installation turns that timer on if the prefix belongs to a known, non-root account.
An upgrade leaves the refresh timer as the administrator set it and removal turns it off.
The cached metadata in `/var/cache/brewmdm` stays
and can be deleted. Installation creates a dedicated system account but does not enable or start
the observation service. It does start the timer for [reports](enrol.md#reports), which does nothing until
the machine is enrolled. The signer stays running after enrolment. The reporting services
exit after each run. This version has no policy execution or self-update.
The service has a start timeout, can read but not write the
Homebrew installation, and cannot access the network: it has a private network with loopback
only, and may open loopback sockets because the Swift runtime needs them to watch the commands it
runs. It discards inventory rather
than writing device data to the journal. Use the CLI as an unprivileged user if you need
the snapshot. See [observation prerequisites](observe.md) for the Homebrew trust boundary.

## Download and verify a package

Use a machine with systemd as PID 1. Check the [signer requirements](#the-device-key-signer)
before enrolment. A container can test a package upgrade but cannot run the enrolled agent.

The first release, `v0.1.0`, has source archives only. Its build did not include
third-party notices. Choose a later release with all four packages and `SHA256SUMS`. Use a recent
[GitHub CLI](https://cli.github.com/) with `gh attestation verify`. Run the following
in Bash as an ordinary user. Replace `v0.1.1` with your chosen tag. Start in a fresh directory
so an old download cannot pass for the file you just requested.

```bash
set -e
repo=m7kni/brewmdm-linux-agent
tag=v0.1.1
version=${tag#v}
. /etc/os-release
case "$ID" in
  ubuntu) file="brewmdm_${version}_$(dpkg --print-architecture).deb" ;;
  fedora) file="brewmdm-${version}-1.$(uname -m).rpm" ;;
  *) echo "Choose an Ubuntu or Fedora host." >&2; exit 1 ;;
esac
gh release download "$tag" --repo "$repo" --pattern "$file" --pattern SHA256SUMS
sha256sum --check --ignore-missing SHA256SUMS
gh attestation verify "$file" --repo "$repo" --signer-workflow "$repo/.github/workflows/ci.yml"
```

Check that the checksum output names your package and says `OK`. GitHub must verify that
the package came from this repository’s CI workflow. Stop if either check fails.
Releases after `v0.1.1` also include a signed bundle covering all four packages.
To check that copy, run the following in the same directory.

```bash
gh release download "$tag" --repo "$repo" --pattern provenance.json
gh attestation verify "$file" --repo "$repo" --signer-workflow "$repo/.github/workflows/ci.yml" --bundle provenance.json
```

The attestation does not replace a distribution package signature. In particular,
use the RPM only where local policy permits an unsigned RPM. Keep signature checks enabled.

## Where to find the licences

Both packages install `/usr/share/doc/brewmdm/THIRD-PARTY-NOTICES`. On Ubuntu,
`/usr/share/doc/brewmdm/copyright` contains the same text. Minimised images may keep
only the copyright file. The file lists versions,
licences and full terms for the agent, its Swift dependencies and the Swift libraries
it ships. For libraries supplied by your distribution, the versions describe the build
environment. Your machine may have newer versions.

## Install the verified package

On Ubuntu, enable the Universe repository before installing the agent. It supplies
`libarchive-tools`. The formula worker uses its `bsdtar` command to extract bottles
with UTF-8 filenames, even on a host without the US English locale.

Use the same directory and shell. On Ubuntu 24.04 or 26.04, run

```bash
sudo apt install "./$file"
dpkg-query -W brewmdm
```

On Fedora 44, run

```bash
sudo dnf install "./$file"
rpm -q brewmdm
```

Run `brewmdm version` as an ordinary user. It prints the installed release, the full
source commit and the location of the notices. It works offline and before enrolment.

On a first installation, `sudo brewmdm status` reports that the device is not
enrolled and exits with status 1. Check that `systemctl is-active brewmdm-report.timer`
prints `active`. Set up [Homebrew observation](observe.md) before you
[enrol and check the first report](enrol.md). Installing the package does not install Homebrew.

## Upgrade an enrolled machine

[Download and verify](#download-and-verify-a-package) a newer tag in a new directory.
Keep the existing enrolment. Run the command for your distribution, then check the installed
version and the next report on the same device in the console.

```bash
case "$ID" in
  ubuntu) sudo apt install "./$file" && dpkg-query -W brewmdm ;;
  fedora) sudo dnf upgrade "./$file" && rpm -q brewmdm ;;
esac
brewmdm version
sudo brewmdm status
```

Upgrading asks systemd to start the report timer even if you previously stopped it.
A masked timer stays masked. If installation warns that systemd could not reload
the units, restart the signer or start the timer, check the journal and repeat the
command in the warning. Check the timer with `systemctl is-active brewmdm-report.timer`.

The package keeps the device binding, its key, the server settings and
the prepared report. If an upgrade replaces the sender during an upload, the new
sender can retry the same observation. The server recognises a repeat.

If an upgrade stops, keep the enrolment in place. Free space or restore write access
to `/usr` before retrying. On Ubuntu, if `dpkg-query -W -f='${Status}' brewmdm` says
`install ok unpacked`, run `sudo dpkg --configure brewmdm`. Otherwise retry the
verified installer with the package manager. Check `brewmdm version` and
`sudo brewmdm status`, then check the next report in the console.

A downgrade replaces the programs and keeps the state. An older release may be
unable to read newer state. Restore the newer release if that happens.

## Check or stop formula operations

An upgrade leaves inventory reporting in place. Enable operations only after
the control plane supports the Linux formula reader. The agent needs a
verified enrolment, a [policy trust bootstrap](enrol.md#preview-a-signed-formula-policy)
and a working Homebrew installation at `/home/linuxbrew/.linuxbrew` owned
by `brewmdm-formula`. Use a dedicated prefix. Keep personal installations
in reporting mode. Only root or the worker may own parent directories.
The prefix and its parents must have no group or other write access.

For a new enrolment, create an empty marker as root before enrolling.
Only root may write the marker or the settings directory. The service account
must be able to read both the marker and the bootstrap.

```sh
sudo install -d -m 0755 /etc/brewmdm
sudo install -m 0644 /dev/null /etc/brewmdm/enable-formula-operations
```

[Enrol the machine](enrol.md). Only the original enrolment session can request
the candidate at `/var/lib/brewmdm/policy-bootstrap.candidate`. The daemon
cannot install this file as trusted. Obtain the expected SHA-256 of the issued
bootstrap over an independent, authenticated channel from the server operator.
Check a private, root-owned copy against that digest and install that same copy
as `/etc/brewmdm/policy-bootstrap.json` with mode `0644` only if it matches.
Never trust a digest supplied by the device alongside the candidate.

If a candidate is missing, inventory reporting continues. For an existing
enrolment with an independently provisioned bootstrap, creating the marker
is enough. Otherwise keep reporting until the original bootstrap is available
or the operator arranges a new enrolment.

```sh
sudo brewmdm status --formula-operations
sudo systemctl start brewmdm-report.service
```

Status shows local permission. Each report checks the enrolment, journal and
isolated services before advertising the reader. The server can then offer
an install, upgrade or removal of one core formula. The agent checks the
signed policy, the lease and fresh independent inventory before handing work
to the unprivileged worker. Installation and upgrade require a matching Linux
bottle and no additional dependencies. Casks, assigned version locks and
unsupported plans are refused. An operation never applies an advisory lock.

To stop new work, create the stop file as root. It takes precedence over
the enable marker. Leave reporting and both formula services available so
the agent can check the result of a change that already started.

```sh
sudo touch /etc/brewmdm/disable-formula-operations
sudo brewmdm status --formula-operations
```

Remove the stop file to allow requests at the next report. The agent still needs signed
policy, the packaged services and a prefix owned by `brewmdm-formula`. A personal
`brewmdm observe` can run without the service lock. If it warns about an overlapping
change, repeat the observation after the change finishes.

## Check for Ubuntu security updates

On Ubuntu 24.04, run the packaged command as an ordinary user. No enrolment or Homebrew
installation is needed.

```sh
brewmdm updates
brewmdm updates --json
brewmdm updates --help
```

The command compares the installed Debian packages with APT's candidates using Debian version
ordering and the machine's preferences. It includes a newer candidate only when the exact binary
appears in the signed Ubuntu security pocket for this release. General updates, third-party
repositories and extended support alone do not count. A package such as `jq` here is a Debian
package, independent of any formula with the same name.

The Debian package uses the system Python and `python3-apt`, APT, `gpgv` and `ubuntu-keyring`.
The command verifies the cached release and package lists without refreshing them. A security
index expires at its signed expiry or after 48 hours from publication, whichever comes first.
If it is stale, check the host's normal APT refresh and clock before trying again.

| Exit | Meaning |
| --- | --- |
| 0 | Complete scan with no applicable updates, or help requested |
| 10 | Complete scan with updates, including held or blocked packages |
| 1 | Assessment failed, for example because an index is missing or untrusted |
| 2 | Incorrect arguments |
| 3 | Stale security index |
| 4 | Unsupported operating system |

Only a complete scan contains an `updates` list. The JSON includes `localPreview: true` and may
change. Eligibility describes the candidate and local package state. The command neither simulates
an installation nor changes packages, and it sends nothing to the server.

### Read a report in the console

Open the enrolled device and choose **Inventory**. **Ubuntu security updates** lists
the Debian package name and architecture, installed version, security candidate and
eligibility. A held or blocked package can still have a security update. Check the
observation time separately from the Homebrew inventory time.

Only a fresh, complete scan with an empty list means no updates. A report from an
older agent has no assessment. If the assessment is unavailable, check the journal
for `brewmdm-ubuntu-updates.service`. A result becomes stale when the signed index
expires or the observation is more than two hours old. A report with more than
1,024 candidates is unavailable. The agent never sends a partial list.

This reporting path covers Ubuntu 24.04 on amd64 and arm64. Other releases and RPM
packages keep their existing inventory reports. No report refreshes APT, installs
an update or authorises an installation.

## The device key signer

The package installs `brewmdm-signer.service`. It starts with the agent service when you
[enrol the device](enrol.md). When it runs:

- It runs as root, holds the device's private key and signs for the daemon. It does nothing else: it
  has no capabilities or network access and cannot start another program or call another service.
- It keeps the key in `/var/lib/brewmdm-identity`, which only root can read. Removing the package
  leaves that directory in place. Its memory is never written to a crash dump.
- A machine image or a backup that contains that directory contains the key, so every machine made
  from it has the same identity. Make images before the signer first starts, and protect backups as you
  would protect the key.
- It answers only the daemon's own service, and signs only the records that the protocol lists for it.
- It never repairs or replaces damaged key files. That would change the device's identity.
- It needs Linux 6.5 or later with Landlock, control groups v2, and a state directory on ext4, XFS or
  btrfs. It does not run in a container.

If it is not ready, `journalctl -u brewmdm-signer.service` gives the reason. After correcting the cause,
restart the signer and then the daemon. An upgrade restarts a running signer by itself.

A restart does not help when the journal says that the key state is incomplete or damaged, or that the
key could not be stored. The first start may have been interrupted between its two files. On a device
that has never enrolled, stop the signer, delete the contents of `/var/lib/brewmdm-identity` and start
it again: it then makes a new key. On an enrolled device that deletes its identity, so first put back
the original files, with their owner and mode, if you have them. If you do not,
[start again](enrol.md#start-again).

## How CI checks enrolment

The hosted Ubuntu 24.04 run starts the packaged signer under systemd, with a client in the
daemon's place. It then enrols the packaged agent with a stand-in server and checks its first report, a report that
fails offline, and the report after the server is back.

Last, it enrols the packaged agent with a real control plane: a published image, pinned by digest, with
its own database and a stand-in identity provider. A browser signs in to the console and makes the
token. The console must then show one device with its packages and the time of the observation, before
and after a report that fails offline. `Packaging/ci/joined/compose.yaml` holds the default image pins.

If a control plane build has expired, choose **Actions → CI → Run workflow** and set
`control_plane_image` to the full public image name followed by `@sha256:` and its
64 lowercase hexadecimal digits. Both architectures must be able to pull that digest,
and the image must accept Linux device facts v5. A tag alone is refused. Leave the
field empty to use the checked-in pin. The override applies to this manual run only.
Update the pin for subsequent push and pull request runs.

Pull requests and pushes to `main` check Ubuntu security update reports on both
architectures. Before enrolment, the test installs the release version of the `jq`
Debian package on each disposable Ubuntu 24.04 runner. It compares the newer security
candidate from APT with the inventory response and the visible console before and
after reconnecting. The installed package database must stay unchanged throughout
both reports.

## Operate the service

Installing or upgrading the package makes systemd read its units again. If you maintain local overrides, use
`systemctl cat brewmdm.service` to see the packaged unit and the overrides before you start it.
An upgrade keeps the `brewmdm` service account and local overrides. The package does not
trigger an observation when it upgrades.

Run `sudo systemctl start brewmdm.service` to request one observation. A successful start returns
and the unit becomes inactive. Inactive after a successful start is normal. If the start
fails, use `systemctl status brewmdm.service` and `journalctl -u brewmdm.service` to distinguish
unit startup errors from Homebrew errors. The packaged unit does not log the inventory.

If Homebrew is unavailable, check that the default prefix has a working local runtime and
that the `brewmdm` account can read and traverse the files it needs. A working Homebrew
command in your own shell does not show that it will work under the service. Do not run the
service as root or grant its account write access to Homebrew to make the check pass. The
package does not change Homebrew ownership or permissions.

## Remove the package

To take a machine out of management, retire the device in the console first.
Let any observation finish or run `sudo systemctl stop brewmdm.service`.
On Ubuntu choose **one** of `sudo apt remove brewmdm` or `sudo apt purge brewmdm`.
Running purge after removal can report that it cannot locate the package because the
package has no registered configuration files. On Fedora run `sudo dnf remove brewmdm`.
Then run `sudo systemctl daemon-reload` so the manager sees that the units are gone.

Removal deletes the commands, private runtime, notices, service units and timers.
It leaves the service account, local systemd overrides, cached Homebrew metadata,
server settings and [enrolment files](enrol.md#what-it-stores) in place. The device
key and any prepared report stay on disk. The last observation in `/run` can remain
until reboot. Ubuntu’s purge also leaves these generated files. RPM has no separate
purge step. Protect the device key and stored reports. A reinstall can reuse the identity and resume reporting, and the old
overrides still apply. To provision a new identity, follow [Start again](enrol.md#start-again).
