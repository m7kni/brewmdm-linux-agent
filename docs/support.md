---
description: Find out why a Linux device stopped reporting or still shows old packages.
kind: guide
reader: operator
---

# Check a Linux device that looks offline or out of date

Open the device in the console. Compare **Last seen** with the time of the last
inventory. A machine can contact the server without sending a new inventory.
A gap in the check-in history means the server has no record of activity for
that hour. It cannot tell you why.

On the machine, start with the local enrolment and the last two hours of reports.

```sh
sudo brewmdm status
systemctl list-timers --all brewmdm-report.timer
sudo journalctl --since '2 hours ago' -u brewmdm-report.service -u brewmdm-agent.service -u brewmdm-signer.service
```

Read past **This device is enrolled**. The command checks local files and asks
systemd about the last run. It can return zero with a warning. It never contacts
the server. A successful one-shot service usually shows as inactive. The report
timer should be active, with a next run due. The report service collects the
inventory, then the agent service sends it.

## Find the cause

| What you see locally | What to check or change | When reporting resumes |
| --- | --- | --- |
| Scheduled reporting is stopped | Check why the timer was stopped. If intended to run, use `sudo systemctl start brewmdm-report.timer`. Ask the administrator before unmasking a unit. | At the next scheduled run once the timer is active. |
| Secure request failed, or the server refused authentication | Check `timedatectl status` against a trusted clock. Restore time synchronisation. A wrong date can also make a certificate appear invalid. | Collect a fresh inventory after correcting the clock. |
| DNS lookup failed | Run `getent hosts mdm.example.com` with the server name from the enrolment. Check the resolver and network available to the service. | The agent retries a temporary network failure, then tries the next hourly report. |
| Connection or secure request failed on a network that requires a proxy | Check the HTTPS proxy and exclusions for `brewmdm-agent.service`. A shell setting alone does not configure systemd. A proxy can reject the connection before the agent sees an HTTP status. | After the service has the right network settings, retry the report. |
| TLS verification or secure request failed | Check the clock, server name, certificate chain and system trust store. Ask the network administrator whether a proxy reissues certificates. Keep verification on. | Once the chain is trusted, the next attempt can connect. |
| Server did not confirm the last report | Check whether the device is active in the console and whether the journal says authentication was refused. Check the clock before replacing an identity. | A retired device needs approval and a [new enrolment](enrol.md#start-again). |
| Report could not be stored | Check `df -h /var/lib/brewmdm-report /run` and `df -i /var/lib/brewmdm-report /run`. Free space or inodes without deleting the enrolment or report state. | The next collection can save a report. |
| A unit failed or was skipped | Check `systemctl status` for that unit. Look for a matching denial in `sudo ausearch -m AVC -ts recent` on SELinux or `sudo journalctl -k --since '2 hours ago'` on AppArmor. A skipped condition alone does not establish a denial. | Repair the affected file or service configuration with the administrator. Leave enforcement on and collect again. |
| A package transaction holds a lock | Let the transaction finish. Keep the lock files in place. See [Check patch status](#check-patch-status). | Inventory runs independently. Recheck package versions after the transaction. |
| Machine ID is missing or changed | Check `/etc/machine-id` and whether the machine came from an enrolled image. See [Check a copied machine](#check-a-copied-machine). | Reporting stops until the original machine recovers its ID. Enrol a copy separately. |
| None of the original network addresses are visible | Check whether the laptop is undocked, an adapter was replaced or its address changed. | Reporting continues. The warning clears when an original address returns. |

The console keeps the last accepted inventory while a report is missing. The
journal may give the same secure request warning for a certificate failure and
a proxy refusal. Check both before changing the enrolment.

## Confirm recovery

After the cause is fixed, wait for the next hourly report or collect a fresh one.

```sh
sudo systemctl start brewmdm-report.service
sudo journalctl --since '5 minutes ago' -u brewmdm-report.service -u brewmdm-agent.service
```

Wait for the agent service to finish and check the new inventory time and
versions in the console. Starting the agent service alone reuses the last
observation. If collection fails, check the [Homebrew installation and metadata
refresh](packages.md#operate-the-service). Share the package version, times and
relevant error lines with support. Keep tokens, proxy credentials, device keys
and state files private.

## Check patch status

On Ubuntu 24.04, run [`brewmdm updates`](packages.md#check-for-ubuntu-security-updates)
as an ordinary user. It reads the existing APT indexes and installed package
state, even while another process holds the dpkg locks. Only a complete scan
can report zero candidates. Check the clock and the normal APT refresh if the
indexes are stale. The command sends no patch report and installs nothing.
On Fedora, use the distribution's update tools. A Homebrew formula with the
same name as a system package has its own version and update history.

## Check a copied machine

Make images before the first enrolment attempt. Enrol each copy separately.
New enrolments keep a local fingerprint of the machine ID and any permanent,
hardware-backed network addresses available at enrolment. A missing or
changed machine ID stops reporting. The fingerprint stays on the machine.

Undocking a laptop, setting an address or adding an interface to a bond can
hide the last original address. The agent warns in `brewmdm status` and the
service journal and keeps reporting. A network change alone needs no new
enrolment.

An older enrolment without a fingerprint continues to report with a warning.
A copy with the same machine ID can still report as the original.
If a machine was copied after enrolment, stop reporting on the copy even if
status looks healthy. Follow [Start again](enrol.md#start-again) on the copy
only. Leave the original device active. Confirm two separate records and a
fresh report for each.
