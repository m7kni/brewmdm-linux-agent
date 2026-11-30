# Observe Homebrew on Linux

`brewmdm observe` makes one local observation. On success, stdout carries a Homebrew inventory
snapshot as one JSON line. On failure, stderr says which evidence was unavailable and the command
exits non-zero without reporting an empty inventory. An empty snapshot means that the probes
succeeded and reported no installed packages. Neither result is a compliance decision.

The command reads only the default Linux Homebrew installation. It does not search `PATH` for
Homebrew or take an executable, prefix, package name or extra command from the caller. The host
must already have a working Homebrew runtime and readable local formula metadata. If Homebrew
cannot report a concrete version to the service account, the observer reports it as unavailable.
The observer does not change Git's trust settings. Homebrew can try to bootstrap missing runtime
components on its own; run against a prepared installation and keep the service sandbox in place
so the probe cannot install anything. See the [Linux reader](../Sources/BrewMDMLinuxAgent) for the
probes and the typed collection interface used by other Linux product code.

## Service contract for native packaging

Run the packaged binary as a one-shot job: `ExecStart=/usr/bin/brewmdm observe` and `Type=oneshot`.
Use a dedicated unprivileged account such as `brewmdm`, with no login, no supplementary groups and
no permissions to change Homebrew. Give it only the read and traversal permissions needed for the
installation. The Homebrew executable, its configuration and the runtime it loads must be trusted
by the operator and must not be writable by the service account. Do not run it as the Homebrew
owner or as root.

Set `NoNewPrivileges=yes`, an empty `CapabilityBoundingSet`, `ProtectSystem=strict`,
`ProtectHome=read-only` and `PrivateTmp=yes`. Do not hide all of `/home`: the default Linux Homebrew
prefix is there. Isolate the job from external networking with `PrivateNetwork=yes` and
`RestrictAddressFamilies=AF_UNIX`. The command does not need a listener, credential, writable state
directory or restart loop. Set an explicit start timeout (for example, `TimeoutStartSec=60s`) and
keep the default control-group kill mode so that a stuck Homebrew child stops with the job.

Inventory is local output, not a log message. Prefer `StandardOutput=null` for a health-only unit;
run the CLI with the same unprivileged, read-only and offline constraints to read the snapshot.
Keep the service diagnostics on stderr. Enrolment, periodic reporting, and the native package and
unit files are separate work.
