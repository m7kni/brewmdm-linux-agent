# Observe Homebrew on Linux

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

For a Homebrew 7 installation that uses the API, an administrator stages a read-only copy of
Homebrew's API cache for the observer. This is Homebrew's signed formula metadata, so the
observer can read it offline without the owner's home or any write access to the prefix.

Prepare it as the Homebrew owner, outside the observer, with network access. Point
[`HOMEBREW_CACHE`](https://docs.brew.sh/Manpage#environment) at a fresh staging directory on the
target architecture, run both inventory queries, then install only the resulting `api` directory:

```sh
brew=/home/linuxbrew/.linuxbrew/bin/brew
owner=$(stat -c %U /home/linuxbrew/.linuxbrew)
stage=$(mktemp -d)
sudo chown "$owner" "$stage"
as_owner() { sudo -u "$owner" -H env HOMEBREW_CACHE="$stage" HOMEBREW_NO_AUTO_UPDATE=1 "$brew" "$@"; }
(cd / && as_owner info --json=v2 --installed >/dev/null && as_owner outdated --json=v2 >/dev/null)
sudo rm -rf /var/cache/brewmdm/homebrew/api
sudo install -d -m 0755 /var/cache/brewmdm /var/cache/brewmdm/homebrew
sudo cp -R --preserve=timestamps "$stage/api" /var/cache/brewmdm/homebrew/api
sudo chmod -R u=rwX,go=rX /var/cache/brewmdm/homebrew/api
sudo rm -rf "$stage"
```

Keep the cache, its parent directories and resolved link targets under trusted administrator
control.

When `/var/cache/brewmdm/homebrew/api` exists, the observer points Homebrew at the staged cache.
It keeps auto-update off, and turns off Homebrew's Ruby load cache, which would otherwise need to
write inside the cache directory. Use Homebrew's normal API mode; do not set
`HOMEBREW_NO_INSTALL_FROM_API` or override the observer's cache settings in system or prefix
configuration. Without a staged cache, the observer retains its local-checkout mode. Outdated
status is relative to the staged metadata; refresh it outside the observer and between
observations. An incomplete cache may still cause Homebrew to attempt a download; keep the offline
and read-only execution boundary in place.
Hosted CI runs these commands and starts the packaged service against a fresh install from
Homebrew's official installer on Ubuntu 24.04 amd64.

## Execution boundary

Use a dedicated unprivileged account with only the read and traversal permissions needed for the
installation. The Homebrew executable, its configuration and the runtime it loads must be trusted
and not writable by that account. Do not run it as the Homebrew owner or as root. Use an execution
timeout that stops the child as well as the observer if Homebrew gets stuck.

Stdout is inventory, not a log message. Keep diagnostics on stderr. There is no listener,
credential, writable state directory or restart loop. The [packaged service](packages.md) runs
the same observer on request. It does not enrol or report.
