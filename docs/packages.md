# Native Linux packages

The hosted Linux gate packages the release executable from the offline observation proof
on amd64 and arm64. It checks that installation and upgrade leave the executable unchanged
and that the CLI can start with its private Swift libraries, without a Swift toolchain.
Ubuntu 24.04, Ubuntu 26.04 and Fedora 44 are test venues, not a distribution support promise.
Fedora 46 is not covered: it rejects the unsigned RPMs that the lifecycle test builds.
CI does not publish its test packages.

The package provides `brewmdm observe` and an on-demand `brewmdm.service`. Installation
creates a dedicated system account but does not enable or start the service. A resident
process would have nothing to do: this version has no enrolment, reporting, policy
execution, or self-update. The service has a start timeout, can read but not write the
Homebrew installation, and cannot access the network. It discards inventory rather
than writing device data to the journal. Use the CLI as an unprivileged user if you need
the snapshot. See [observation prerequisites](observe.md) for the Homebrew trust boundary.

On a systemd host with a prepared Homebrew installation, run `systemctl daemon-reload`
after installing or upgrading the package, then `systemctl start brewmdm.service` to
request one observation. A successful run exits rather than staying active. The journal
carries errors. The package does not change Homebrew ownership or permissions. Removal
leaves the service account and any administrator-owned systemd overrides in place.

Before publishing packages, the release pipeline needs versioned, signed artifacts and
update feeds, Swift runtime redistribution notices, and an explicit distro support policy.
Enrolment and reporting are separate from that release work.
