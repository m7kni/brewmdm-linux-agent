# Observe Homebrew on Linux

`brewmdm observe` makes one local observation. On success, stdout carries a Homebrew inventory
snapshot as one JSON line. On failure, stderr says which evidence was unavailable and the command
exits non-zero without reporting an empty inventory. An empty snapshot means that the probes
succeeded and reported no installed packages. Neither result is a compliance decision.

The command reads only the default Linux Homebrew installation. It does not search `PATH` for
Homebrew or take an executable, prefix, package name or extra command from the caller. The host
must already have a working Homebrew runtime and readable local formula metadata. If Homebrew
cannot report a concrete version to the observing account, the observer reports it as unavailable.
The observer does not change Git's trust settings. Homebrew can try to bootstrap missing runtime
components on its own. The command is not a sandbox for Homebrew: run it against a prepared
installation in a read-only environment with no external network access. See the
[Linux reader](../Sources/BrewMDMLinuxAgent) for the probes and the typed collection interface.

## Execution boundary

Use a dedicated unprivileged account with only the read and traversal permissions needed for the
installation. The Homebrew executable, its configuration and the runtime it loads must be trusted
and not writable by that account. Do not run it as the Homebrew owner or as root. Use an execution
timeout that stops the child as well as the observer if Homebrew gets stuck.

Stdout is inventory, not a log message. Keep diagnostics on stderr. There is no listener,
credential, writable state directory or restart loop. The [packaged service](packages.md) runs
the same observer on request. It does not enrol or report.
