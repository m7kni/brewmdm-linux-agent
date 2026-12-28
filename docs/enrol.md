# Enrol a Linux machine

Enrolment gives a machine an identity on a BrewMDM server. An enrolled machine then
[reports its Homebrew inventory](#reports).

You need the [native package](packages.md#download-and-verify-a-package), root on the machine,
a server that supports Linux enrolment, and a Linux enrolment token from its console.
Keep the token file readable only by its owner and check the machine's clock and certificate
trust before you start. Test [observation](packages.md#operate-the-service) separately.
A machine can enrol successfully even if Homebrew is missing and the first report fails.

```sh
sudo brewmdm enrol --server https://mdm.example.com --token-file token.txt
sudo brewmdm status
```

- Write the address as `https://` and the host name in lower case, with nothing after it. Add a port only
  if it is not 443. The machine must trust the server's certificate.
- The token comes from a file or standard input. It cannot be an argument, because other accounts on the
  machine can read those. Delete the file afterwards.
- The device takes the machine's host name unless you give `--name`.
- The command waits while the agent service enrols. If the server does not answer, the service tries again
  for several minutes, so do not restart the machine during that time.
- Only one enrolment runs at a time. A second command is refused and changes nothing.

If the command says the server ended the enrolment, compare the machine's UTC time
with the server's before resetting anything. Even a small delay can make the server's
challenge look as though it came from the future. Check `timedatectl status` and
restore clock synchronisation. If the server consumed the token, use a fresh one.

`brewmdm status` checks that the stored enrolment belongs to this device's key and to the server in the
settings, and that the [key files](packages.md#the-device-key-signer) are in place with the right owner,
mode and size. It starts no service and never reads the private key. A successful check means the local
enrolment is intact. Only the signer can check the private key's contents. Check the console to see
whether the device is still active.

The command checks the local machine fingerprint and the report timer. It also shows a known agent
failure or a failed observation that prevented the agent from running. For recovery steps, see
[Check a Linux device](support.md).
A report failure leaves the local enrolment in place. If enrolment succeeded but the first report
could not be queued, check `systemctl status brewmdm-report.timer` and request a report below.
Keep the existing enrolment.

## Reports

A device reports as soon as it is enrolled and then once an hour, at a minute of its own.
On Ubuntu 24.04, `brewmdm-ubuntu-updates.service` runs first as the unprivileged
`brewmdm` account without network access. It checks cached APT indexes for
[security updates](packages.md#check-for-ubuntu-security-updates). If the check
fails, inventory reporting continues. The daemon sends the assessment with device
facts. A server that rejects the new format can still receive the original facts.

`brewmdm-report.timer` starts the two reporting steps in separate services:

1. `brewmdm-report.service` makes the [observation](observe.md) as the `brewmdm` account. It runs Homebrew
   and has no network. It leaves the result in `/run/brewmdm-report`, which only root and the `brewmdm`
   group can read.
2. `brewmdm-agent.service` checks the observation, proves the device's identity and sends it. It then sends
   the machine's distribution, version, kernel release, architecture, physical memory and root filesystem
   capacity. It runs no Homebrew.

In the console, **Free storage** is the space on the root filesystem available to an unprivileged
account. A separate Homebrew mount can have a different amount of space. An unreadable measurement
stays unreported. A zero means the filesystem has no space available to that account.

When the server does not answer, the agent repeats the same observation a few times, waiting longer each
time. The server stores a repeated observation once. If no attempt succeeds, the next hour's observation
takes its place, so a machine that was offline catches up with one current report.

Every start of `brewmdm-agent.service` on an enrolled device sends the last observation. The start that enrols
the device sends none.

Inventory can include the machine model, CPU model, uptime at collection and last boot time. The agent
leaves conflicting CPU names unreported. It reads Secure Boot from the firmware variable and checks the
storage behind the root filesystem. A mixed, incomplete or unrecognised storage layout gives **Unknown**.
Root encryption describes only that filesystem. A separate Homebrew or state volume can differ.

The device inventory also shows the kernel lockdown mode and the state of SELinux and AppArmor.
**Not active** means the kernel's list of active security modules excludes that module. **Unknown**
means the agent lacks enough evidence. AppArmor can be enabled without enforcing a profile.
These observations do not decide compliance.

To report now, run `sudo systemctl start brewmdm-report.service`. If the console shows no report, look at
`journalctl -u brewmdm-report.service -u brewmdm-agent.service`. To stop the reports, run
`sudo systemctl mask --now brewmdm-report.timer`.

For a failed run, check `systemctl show brewmdm-agent.service -p ExecMainStatus` and the journal.
The agent uses these exit codes for reports.

| Code | What to check |
| --- | --- |
| 20 | Delivery is uncertain. Check the network, server and next report in the console. |
| 21 | The server did not confirm a request. Check server health, clock synchronisation and device status before changing the enrolment. |
| 22 | Collect a new Homebrew observation. Check the report service's journal for errors. |
| 23 | Check free space, permissions and competing writers in `/var/lib/brewmdm-report`. Leave the files in place. |
| 24 | The server accepted inventory. Check the kernel and architecture on the device for missing device facts. |
| 25 | The server accepted inventory. Check whether device facts arrive with the next report. |
| 26 | Check for a missing or changed machine ID. Enrol a copy separately and leave the original device active. |
| 27 | Free space or inodes under `/var/lib/brewmdm-report` and request a fresh report. |

## Report formula availability

The v2 observer checks the catalogue for each installed formula. Its local snapshot
includes the stable version and Linux bottle availability where known. The console
shows catalogue entries as policy terms, so the daemon sends only installed formulae
listed as allowed or required and outside the prohibited list.

To enable that comparison, provision the bootstrap described below so the service
account can read it. Without formula operations the daemon requests effective policy
in a reporting session that advertises no script or package capabilities. If trust
is missing, policy is unavailable or verification fails, inventory and outdated
facts still report without catalogue details.
The daemon does not acknowledge application, start Homebrew or change packages.

For each new observation the daemon checks the signed revision against the last
one it accepted in `/var/lib/brewmdm`. Restarting the daemon preserves this limit.
A signed policy can supply catalogue details even if it has not changed for months.
The inventory must still be at most two hours old. A future issue date, a lower
revision, different terms at the same revision or damaged trust state leaves those
details out. Offline preview and package operations still require a policy no more
than two hours old. The local preview never changes the stored revision.

The sender keeps one prepared report in `/var/lib/brewmdm-report`. Restarting the
agent sends the same bytes for that collection time, even if policy has changed.
If the stored report is damaged after an upload attempt, collect a new observation
with `sudo systemctl start brewmdm-report.service`. Leave the state files in place.

## Preview a signed formula policy

Use this offline comparison on an enrolled host where the `brewmdm` service account owns
`/home/linuxbrew/.linuxbrew`. Only root or that account may own its parents. Links and directories
writable by the group or others are refused. A user-owned installation can still report inventory.

Your administrator must first provision the device's authenticated v2 policy trust bootstrap in
`/etc/brewmdm/policy-bootstrap.json`. Root must own the file and directory and be their only writer.
Obtain the bootstrap independently of the policy file. The preview command reads both locally.

Pass the signed effective policy for this enrolment (v2, v3, v4, v11 or v12) on standard input.

```sh
sudo brewmdm preview < effective-policy.json
```

The command checks the signature and compares tap-qualified formula names with the last local report.
It refuses casks, future timestamps and policies or reports older than two hours. Read the reason on
standard error if the command fails. Success means the comparison ran. It cannot confirm that the
server still accepts this enrolment, that the revision is current or that a formula can be installed.
It starts no service, runs no Homebrew command and writes no state.

## Read a formula version lock

Run this command as an ordinary user to inspect a canonical visibility manifest.
The file must contain exactly the canonical JSON bytes, without a trailing newline.

```sh
brewmdm locks < version-lock.json
```

The command selects this machine's Linux architecture. It shows the locked
version, dependencies and either a listed bottle or the reason it is unavailable.
It reports a standalone file as unverified. It reads no enrolment and runs no
Homebrew command.

If a signed policy assigns a lock, put the matching canonical manifest in
`/etc/brewmdm/version-lock.json` with the same ownership and write permissions
as the policy bootstrap. The signed preview above checks both the digest and
the snapshot ID. It refuses missing, invalid or mismatched locks. Locks are
advisory. The executor refuses operations while a lock is assigned.

## What it stores

| Path | Content |
| --- | --- |
| `/etc/brewmdm/agent.json` | The server address |
| `/var/lib/brewmdm` | The signed enrolment and, for new enrolments, the local fingerprint in `machine-origin.v1` |
| `/var/lib/brewmdm-identity` | The [device key](packages.md#the-device-key-signer), which only root can read |
| `/var/lib/brewmdm-report` | The prepared report and its upload attempt, retained across restarts |
| `/var/lib/brewmdm-ubuntu-updater` | Ubuntu 24.04 security update replay history and retained results, which only root can read |
| `/run/brewmdm-report` | The last observation, until the next one or a restart |
| `/run/brewmdm-enrolment` | The token, which only root can read, until the enrolment ends |

The agent never replaces a stored enrolment. If it is damaged, or belongs to another key or server, the
agent reports that and changes nothing. Put back the original file if you have it.

Do not make a machine image after the first enrolment attempt. Each copy would have the same device key,
and the server accepts a key for one active device only.

## Start again

Do this when the machine is a copy of another, when its enrolment or key is lost or damaged, when it moves
to another server, or when an interrupted enrolment used its token. It gives the machine a new identity.

1. In the console, retire the old device if there is one. For a copy, leave the original device alone.
2. Stop the report timer and services. Delete the old binding, identity and retained reports together.
   This permanently removes the local identity. The next enrolment writes the new server address.

   ```sh
   sudo systemctl stop brewmdm-report.timer brewmdm-report.service brewmdm-agent.service brewmdm-signer.service
   sudo systemctl stop brewmdm-ubuntu-updater.socket brewmdm-ubuntu-updater.service 2>/dev/null || true
   sudo rm -r /var/lib/brewmdm /var/lib/brewmdm-identity /var/lib/brewmdm-report
   sudo rm -rf /var/lib/brewmdm-ubuntu-updater
   sudo truncate --no-create -s 0 /run/brewmdm-report/snapshot.json
   ```

3. Enrol with a new token, then run `sudo systemctl start brewmdm-report.timer` to resume hourly reports.

If only the token was used and the console shows no new device, a new token is enough.
