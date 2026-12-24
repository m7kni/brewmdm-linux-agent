# Observe Homebrew on Linux

Run `brewmdm formulae` as an ordinary user to see the installed versions of each
tap-qualified formula. Use `brewmdm formulae --outdated` to show only formulae that
Homebrew reports as outdated. A pin is listed separately from the update state.

The available version comes from the outdated result when present, otherwise from the
catalogue's stable version. A stable version can omit a formula revision, so comparing
the two version strings by hand can give the wrong answer.

The bottle column names the prebuilt package for this Linux architecture, or `all`
for a universal bottle. `none` means the catalogue lists no matching bottle.
`unknown` means there is no usable catalogue entry. Neither status authorises a
source build. These commands read the same evidence as the v2 report and make no changes.

`brewmdm observe` makes one local observation. On success, stdout carries a Homebrew inventory
snapshot as one JSON line. On failure, stderr says which evidence was unavailable and the command
exits non-zero without reporting an empty inventory. An empty snapshot means that the probes
succeeded and reported no installed packages. Neither result is a compliance decision.

The default output remains v1 for existing consumers and the packaged service.
Use `brewmdm observe --format=v2` to capture a snapshot in the control plane's inventory wire
format. This also reads local outdated-package facts and checks that they match the installed
inventory. If that evidence is unavailable, the command fails without emitting a snapshot.
The v2 command still writes only to stdout. Redirect it to a private file if you need to keep it;
it does not spool snapshots on disk or send them. Do not treat the snapshot as enrolment proof:
identity and Homebrew prefix come from the device's enrolled session, not its inventory.

The command reads only the default Linux Homebrew installation. It does not search `PATH` for
Homebrew or take an executable, prefix, package name or extra command from the caller. The host
must already have a working Homebrew runtime and readable local formula metadata. If Homebrew
cannot report a concrete version to the observing account, the observer reports it as unavailable.
The observer does not change Git's trust settings. Homebrew can try to bootstrap missing runtime
components on its own. The command is not a sandbox for Homebrew: run it against a prepared
installation in a read-only environment with no external network access. See the
[Linux reader](../Sources/BrewMDMLinuxAgent) for the probes and the typed collection interface.

## Third-party formulae on Homebrew 7

The observer runs separately from the Homebrew owner. Homebrew can leave an
untrusted tap out of both JSON queries while still listing its installed kegs.
The observer then refuses the incomplete inventory. Check `brew list --formula`
and the owner's `brew trust` output if an inventory stops after a tap install.

Only after reviewing the formula and its source, an administrator can add a
separate Homebrew grant for observation. This lets Homebrew load the formula's
Ruby code as the observing account. Use a root-owned `/etc/brewmdm/homebrew/trust.json`
with the following content, replacing the example with the exact formula name.

```json
{"trustedformulae":["sample/tools/tree"]}
```

Keep both directories under `/etc` owned by root with mode `0755` and the file
readable with mode `0644`. Links and group or world writable paths are ignored.
Do not copy a user's entire trust store. Remove the entry to revoke the grant.
Run `sudo -u brewmdm brewmdm formulae` to check the result. This file grants
no authority to install packages or to attach catalogue details to a report.

## Standard Homebrew 7 installs

The observer uses Homebrew's [installed JSON inventory](https://docs.brew.sh/Querying-Brew).
On a standard Homebrew 7 install, that query can try to populate the API cache and take a
lock inside the prefix. If the observing account has no usable metadata, the query can fail
even when the account can list the installed formulae and their versions. Changing the cache
location alone does not supply the missing metadata or rule out a download lock.

The version list and install receipts are not a substitute for the JSON inventory. They do
not tell the observer whether a newer version is available. An unlinked keg does not tell it
whether the formula is keg-only. Both facts are required by the inventory format; v2 also
requires Homebrew's separate outdated evidence. Even when the installed and outdated queries
agree, Homebrew may have fallen back to the installed keg recipe or found a namesake in another
tap. For both formats, the Linux observer reports formulae only. It reads the tap from every
installed keg's receipt in the default Cellar and checks that the same tap-qualified name
resolves through Homebrew's local catalogue with matching inventory facts. Missing receipts or
conflicting evidence yield no snapshot.

The local v2 snapshot includes catalogue details from that same lookup for installed formulae
with a stable version and a supported policy identity. If the optional catalogue exceeds
the report limits, the agent still reports the verified installed and outdated facts.
The [enrolled daemon](enrol.md#report-formula-availability) limits uploaded catalogue
details to verified policy terms. Local results alone say nothing about permission to install.

A Homebrew 7 installation that uses the API needs Homebrew's signed formula metadata. The
[native package](packages.md) keeps a copy for the observer, so that the observer can read it
offline without the owner's home or any write access to the prefix.

The `brewmdm-refresh@` timer, instantiated with the name of the account that owns the Homebrew
prefix, runs twice a day. Its service runs as that account, never as root, and is separate from the observer.
It asks Homebrew for the installed and outdated JSON with an empty
[`HOMEBREW_CACHE`](https://docs.brew.sh/Manpage#environment), which downloads current metadata
without updating Homebrew or any package. If the lookup files are missing, as they
can be on an empty installation, it runs a local formula name search so Homebrew
builds them before the observer needs them. It then switches
`/var/cache/brewmdm/homebrew/api` to the result. If the download fails, the previous metadata
stays. It needs network access to Homebrew's API, directly or through the settings in Homebrew's
[environment files](https://docs.brew.sh/Manpage#environment).

The first installation of the package turns the timer on and fetches the metadata, when Homebrew
is already there. If Homebrew was installed afterwards, or its owner changes, turn it on:

```sh
owner=$(stat -c %U /home/linuxbrew/.linuxbrew)
sudo systemctl enable --now "brewmdm-refresh@$owner.timer"
sudo systemctl start "brewmdm-refresh@$owner.service"
```

When the metadata is more than seven days old, the observer exits with
`unavailable: staged Homebrew metadata is more than seven days old` and reports no inventory,
because formulae with newer releases could otherwise be reported as current. Seven days is
Homebrew's own default limit for this metadata. Check the refresh with
`systemctl status "brewmdm-refresh@$owner.service"`.

If the staged metadata is dated in the future, the observer also refuses to report.
Check `timedatectl status`, correct the clock and refresh the metadata. This can happen
after a clock correction moves the machine back in time.

When `/var/cache/brewmdm/homebrew/api` exists, the observer points Homebrew at it. It keeps
auto-update off, and turns off Homebrew's Ruby load cache, which would otherwise need to write
inside the cache directory. Use Homebrew's normal API mode; do not set
`HOMEBREW_NO_INSTALL_FROM_API` or override the observer's cache settings in system or prefix
configuration. Without a cache, the observer retains its local-checkout mode. Outdated status is
relative to the cached metadata. Third-party taps are read from their local checkouts, which the
refresh does not update. Hosted CI runs the refresh and the packaged service against a fresh
install from Homebrew's official installer on Ubuntu 24.04, amd64 and arm64.

## Execution boundary

Use a dedicated unprivileged account with only the read and traversal permissions needed for the
installation. The Homebrew executable, its configuration and the runtime it loads must be trusted
and not writable by that account. Do not run it as the Homebrew owner or as root. Use an execution
timeout that stops the child as well as the observer if Homebrew gets stuck.

Stdout is inventory, not a log message. Keep diagnostics on stderr. There is no listener,
credential, writable state directory or restart loop. The [packaged service](packages.md) runs
the same observer on request. On an enrolled machine another service runs it for the
[reports](enrol.md#reports).
