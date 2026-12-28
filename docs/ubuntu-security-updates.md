---
description: Design for authorised Ubuntu 24.04 LTS security updates executed through a separate root package-manager job.
kind: design
reader: contributor
design_status: approved
---

# Authorised Ubuntu 24.04 security updates

This page records the approved design for server-signed, host-authorised Ubuntu 24.04 LTS
security updates. For how read-only Ubuntu security update reporting works today, see
[Check for Ubuntu security updates](packages.md#check-for-ubuntu-security-updates).

## Scope, decisions and hard limits

- **Platform scope:** Ubuntu 24.04 LTS (`noble`) on `amd64` and `arm64`. Other Ubuntu releases
  and RPM distributions keep their existing reporting behaviour and do not install or enable the
  updater service.
- **Reviewed list model:** An operator or API caller selects one or more eligible packages from a
  fresh, complete `noble-security` assessment. Where an upgrade requires linked dependency upgrades
  of already-installed `noble-security` packages (for example `jq` requiring `libjq1`), the full
  list is computed up front, reviewed and confirmed before the server signs it. New package
  installs, package removals, downgrades and non-`noble-security` packages are refused.
- **Who may request:** Any principal who holds `operations.create` within the host's device scope,
  plus agent credentials within their issuer's live rights and scope. Authority is checked when the
  request is created and checked again before the server signs and delivers it.
- **Local host switch:** Starts **off** on every host, including after package install or upgrade.
  A host administrator must explicitly enable it and pin the server's signing key as root. A root
  stop file overrides the enable marker immediately.
- **Separate root job:** A dedicated systemd root service (`brewmdm-ubuntu-updater.service`,
  socket-activated by `brewmdm-ubuntu-updater.socket`) verifies the signed request itself and runs
  only the system package manager (`python3-apt` / `apt_pkg` committing through `dpkg`) for the
  exact reviewed list. It takes no shell commands, scripts, APT sources, mirrors or APT flags from
  the server or daemon.
- **Explicit exclusions:**
  - `brewmdm-signer.service` and `schema/linux-signer-purpose.v1.schema.json` do not change.
  - The Homebrew service account (`brewmdm-formula`), `brewmdm-inspect`, the unprivileged daemon
    account (`brewmdm`) and the macOS agents gain no new privileges.
  - No `sudo` rule, no `polkit` rule, no setuid or setgid binary and no new network listener are
    added.
- **No reboot and no rollback:** Package maintainer scripts may restart services. BrewMDM never
  reboots the host or rolls back an installation. It reports `/run/reboot-required` state before
  and after execution (including `null` when unknown).
- **No automatic retry of uncertain work:** Once the root job records that execution has started,
  an interrupted, timed-out or crashed run reports `outcome-unknown` and is never retried
  automatically.

## Protocol contracts and signing (`brewmdm-protocol`)

All numeric bounds live in one limits file so Go, Swift and TypeScript readers share a single
source of truth.

### Limits file: `schema/ubuntu-security-update-limits.v1.json`

```json
{
  "formatVersion": 1,
  "envelopeBytes": 524288,
  "payloadBytes": 393216,
  "statusBytes": 1572864,
  "resultBytes": 1048576,
  "nestingDepth": 6,
  "aggregateJsonNodes": 32768,
  "maximumInteger": 9007199254740991,
  "maximumPackagesPerPlan": 256,
  "maximumUpdatesInStatus": 1024,
  "maximumRequiredUpgradesPerPackage": 256,
  "packageNameUtf8Bytes": 255,
  "packageArchitectureUtf8Bytes": 64,
  "packageVersionUtf8Bytes": 512,
  "componentUtf8Bytes": 64,
  "reasonUtf8Bytes": 256,
  "runnerVersionUtf8Bytes": 64,
  "defaultRequestLifetimeMilliseconds": 86400000,
  "maximumRequestLifetimeMilliseconds": 86400000,
  "minimumRequestLifetimeMilliseconds": 300000,
  "futureSkewMilliseconds": 300000,
  "resultRetentionMilliseconds": 2419200000,
  "executionTimeoutSeconds": 900,
  "dpkgExitCode": 255
}
```

### Signed request envelope: `schema/ubuntu-security-update-request.v1.schema.json`

`$id`: `urn:brewmdm:protocol:ubuntu-security-update-request:v1`

The outer wire message (`UbuntuSecurityUpdateEnvelopeV1`) mirrors `script-work.v1.schema.json`:

| Field | Type / format | Rule |
| --- | --- | --- |
| `schemaVersion` | integer (`1`) | Closed constant |
| `payload` | string (`^[A-Za-z0-9_-]+$`) | Unpadded base64url of canonical UTF-8 JSON payload bytes; decoded length `1..payloadBytes` |
| `signature` | string (`^[A-Za-z0-9_-]{86}$`) | Unpadded base64url of 64-byte low-S ECDSA P-256 signature |

#### Signature domain and preimage

- Domain string: `brewmdm-ubuntu-security-update-v1` (distinct from `brewmdm-script-work-v1` and
  all policy v2 domains).
- Signed preimage (`BuildUbuntuSecurityUpdateSignedBytesV1(payloadBytes)`): 4-byte big-endian
  length of domain + UTF-8 domain bytes + 4-byte big-endian length of `payloadBytes` + exact
  decoded `payloadBytes`.
- The control plane signs with the active or signing-eligible P-256 key in `policy_signing_roots`
  that matches the host's pinned `signingKeyEpoch`.
- Every verifier checks the signature over the framed raw bytes **before** parsing `payload` as
  JSON.

#### Canonical payload (`UbuntuSecurityUpdatePayloadV1`)

All objects set `additionalProperties: false` and reject duplicate keys or unknown fields.

| Field | Type / format | Rule |
| --- | --- | --- |
| `instanceId` | lowercase non-zero UUID | Server instance binding |
| `signingKeyEpoch` | integer (`>= 1`) | Must equal the pinned key's epoch |
| `deviceId` | lowercase non-zero UUID | `managed_endpoints.id` |
| `deviceKeySha256` | 43-char unpadded base64url | `SHA-256` of the device's 65-byte uncompressed P-256 X9.63 public key |
| `runId` | lowercase non-zero UUID | Unique per request; host replay key |
| `observationId` | lowercase non-zero UUID | Reviewed host assessment identifier |
| `indexExpiresAt` | UTC RFC 3339 whole-second timestamp (`...Z`) | Signed `noble-security` index expiry from the reviewed assessment |
| `distribution` | const `"ubuntu"` | Closed constant |
| `release` | const `"24.04"` | Closed constant |
| `suite` | const `"noble-security"` | Closed constant |
| `origin` | const `"Ubuntu"` | Closed constant |
| `issuedAt` | unsigned Unix milliseconds | Must not exceed `now + futureSkewMilliseconds` |
| `expiresAt` | unsigned Unix milliseconds | `expiresAt > issuedAt`, `expiresAt - issuedAt <= maximumRequestLifetimeMilliseconds`, `now < expiresAt` |
| `packages` | array (`1..maximumPackagesPerPlan`) | Strictly sorted by `(name, architecture)`, no duplicates |

Each item in `packages` (`UbuntuSecurityUpdatePlanPackageV1`):

| Field | Type / format | Rule |
| --- | --- | --- |
| `name` | `^[a-z0-9][a-z0-9+.-]+$` | Debian binary package name, `<= 255` UTF-8 bytes |
| `architecture` | `^[a-z0-9-]+$` | Debian architecture (`amd64`, `arm64`, `all`), `<= 64` UTF-8 bytes |
| `installed` | `^[A-Za-z0-9.+:~-]+$` | Exact installed Debian version, `<= 512` UTF-8 bytes |
| `candidate` | `^[A-Za-z0-9.+:~-]+$` | Exact target Debian version from `noble-security`, `<= 512` UTF-8 bytes; must not equal `installed` |
| `component` | enum | `"main"`, `"restricted"`, `"universe"` or `"multiverse"` |
| `sha256` | `^[0-9a-f]{64}$` | Unambiguous lowercase hex SHA-256 of the `.deb` archive from the verified `noble-security` index |
| `selection` | enum | `"requested"` (chosen by caller) or `"linked"` (required dependency upgrade in the reviewed list) |

### Host status and assessment: `schema/ubuntu-security-update-status.v1.schema.json`

`$id`: `urn:brewmdm:protocol:ubuntu-security-update-status:v1`

Sent by `brewmdm-agent.service` on `PUT /agent/v1/ubuntu-security-updates/status` (keeping
`device-facts.v5` unchanged for read-only reporting compatibility):

| Field | Type / format | Rule |
| --- | --- | --- |
| `schemaVersion` | integer (`1`) | Closed constant |
| `runnerVersion` | `^[0-9A-Za-z][0-9A-Za-z.+-]*$` | Packaged updater release version, `<= 64` bytes |
| `switchState` | enum | `"enabled"`, `"disabled-not-granted"`, `"disabled-stop-file"` |
| `trustState` | enum | `"ready"`, `"key-missing"`, `"key-invalid"`, `"identity-unavailable"`, `"unsupported-host"`, `"state-damaged"` |
| `keyEpoch` | integer (`>= 1`) | Present iff `trustState == "ready"` |
| `keyFingerprint` | 43-char unpadded base64url | `SHA-256` of the pinned 65-byte P-256 public key; present iff `trustState == "ready"` |
| `lastRefusal` | optional refusal enum | Last refusal recorded by the root job, if any |
| `rebootRequired` | boolean or `null` | Current `/run/reboot-required` state (`null` when unreadable) |
| `assessment` | discriminated object | `{ "state": "stale" | "unavailable" }` or `{ "state": "complete", "observationId", "observedAt", "indexDate", "indexExpiresAt", "updates" }` |

Each item in `assessment.updates` (`UbuntuSecurityUpdateCandidateV1`, at most
`maximumUpdatesInStatus`):

- `name`, `architecture`, `installed`, `candidate`, `component`, `sha256`,
  `eligibility` (`"eligible" | "held" | "blocked"`).
- `planStatus`: `"ready" | "requires-additional-changes" | "held" | "blocked"`.
- `requiredUpgrades`: sorted array of `{ "name", "architecture" }` (excluding self, at most
  `maximumRequiredUpgradesPerPackage`). Every referenced `(name, architecture)` must also appear in
  `updates` with `eligibility == "eligible"`. Empty unless `planStatus == "ready"`.
- `blockReason`: optional closed enum when `planStatus != "ready"`:
  `"dpkg-hold"`, `"incomplete-install"`, `"architecture-change"`, `"requires-new-package"`,
  `"requires-removal"`, `"requires-downgrade"`, `"requires-non-security-package"`,
  `"requires-held-package"`, `"phased-deferred"`, `"solver-failed"`, `"plan-too-large"`.

### Execution result: `schema/ubuntu-security-update-result.v1.schema.json`

`$id`: `urn:brewmdm:protocol:ubuntu-security-update-result:v1`

Sent by `brewmdm-agent.service` on `POST /agent/v1/ubuntu-security-updates/results`. The message is
unsigned and grants no authority; the server matches `runId`, `instanceId`, `deviceId`,
`deviceKeySha256` and `requestDigest` against its persisted signed request under device-session
authentication.

| Field | Type / format | Rule |
| --- | --- | --- |
| `schemaVersion` | integer (`1`) | Closed constant |
| `runId` | lowercase non-zero UUID | Matches signed payload `runId` |
| `instanceId` | lowercase non-zero UUID | Matches signed payload `instanceId` |
| `deviceId` | lowercase non-zero UUID | Matches signed payload `deviceId` |
| `deviceKeySha256` | 43-char unpadded base64url | Matches signed payload `deviceKeySha256` |
| `requestDigest` | 43-char unpadded base64url | `SHA-256` of the exact signed payload bytes |
| `outcome` | enum | `"succeeded"`, `"already-installed"`, `"refused"`, `"unavailable"`, `"failed"`, `"outcome-unknown"` |
| `refusalReason` | optional closed enum | Required iff `outcome` is `"refused"` or `"unavailable"` |
| `startedAt` | optional Unix milliseconds | Present iff APT commit started (`failed`, `succeeded`, `outcome-unknown`) |
| `finishedAt` | Unix milliseconds | Host UTC time when result was finalised |
| `rebootRequiredBefore` | boolean or `null` | `/run/reboot-required` checked before commit (`null` = unknown) |
| `rebootRequiredAfter` | boolean or `null` | `/run/reboot-required` checked after run (`null` = unknown) |
| `dpkgExitCode` | optional integer (`0..255`) | Present when APT/dpkg ran and exited cleanly |
| `packages` | array (`1..maximumPackagesPerPlan`) | Per-package transaction record in plan order |

Each item in `packages` (`UbuntuSecurityUpdatePackageOutcomeV1`):
`name`, `architecture`, `expectedInstalled`, `expectedCandidate`, `observedBefore` (version or
`null`), `observedAfter` (version or `null`), `status` (`"upgraded"`, `"already-installed"`,
`"unchanged"`, `"failed"`, `"unknown"`).

Closed `refusalReason` enum values:
`host-not-enabled`, `host-stopped`, `trust-unavailable`, `malformed`, `signature-invalid`,
`wrong-server`, `wrong-host`, `issued-in-future`, `expired`, `unsupported-host`, `stale-index`,
`index-untrusted`, `package-lock-busy`, `package-held`, `package-phased-or-pinned`,
`installed-version-changed`, `candidate-changed`, `plan-changed`, `removal-in-plan`,
`downgrade-in-plan`, `download-failed`, `archive-hash-mismatch`, `state-damaged`.

## Local switch, trust boundary and systemd isolation

### Host files and ownership

| Path | Owner and mode | Purpose |
| --- | --- | --- |
| `/etc/brewmdm` | `root:root`, `0755` (no group/other write) | Host configuration directory; daemon cannot write here |
| `/etc/brewmdm/enable-ubuntu-security-updates` | `root:root`, `0644` or `0600`, empty regular file, `nlink == 1` | Local enable grant. Absent by default (feature starts OFF) |
| `/etc/brewmdm/disable-ubuntu-security-updates` | `root:root`, regular file, non-symlink | Stop file. Takes precedence over the enable marker |
| `/etc/brewmdm/policy-root.json` | `root:root`, `0644`, `nlink == 1` | Primary root-pinned `PolicyRootV1` fetched from `GET /agent/v1/policy/root` and verified out of band |
| `/etc/brewmdm/policy-bootstrap.json` | `root:root`, `0644`, `nlink == 1` | Fallback trust anchor (`PolicyTrustBootstrapV2`) used only when `policy-root.json` is absent (`ENOENT`) |
| `/var/lib/brewmdm-identity/device-key.public.v1` | `root:root`, `0600`, exact 65 bytes | Read-only host public key used by the root job to compute `deviceKeySha256` |
| `/var/lib/brewmdm-ubuntu-updater` | `root:root`, `0700` | Durable replay history (`history.json`) and per-run records (`runs/<runId>.json`, `runs/<runId>.started`) |
| `/run/brewmdm-ubuntu-updater/control.sock` | `root:brewmdm`, `0660` (`SOCK_SEQPACKET`) | Peer-authenticated Unix socket between `brewmdm-agent.service` and `brewmdm-ubuntu-updater.service` |

Rules for reading the root-pinned server key:

1. If `/etc/brewmdm/policy-root.json` exists, it is the sole trust anchor. If it is malformed,
   unsafe (symlink, wrong owner, group/other writable, `nlink != 1`), or its `origin` differs from
   `/etc/brewmdm/agent.json`, fail closed with `trustState = "key-invalid"` without falling back.
2. Only when `/etc/brewmdm/policy-root.json` returns `ENOENT`, read
   `/etc/brewmdm/policy-bootstrap.json`, verify its self-signature, canonical origin match and
   `deviceKeyFingerprint` match against `/var/lib/brewmdm-identity/device-key.public.v1`.
3. To verify `deviceId` and `instanceId` without trusting the unprivileged daemon, the root job
   reads `/var/lib/brewmdm/enrolment-binding.v5` read-only and verifies its device signature with
   `/var/lib/brewmdm-identity/device-key.public.v1` and `/etc/brewmdm/agent.json`.

### Systemd units (Debian package only)

Only `Packaging/build.sh` for `deb` installs these units; the RPM package excludes them:

- `brewmdm-ubuntu-updater.socket`:
  - `ConditionVirtualization=!container`
  - `After=systemd-tmpfiles-setup.service` (waits for `tmpfiles.d` to provision `/run/brewmdm-ubuntu-updater` as `root:brewmdm`, mode `0750`, so `brewmdm` can traverse the directory while no other account can)
  - `ListenSequentialPacket=/run/brewmdm-ubuntu-updater/control.sock`
  - `SocketUser=root`, `SocketGroup=brewmdm`, `SocketMode=0660`, `DirectoryMode=0750`
  - `Accept=no`
- `brewmdm-ubuntu-updater.service`:
  - `AssertVirtualization=!container`
  - `User=root`, `Group=root`, `Type=simple` (accepts the passed socket via `SD_LISTEN_FDS`, serves
    one daemon connection, exits cleanly when idle)
  - `ExecStart=/usr/lib/brewmdm/brewmdm-ubuntu-updater` (mode `0700`, `root:root`)
  - `Environment=LD_LIBRARY_PATH=/usr/lib/brewmdm`
  - `StateDirectory=brewmdm-ubuntu-updater`, `StateDirectoryMode=0700` (does not set `RuntimeDirectory=`, keeping the `root:brewmdm` `0750` directory ownership provisioned by `tmpfiles.d`)
  - `TimeoutStartSec=20min`, `TimeoutStopSec=30s`, `KillMode=control-group`, `UMask=0022`,
    `LimitCORE=0`
  - `ProtectHome=yes` (blocks `/home/linuxbrew/.linuxbrew` and all user home directories)
  - `ReadOnlyPaths=/etc/brewmdm /var/lib/brewmdm /var/lib/brewmdm-identity`
  - `InaccessiblePaths=-/var/lib/brewmdm-identity/device-key.v1 -/run/brewmdm-identity -/run/brewmdm-enrolment -/var/lib/brewmdm-formula -/run/brewmdm-formula -/run/brewmdm-inspect -/var/lib/brewmdm-report`
  - `ProtectKernelModules=yes`, `ProtectKernelLogs=yes`, `LockPersonality=yes`,
    `RestrictRealtime=yes`, `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK`
  - `CapabilityBoundingSet=CAP_CHOWN CAP_DAC_OVERRIDE CAP_DAC_READ_SEARCH CAP_FOWNER CAP_FSETID CAP_KILL CAP_SETGID CAP_SETUID CAP_SETPCAP CAP_SETFCAP CAP_SYS_CHROOT CAP_AUDIT_WRITE`
    (explicitly drops `CAP_SYS_BOOT`, `CAP_SYS_MODULE`, `CAP_SYS_TIME`, `CAP_SYS_ADMIN`,
    `CAP_SYS_RAWIO`, `CAP_NET_ADMIN`, `CAP_BPF` and `CAP_PERFMON`)
- Drop-in `/usr/lib/systemd/system/brewmdm-agent.service.d/ubuntu-updater.conf`:
  - `Wants=brewmdm-ubuntu-updater.socket`
  - `After=brewmdm-ubuntu-updater.socket`

### Peer authentication and process split

1. On every accepted `control.sock` connection, `brewmdm-ubuntu-updater` validates `SignerPeerFacts`
   (`SO_PEERCRED` `uid == brewmdm` and non-zero, `/proc/<pid>/cgroup == "0::/system.slice/brewmdm-agent.service\n"`,
   and `NoNewPrivs == 1` in `/proc/<pid>/status`). Any other peer is disconnected with no reply.
2. The Swift binary `/usr/lib/brewmdm/brewmdm-ubuntu-updater` owns peer checks, switch and stop
   file checks, pinned key loading, P-256 signature verification, payload validation, replay
   history and atomic result storage via `AgentFiles`.
3. Only after every cryptographic, identity, expiry, switch and replay check succeeds does it
   spawn `/usr/bin/python3 -I /usr/lib/brewmdm/ubuntu-apply.py` (mode `0700`, `root:root`) with a
   clean fixed environment (`PATH=/usr/sbin:/usr/bin:/sbin:/bin`, `DEBIAN_FRONTEND=noninteractive`,
   `NEEDRESTART_MODE=l`, `APT_LISTCHANGES_FRONTEND=none`, `LC_ALL=C.UTF-8`, `LANG=C.UTF-8`),
   `stdin` carrying only the validated canonical plan JSON (`runId`, `indexExpiresAt`, `packages`)
   and a 900-second wall-clock timeout.
4. `sudo brewmdm status --ubuntu-updates` inspects the local switch, stop file, pinned server key
   and socket readiness offline without starting APT or contacting the server.

## Reviewed list flow

1. **Offline host assessment (`brewmdm-ubuntu-updates.service`):**
   - Runs unprivileged (`User=brewmdm`, `PrivateNetwork=yes`) before `brewmdm-agent.service` via
     `Packaging/updates.py`.
   - Verifies the existing signed `noble-security` `InRelease` (`gpgv` + `ubuntu-archive-keyring.gpg`)
     and uncompressed `Packages` SHA-256 digests (`apt-helper cat-file`), enforcing
     `min(Date + 48h, Valid-Until) > now`. Never runs `apt-get update`.
   - For each eligible candidate, runs an in-memory read-only `apt_pkg.DepCache` solve (respecting
     holds, APT pins and Ubuntu 24.04 phased updates, with `APT::Get::Always-Include-Phased-Updates`
     left false).
   - If the solution contains only upgrades of already-installed `noble-security` packages (no new
     installs, no removals, no downgrades, no non-security packages, no held/phased conflicts and
     size `<= maximumPackagesPerPlan`), marks `planStatus = "ready"` and records sorted
     `requiredUpgrades`. Otherwise marks `planStatus = "requires-additional-changes"` (or `"held"` /
     `"blocked"`) with the closed `blockReason`.
   - Keeps `brewmdm updates` CLI exit codes (`0`, `10`, `1`, `2`, `3`, `4`) backwards compatible.
2. **Host status report (`brewmdm-agent.service`):**
   - Sends Homebrew inventory and `device-facts.v5` unchanged.
   - Queries `brewmdm-ubuntu-updater` over `control.sock` for runner status and any undelivered
     saved results.
   - Combines runner status with `/run/brewmdm-report/ubuntu-updates.json` and sends
     `PUT /agent/v1/ubuntu-security-updates/status`.
   - Drains any undelivered `UbuntuSecurityUpdateResultV1` to
     `POST /agent/v1/ubuntu-security-updates/results` and acknowledges each accepted `runId` back to
     the root job.
3. **Plan preview and confirmation (console and API):**
   - In **Inventory > Ubuntu security updates**, an operator with `operations.create` on the host
     selects one or more `ready` rows (when the host reports `switchState == "enabled"`,
     `trustState == "ready"` and a fresh, complete assessment) and opens the review dialog.
   - The console (or API caller) calls
     `POST /api/v1/devices/{deviceId}/ubuntu-security-updates/plan` with
     `{ observationId, requestedPackages }`. The server computes the transitive closure of
     `requiredUpgrades` from the stored assessment and returns the full list separating
     **Requested** and **Linked dependency upgrades** (with versions, component, SHA-256 and
     reboot/rollback caveats).
   - The caller confirms by calling `POST /api/v1/devices/{deviceId}/ubuntu-security-updates` with
     `Idempotency-Key` and `{ observationId, requestedPackages, reviewedPackages }`. The server
     recomputes the closure and requires exact set equality with `reviewedPackages` (returning `409`
     if the assessment changed or a linked package was omitted). It records the requester, optional
     agent credential use ID and expiry (`min(now + 24h, indexExpiresAt)`), and queues the request
     in `waiting-for-host` state.
4. **Live authority recheck, signing and delivery:**
   - When `switchState == "enabled"` and `trustState == "ready"`, the daemon polls
     `GET /agent/v1/ubuntu-security-updates/work`.
   - Inside one database transaction locking the device, pending request and policy state, the
     server expires past-due requests, rechecks the requester's live `operations.create` authority
     and host scope (and live agent credential validity if applicable; closing as `requester-ended`
     if revoked), checks that the host's pinned key epoch is still eligible to sign, signs the
     payload once with `policy.Service.SignUbuntuSecurityUpdate`, persists `payload`,
     `payload_digest` and `signature`, marks the request `delivered` and returns `200 OK`.
   - If the request is already `delivered` and unexpired (for example after a lost reply), the
     server returns the exact same persisted signed envelope and never mints a new `runId`.
5. **Execution and distinct next inventory:**
   - The daemon forwards the opaque signed envelope bytes to `brewmdm-ubuntu-updater`, uploads the
     returned `UbuntuSecurityUpdateResultV1` to `POST /agent/v1/ubuntu-security-updates/results`
     and acknowledges delivery to the root job.
   - The next scheduled or manual report cycle collects fresh `device-facts.v5` inventory, which
     the console displays separately from the APT transaction result.

## Root job verification, locking, execution and replay safety

When `brewmdm-ubuntu-updater` receives `.execute(envelopeBytes)`:

1. **Replay lookup first (for already-processed `runId`):** After verifying peer identity, trust
   anchor, device public key, signature and binding (steps 2 to 5 below), look up `runId` in
   `/var/lib/brewmdm-ubuntu-updater/history.json`:
   - If `runs/<runId>.json` holds a completed result, return that exact saved result without
     re-running APT (even if the local stop file was added afterwards, so lost replies still
     reconcile).
   - If `history.json` marks `runId` as `in-flight` (previous run crashed or timed out after
     recording start), inspect dpkg read-only for each planned package, persist and return
     `outcome = "outcome-unknown"`, and never run APT again.
2. **Host switch check:** Verify `/etc/brewmdm/disable-ubuntu-security-updates` is absent
   (`host-stopped`) and `/etc/brewmdm/enable-ubuntu-security-updates` is a root-owned empty
   regular file with `nlink == 1` (`host-not-enabled`).
3. **Trust and identity check:** Verify the root-pinned server signing key (`trust-unavailable`),
   `/var/lib/brewmdm-identity/device-key.public.v1` and `/var/lib/brewmdm/enrolment-binding.v5`.
4. **Signature check before parsing:** Decode `UbuntuSecurityUpdateEnvelopeV1`, check byte limits,
   verify the P-256 signature over `BuildUbuntuSecurityUpdateSignedBytesV1(payloadBytes)`
   (`signature-invalid`), then strictly parse `UbuntuSecurityUpdatePayloadV1` (`malformed`).
5. **Binding and time check:** Verify `instanceId` and `signingKeyEpoch` (`wrong-server`),
   `deviceId` and `deviceKeySha256` (`wrong-host`), `distribution == "ubuntu"` and host release
   `24.04` (`unsupported-host`), `issuedAt <= now + futureSkewMilliseconds` (`issued-in-future`)
   and `now < expiresAt` (`expired`).
6. **Acquire package locks (`ubuntu-apply.py`):** Acquire `/var/lib/dpkg/lock-frontend` and
   `/var/cache/apt/archives/lock` non-blocking via `apt_pkg.FileLock` / `apt_pkg.SystemLock`. If
   another package manager holds a lock, return `outcome = "unavailable"`,
   `refusalReason = "package-lock-busy"` without waiting or breaking locks.
7. **Under locks, verify indexes and dpkg state:**
   - Read `/run/reboot-required` for `rebootRequiredBefore` (`true`, `false`, or `null`).
   - Re-verify `noble-security` `InRelease` with `gpgv` + `ubuntu-archive-keyring.gpg` and every
     uncompressed `Packages` SHA-256 (`index-untrusted`), and verify `Date <= now` and
     `min(Date + 48h, Valid-Until) > now` (`stale-index`).
   - Open fresh in-memory `apt_pkg.Cache(None)`, `apt_pkg.DepCache(cache)` (keeping phasing and
     local APT pins enabled) and `apt_pkg.PackageRecords(cache)`.
   - If every package in the signed plan already has `current_ver.ver_str == entry.candidate` and
     `current_state == CURSTATE_INSTALLED`, return `outcome = "already-installed"` without running
     `dpkg`.
   - For each planned package, verify `selected_state != SELSTATE_HOLD` (`package-held`),
     `current_state == CURSTATE_INSTALLED` and `current_ver.ver_str == entry.installed`
     (`installed-version-changed`), candidate exists and is not deferred by phasing/pinning
     (`package-phased-or-pinned`), candidate version, architecture, component and unambiguous
     `noble-security` SHA-256 equal the signed entry (`candidate-changed`), and
     `version_compare(candidate, installed) > 0`.
8. **Under locks, exact plan equality check:**
   - Record each planned package's existing `is_auto_installed` flag, then mark only the signed
     packages for installation in `depcache` (preserving `AutoInstalled` on linked dependencies)
     and run `apt_pkg.ProblemResolver(depcache).resolve()`.
   - Refuse immediately if `depcache.broken_count != 0` (`plan-changed`), `depcache.del_count != 0`
     (`removal-in-plan`), any package is `marked_downgrade` (`downgrade-in-plan`), any marked
     package has `current_ver is None` (new package install -> `plan-changed`), or the exact set of
     `(name, architecture, candidate_ver)` marked for change differs in any way from the signed
     `packages` list (`plan-changed`).
9. **Fetch and hash `.deb` archives under lock:**
   - Download only the planned archives via `apt_pkg.Acquire()` and
     `apt_pkg.PackageManager(depcache).get_archives(...)` (`download-failed`).
   - Compute SHA-256 of every downloaded `.deb` file on disk and require byte-for-byte equality
     with the signed `packages[*].sha256` (`archive-hash-mismatch`).
10. **Durable start record before commit:**
    - Persist `runId` as `in-flight` in `/var/lib/brewmdm-ubuntu-updater/history.json` (`fsync`
      file and directory) and create `runs/<runId>.started` (`O_CREAT | O_EXCL | O_NOFOLLOW`,
      `0600`, `fsync`) **before** calling `PackageManager.do_install()`.
11. **Non-interactive commit and post-run observation:**
    - Configure `DPkg::Options::="--force-confdef"` and `DPkg::Options::="--force-confold"` and
      call `pm.do_install()` (which holds `/var/lib/dpkg/lock-frontend` throughout).
    - Inspect `/run/reboot-required` for `rebootRequiredAfter` and open a fresh `apt_pkg.Cache(None)`
      to record each planned package's `observedAfter` version and status.
    - Classify `succeeded` only when `do_install() == RESULT_COMPLETED` and every planned package
      is `CURSTATE_INSTALLED` at `expectedCandidate`; `failed` on a clean non-completed return;
      `outcome-unknown` on timeout, signal or crash after step 10.
    - Atomically persist `runs/<runId>.json` and update `history.json` (`fsync`).

## Outcomes and required refusal matrix

### Server request lifecycle states

| Server state | Console label | Terminal | Meaning |
| --- | --- | --- | --- |
| `waiting-for-host` | Waiting for host | No | Queued; not yet signed or delivered |
| `delivered` | Delivered | No | Signed and sent to host; awaiting result |
| `succeeded` | Succeeded | Yes | APT completed and post-run dpkg matched plan |
| `already-installed` | Already installed | Yes | Host already had all target versions installed |
| `refused` | Refused | Yes | Host refused before starting APT (`refusalReason` set) |
| `unavailable` | Unavailable | Yes | Host prerequisite temporarily unavailable (`refusalReason` set) |
| `failed` | Failed | Yes | APT/dpkg exited with error after starting |
| `outcome-unknown` | Outcome unknown | Yes | Uncertain completion; never retried automatically |
| `expired` | Expired | Yes | Host did not deliver or report before expiry |
| `closed` | Closed | Yes | Requester lost permission before delivery (`closedReason = requester-ended`) |
| `cancelled` | Cancelled | Yes | Cancelled before delivery by caller with `operations.cancel` |

### Required refusal and edge cases

| Case | Detected at | Outcome and reason | APT runs | Console / Activity result |
| --- | --- | --- | --- | --- |
| Host not switched on | Server create (`409`) and host root job | `refused` / `host-not-enabled` | Never | Refused before queuing; if forced or switched off later, `Refused` |
| Host stop file present | Server create (`409`) and host root job | `refused` / `host-stopped` | Never | Refused before queuing; if added later, `Refused` |
| Wrong host | Host root job | `refused` / `wrong-host` | Never | `Refused` (`deviceId` or `deviceKeySha256` mismatch) |
| Altered request | Host root job | `refused` / `signature-invalid` | Never | `Refused` (signature checked before JSON parse) |
| Expired request | Server poll and host root job | Server: `expired`; Host: `refused` / `expired` | Never | `Expired` (or `Refused` if expired in transit) |
| Repeated delivery of same `runId` | Host root job | Returns exact persisted result (or `outcome-unknown` if crashed) | At most once | Original outcome preserved; server treats repeat upload as `replayed` |
| Lost reply after execution | Server poll + daemon + root job | Server re-delivers identical envelope; root job returns saved result | Once | Original outcome recorded on next check-in; zero re-execution |
| Revoked requester permission | Server dispatch (`GET /work`) | `closed` / `closedReason = requester-ended` | Never | `Closed` with reason; audited as `ubuntu.security-update.closed` |
| Plan on host differs from reviewed list | Host root job under locks | `refused` / `plan-changed` (or `installed-version-changed` / `candidate-changed`) | Never | `Refused`; operator must review fresh assessment |
| Held package | Assessment (`held`) and host root job | `refused` / `package-held` | Never | Not selectable; if held after approval, `Refused` |
| Stale or untrusted package index | Assessment (`stale`) and host root job | `refused` / `stale-index` or `index-untrusted` | Never | Not selectable; if expired before run, `Refused` |
| Removal or downgrade in plan | Assessment (`requires-additional-changes`) and host root job | `refused` / `removal-in-plan` or `downgrade-in-plan` | Never | Not selectable; if solver drifts, `Refused` |
| Phased or pinned candidate | Assessment (`blocked`) and host root job | `refused` / `package-phased-or-pinned` | Never | Not selectable; if deferred before run, `Refused` |

## Writers and readers matrix

### Cross-repository ownership and lockstep order

Changes land strictly in dependency order:
`brewmdm-protocol` -> `brewmdm-agent-core` -> `brewmdm-linux-agent` (with `brewmdm-control-plane`
consuming the new `brewmdm-protocol` pin in parallel after protocol lands).

| Repository | Package / path | Role | Owns |
| --- | --- | --- | --- |
| `brewmdm-protocol` | `schema/ubuntu-security-update-limits.v1.json`, `schema/ubuntu-security-update-{request,status,result}.v1.schema.json` | Schema source | Wire contracts, closed enums, numeric bounds |
| `brewmdm-protocol` | `go/protocol/ubuntu_security_update*.go`, `swift/Sources/BrewMDMProtocol/UbuntuSecurityUpdateProtocol.swift` | Reader + writer | Strict encode/decode, signature preimage framing, low-S P-256 verification |
| `brewmdm-agent-core` | `Sources/BrewMDMDeviceReporting/UbuntuSecurityUpdateClient.swift` | Reader + writer | Platform-neutral HTTP client for `/agent/v1/ubuntu-security-updates/{status,work,results}` |
| `brewmdm-linux-agent` | `Packaging/updates.py`, `Packaging/brewmdm-ubuntu-updates.service` | Writer (unprivileged) | Offline `noble-security` verification + in-memory `DepCache` `requiredUpgrades` solver |
| `brewmdm-linux-agent` | `Sources/BrewMDMLinuxEnrolment/UbuntuUpdateChannel.swift`, `UbuntuUpdateRuntime.swift`, `LinuxReport.swift`, `BrewMDMLinuxCLI/main.swift` | Relay (unprivileged) | Socket IPC, status/result upload, work fetch, `brewmdm status --ubuntu-updates` |
| `brewmdm-linux-agent` | `Sources/BrewMDMLinuxUbuntuUpdater/`, `Packaging/ubuntu-apply.py`, `Packaging/brewmdm-ubuntu-updater.{socket,service}`, `Packaging/ubuntu-updater.conf` | Executor (root) | Switch/trust/signature/replay verification, lock-held APT commit, durable results |
| `brewmdm-control-plane` | `internal/policy/ubuntu_updates.go` | Signer | `UbuntuUpdateKey` selection and `SignUbuntuSecurityUpdate` over `policy_signing_roots` |
| `brewmdm-control-plane` | `internal/ubuntuupdates/` | Domain service | Status/assessment storage, closure resolution, request lifecycle, dispatch recheck, expiry |
| `brewmdm-control-plane` | `internal/httpapi/ubuntu_updates_routes.go`, `ubuntu_updates_openapi.go`, `router.go`, `cmd/brewmdmd/` | HTTP boundary | Agent and operator/automation routes, OpenAPI, composition root |
| `brewmdm-control-plane` | `db/schema/000000001795_ubuntu_security_updates.sql`, `db/migrations/330_ubuntu_security_updates.sql` | Storage | Tables, constraints, indexes, audit event types, `brewmdm_app` grants |
| `brewmdm-control-plane` | `web/src/features/fleet/device-detail-facts-panels.tsx`, `ubuntu-security-update-actions.tsx`, `web/src/features/operations/UbuntuUpdatesPage.tsx`, `UbuntuUpdateDetailPage.tsx`, `web/src/app/router.tsx` | Console UI | **Inventory > Ubuntu security updates** plan review and **Activity** run history/detail |

### Control-plane HTTP routes and permissions

| Method and path | Auth / permission | Scope and notes |
| --- | --- | --- |
| `PUT /agent/v1/ubuntu-security-updates/status` | `DeviceSessionBearer` | Active Linux device; stores runner readiness and verified assessment |
| `GET /agent/v1/ubuntu-security-updates/work` | `DeviceSessionBearer` | Active Linux device; `200` signed envelope or `204` |
| `POST /agent/v1/ubuntu-security-updates/results` | `DeviceSessionBearer` | Active Linux device; idempotent on `runId` (`committed` or `replayed`) |
| `GET /api/v1/devices/{deviceId}/ubuntu-security-updates` | `fleet.read` (browser or agent credential) | Device scope; readiness, assessment with linked upgrades, recent runs |
| `POST /api/v1/devices/{deviceId}/ubuntu-security-updates/plan` | `operations.create` (browser or agent credential) | Device scope; computes exact reviewed list without creating a request |
| `POST /api/v1/devices/{deviceId}/ubuntu-security-updates` | `operations.create` + `Idempotency-Key` | Device scope; requires exact `reviewedPackages` match; returns `201` |
| `GET /api/v1/ubuntu-security-updates` | `operations.read` (browser or agent credential) | Filtered to caller's accessible devices; paginated for Activity |
| `GET /api/v1/ubuntu-security-updates/{runId}` | `operations.read` (browser or agent credential) | Device scope; returns APT transaction result separately from latest inventory |
| `POST /api/v1/ubuntu-security-updates/{runId}/cancel` | `operations.cancel` (browser or agent credential) | Device scope; allowed only while `state == 'waiting-for-host'` (`409` once delivered) |

### Control-plane database schema (`migration 330` / fragment `000000001795`)

One additive migration (`db/migrations/330_ubuntu_security_updates.sql`,
`db/schema/000000001795_ubuntu_security_updates.sql`) adds two tables and six audit event types,
safe alongside existing `main` code:

1. **`ubuntu_security_update_devices`:**
   - `device_id uuid PRIMARY KEY REFERENCES managed_endpoints (id) ON DELETE CASCADE`
   - `runner_version text NOT NULL CHECK (runner_version <> '')`
   - `switch_state text NOT NULL CHECK (switch_state IN ('enabled', 'disabled-not-granted', 'disabled-stop-file'))`
   - `trust_state text NOT NULL CHECK (trust_state IN ('ready', 'key-missing', 'key-invalid', 'identity-unavailable', 'unsupported-host', 'state-damaged'))`
   - `key_epoch bigint CHECK (key_epoch IS NULL OR key_epoch > 0)`
   - `key_fingerprint text CHECK (key_fingerprint IS NULL OR key_fingerprint <> '')`
   - `last_refusal text`
   - `reboot_required boolean`
   - `assessment_state text NOT NULL CHECK (assessment_state IN ('complete', 'stale', 'unavailable'))`
   - `observation_id uuid`
   - `observed_at timestamptz CHECK (observed_at IS NULL OR isfinite(observed_at))`
   - `index_date timestamptz CHECK (index_date IS NULL OR isfinite(index_date))`
   - `index_expires_at timestamptz CHECK (index_expires_at IS NULL OR isfinite(index_expires_at))`
   - `assessment jsonb CHECK (assessment IS NULL OR jsonb_typeof(assessment) = 'object')`
   - `status_at timestamptz NOT NULL CHECK (isfinite(status_at))`
   - `last_polled_at timestamptz CHECK (last_polled_at IS NULL OR isfinite(last_polled_at))`
   - Check constraints: `(trust_state = 'ready') = (key_epoch IS NOT NULL AND key_fingerprint IS NOT NULL)` and
     `(assessment_state = 'complete') = (observation_id IS NOT NULL AND observed_at IS NOT NULL AND index_date IS NOT NULL AND index_expires_at IS NOT NULL AND assessment IS NOT NULL)`.
2. **`ubuntu_security_update_requests`:**
   - `run_id uuid PRIMARY KEY`
   - `device_id uuid NOT NULL REFERENCES managed_endpoints (id) ON DELETE CASCADE`
   - `observation_id uuid NOT NULL`
   - `index_expires_at timestamptz NOT NULL CHECK (isfinite(index_expires_at))`
   - `requested_by_user_id uuid NOT NULL REFERENCES users (id)`
   - `agent_token_id uuid REFERENCES api_tokens (id)`
   - `agent_use_id uuid REFERENCES api_token_audit_events (id)`
   - `idempotency_key_digest bytea NOT NULL CHECK (octet_length(idempotency_key_digest) = 32)`
   - `request_fingerprint bytea NOT NULL CHECK (octet_length(request_fingerprint) = 32)`
   - `packages jsonb NOT NULL CHECK (jsonb_typeof(packages) = 'array')`
   - `state text NOT NULL CHECK (state IN ('waiting-for-host', 'delivered', 'succeeded', 'already-installed', 'refused', 'unavailable', 'failed', 'outcome-unknown', 'expired', 'closed', 'cancelled'))`
   - `closed_reason text CHECK (closed_reason IS NULL OR (closed_reason = 'requester-ended' AND state = 'closed'))`
   - `created_at timestamptz NOT NULL CHECK (isfinite(created_at))`
   - `expires_at timestamptz NOT NULL CHECK (isfinite(expires_at) AND expires_at > created_at)`
   - `signing_key_epoch bigint CHECK (signing_key_epoch IS NULL OR signing_key_epoch > 0)`
   - `device_key_sha256 bytea CHECK (device_key_sha256 IS NULL OR octet_length(device_key_sha256) = 32)`
   - `issued_at timestamptz CHECK (issued_at IS NULL OR isfinite(issued_at))`
   - `delivered_at timestamptz CHECK (delivered_at IS NULL OR isfinite(delivered_at))`
   - `payload bytea`, `payload_digest bytea CHECK (payload_digest IS NULL OR octet_length(payload_digest) = 32)`, `signature text`
   - `refusal_reason text`, `started_at timestamptz`, `finished_at timestamptz`,
     `reboot_required_before boolean`, `reboot_required_after boolean`,
     `dpkg_exit_code smallint CHECK (dpkg_exit_code IS NULL OR dpkg_exit_code BETWEEN 0 AND 255)`,
     `package_outcomes jsonb CHECK (package_outcomes IS NULL OR jsonb_typeof(package_outcomes) = 'array')`,
     `result_digest bytea CHECK (result_digest IS NULL OR octet_length(result_digest) = 32)`,
     `result_received_at timestamptz`
   - Constraints and indexes:
     - `CHECK ((agent_token_id IS NULL) = (agent_use_id IS NULL))`
     - `CHECK ((delivered_at IS NULL) = (signing_key_epoch IS NULL AND device_key_sha256 IS NULL AND issued_at IS NULL AND payload_digest IS NULL))`
     - `CHECK ((payload IS NULL) = (signature IS NULL))`
     - `CHECK (state <> 'delivered' OR (payload IS NOT NULL AND signature IS NOT NULL AND delivered_at IS NOT NULL))`
     - `UNIQUE (device_id, idempotency_key_digest)`
     - Partial unique index `ubuntu_security_update_requests_active_idx` on `(device_id)` `WHERE state IN ('waiting-for-host', 'delivered')`
     - Indexes on `(device_id, created_at DESC, run_id DESC)`, `(created_at DESC, run_id DESC)`, and `(expires_at) WHERE state IN ('waiting-for-host', 'delivered')`.
3. **Audit event types:** `ubuntu.security-update.requested`, `ubuntu.security-update.delivered`,
   `ubuntu.security-update.completed`, `ubuntu.security-update.cancelled`,
   `ubuntu.security-update.closed`, `ubuntu.security-update.expired`.
4. **Grants:** `REVOKE ALL` from `PUBLIC`; `SELECT, INSERT, UPDATE` on
   `ubuntu_security_update_devices` to `brewmdm_app`; `SELECT, INSERT` plus explicit column-scoped
   `UPDATE` on `ubuntu_security_update_requests` to `brewmdm_app` (immutable identity, requester,
   observation and plan columns never receive `UPDATE`).

## Verification plan for build lanes

1. **Protocol (`brewmdm-protocol`):** Golden conformance vectors covering strict decode, limits
   enforcement, low-S P-256 verification before JSON parsing, domain separation from
   `script-work.v1`, and Go/Swift parity.
2. **Agent (`brewmdm-linux-agent`):** Unit and integration tests for switch/stop file checks, key
   pinning, peer authentication, signature/expiry/replay rejection, crash recovery (`outcome-unknown`),
   and `ubuntu-apply.py` exact-plan verification (refusing extra packages, removals, downgrades,
   holds, stale/untrusted indexes, archive hash mismatch, lock contention) plus `.deb` packaging
   and systemd hardening checks.
3. **Server and console (`brewmdm-control-plane`):** Postgres integration tests covering migration
   `330`, `operations.create` + host scope + agent credential live recheck at dispatch, exact
   reviewed-list matching (`409` on drift), single-sign lost-reply replay, expiry, cancellation,
   and console tests for **Inventory > Ubuntu security updates** and **Activity**.
4. **Disposable Ubuntu 24.04 VM end-to-end proof:** Enrol a throwaway Ubuntu 24.04 host with an
   outdated `noble-security` package (including a linked upgrade such as `jq` + `libjq1`), prove
   host-off refusal, enable locally, execute reviewed update, confirm APT transaction result and
   next inventory agree, lose a reply and prove one execution, test offline expiry, wrong-host,
   altered payload, revoked permission, stale index, held package, plan drift, failure and reboot
   status, and verify `brewmdm-signer` and `brewmdm-formula` permissions are unchanged.
