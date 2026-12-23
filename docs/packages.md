# Native Linux packages

The hosted Linux gate packages the release executable from the offline observation proof
on amd64 and arm64. It checks that installation and upgrade leave the executable unchanged
and that the CLI can start with its private Swift libraries, without a Swift toolchain.
Ubuntu 24.04, Ubuntu 26.04 and Fedora 44 are test venues, not a distribution support promise.
Fedora 46 is not covered: it rejects the unsigned RPMs that the lifecycle test builds.
CI does not publish its test packages.

On amd64 the gate also installs the Debian package on the hosted runner, beside a fresh Homebrew
from the official installer, and starts `brewmdm.service` under systemd. It fails if the unit's
private network did not apply. No other distribution or architecture is covered by that run.

The package provides `brewmdm observe`, an on-demand `brewmdm.service`, and a timer that
refreshes [Homebrew's metadata](observe.md#standard-homebrew-7-installs) as the Homebrew owner.
The first installation turns that timer on when Homebrew is present; an upgrade leaves it as the
administrator set it, and removal turns it off. The cached metadata in `/var/cache/brewmdm` stays
and can be deleted. Installation creates a dedicated system account but does not enable or start
the observation service. A resident
process would have nothing to do: this version has no enrolment, reporting, policy
execution, or self-update. The service has a start timeout, can read but not write the
Homebrew installation, and cannot access the network: it has a private network with loopback
only, and may open loopback sockets because the Swift runtime needs them to watch the commands it
runs. It discards inventory rather
than writing device data to the journal. Use the CLI as an unprivileged user if you need
the snapshot. See [observation prerequisites](observe.md) for the Homebrew trust boundary.

## Operate the service

After installing or upgrading the package, run `systemctl daemon-reload` as a system
administrator so systemd reads the unit from disk. If you maintain local overrides, use
`systemctl cat brewmdm.service` to see the packaged unit and the overrides before you start it.
An upgrade keeps the `brewmdm` service account and local overrides. The package does not
trigger an observation when it upgrades.

Run `systemctl start brewmdm.service` to request one observation. A successful start returns
and the unit becomes inactive. Inactive after a successful start is normal. If the start
fails, use `systemctl status brewmdm.service` and `journalctl -u brewmdm.service` to distinguish
unit startup errors from Homebrew errors. The packaged unit does not log the inventory.

If Homebrew is unavailable, check that the default prefix has a working local runtime and
that the `brewmdm` account can read and traverse the files it needs. A working Homebrew
command in your own shell does not show that it will work under the service. Do not run the
service as root or grant its account write access to Homebrew to make the check pass. The
package does not change Homebrew ownership or permissions.

Before uninstalling, let any in-flight observation finish or stop the unit with
`systemctl stop brewmdm.service`. After uninstalling, run `systemctl daemon-reload` so the
manager sees that the packaged unit is gone. Removal leaves the service account and
administrator-owned systemd overrides in place. Review those overrides before reinstalling
because they can apply to the new installation too.

Before publishing packages, the release pipeline needs versioned, signed artifacts and
update feeds, Swift runtime redistribution notices, and an explicit distro support policy.
Enrolment and reporting are separate from that release work.
