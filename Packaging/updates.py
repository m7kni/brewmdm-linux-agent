"""Local Ubuntu security assessment. The packaged launcher runs the distribution's Python."""

import hashlib
import json
import os
import platform
import re
import subprocess
import sys
import uuid
from datetime import datetime, timedelta, timezone
from email.utils import parsedate_to_datetime
from pathlib import Path

SUITE = "noble-security"
KEYRING = "/usr/share/keyrings/ubuntu-archive-keyring.gpg"
HELP = """Usage: brewmdm updates [--json]

Run as an ordinary user on Ubuntu 24.04. Compare installed Debian packages with
the Ubuntu security pocket in existing APT lists. No refresh, upload or install.
JSON is a local preview and may change. Held packages count as available.

Exit 0 for no updates, 10 for available updates, 1 for failure, 2 for usage,
3 for stale indexes or 4 for an unsupported system."""


class Unavailable(Exception):
    """An assessment cannot safely declare which updates are available."""


def timestamp(value):
    return value.astimezone(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def output(*args):
    return subprocess.check_output(args, stderr=subprocess.DEVNULL, timeout=60)


def targets(apt, configured):
    # Without release information APT enumerates even the indexes missing on disk.
    args = ["--no-release-info"] if configured else []
    data = output("/usr/bin/apt-get", "indextargets", *args, "Created-By: Packages", f"Release: {SUITE}")
    result = {}
    for paragraph in data.decode().strip().split("\n\n"):
        if not paragraph:
            continue
        item = apt.TagSection(paragraph + "\n\n")
        # Noble includes architecture-independent packages in the binary indexes.
        if item["Architecture"] != "all":
            result[item["Base-URI"], item["MetaKey"]] = item
    return result


def signed_release(apt, base):
    path = Path(apt.config.find_dir("Dir::State::lists")) / apt.uri_to_filename(base + "InRelease")
    try:
        data = output("/usr/bin/gpgv", "--keyring", KEYRING, "--output", "-", path)
    except subprocess.CalledProcessError as error:
        raise Unavailable("The Ubuntu security release is absent or its signature is invalid.") from error
    release = apt.TagSection(data.decode() + "\n")
    if (release["Origin"], release["Suite"], release["Codename"], release["Version"]) != ("Ubuntu", SUITE, "noble", "24.04"):
        raise Unavailable("The signed release does not match Ubuntu 24.04 security.")
    return release


def verify_index(path, digest):
    # APT can recompress a downloaded list. The signed uncompressed digest is stable.
    with subprocess.Popen(
        ["/usr/lib/apt/apt-helper", "cat-file", path],
        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
    ) as reader:
        actual = hashlib.file_digest(reader.stdout, "sha256").hexdigest()
        if reader.wait() or actual != digest:
            raise Unavailable("A package index does not match the signed security release.")


def security_indexes(apt, report, now):
    expected = targets(apt, configured=True)
    available = targets(apt, configured=False)
    architectures = {item["Architecture"] for item in available.values()}
    if not expected or expected.keys() != available.keys() or not set(apt.get_architectures()) <= architectures:
        raise Unavailable("An enabled Ubuntu security component or architecture is missing.")

    indexes = {}
    previous = None
    for base in {base for base, _ in expected}:
        release = signed_release(apt, base)
        identity = (release["Date"], release.get("Valid-Until"), release["SHA256"])
        if previous is not None and previous != identity:
            raise Unavailable("The security mirrors have different index generations.")
        previous = identity
        date = parsedate_to_datetime(release["Date"])
        expires = date + timedelta(hours=48)
        if "Valid-Until" in release:
            expires = min(expires, parsedate_to_datetime(release["Valid-Until"]))
        report.update(indexDate=timestamp(date), indexExpiresAt=timestamp(expires))
        if date > now:
            raise Unavailable("The signed security index is dated in the future.")
        if expires <= now:
            report.update(state="stale", reason="The signed security index has expired.")
            return None

        hashes = {}
        for line in release["SHA256"].splitlines():
            if line.strip():
                digest, _, name = line.split()
                hashes[name] = digest
        for (source, name), item in available.items():
            if source != base:
                continue
            if item.get("Trusted") != "yes" or name not in hashes:
                raise Unavailable("APT cannot authenticate an enabled security index.")
            path = item["Filename"]
            verify_index(path, hashes[name])
            indexes[path] = item["Component"]
    return indexes


def candidates(apt, indexes):
    cache = apt.Cache(None)
    records = apt.PackageRecords(cache)
    if not indexes.keys() <= {item.filename for item in cache.file_list}:
        raise Unavailable("APT did not load every verified security index.")
    rows = {}
    for package in cache.packages:
        installed = package.current_ver
        if installed is None:
            continue
        candidate = cache.policy.get_candidate_ver(package)
        if candidate is None or apt.version_compare(candidate.ver_str, installed.ver_str) <= 0:
            continue
        sources = [entry for entry in candidate.file_list if not entry[0].not_source]
        security = [entry for entry in sources if entry[0].filename in indexes]
        if not security:
            continue
        # The same version may also appear in updates or a third-party repository.
        # Only one identical binary across the candidate's sources is unambiguous.
        hashes = set()
        for entry in sources:
            if not records.lookup(entry):
                raise Unavailable("APT could not read a candidate record.")
            hashes.add(records.sha256_hash)
        if len(hashes) != 1 or not re.fullmatch("[0-9a-f]{64}", digest := hashes.pop()):
            raise Unavailable("The candidate has missing or conflicting package digests.")
        key = (package.name, installed.arch)
        if (key in rows or not re.fullmatch("[a-z0-9][a-z0-9+.-]{1,254}", package.name)
                or not re.fullmatch("[a-z0-9-]{1,64}", installed.arch)
                or not all(re.fullmatch("[A-Za-z0-9.+:~-]{1,512}", v.ver_str) for v in (installed, candidate))):
            raise Unavailable("A package identity or version is ambiguous or invalid.")
        row = dict(
            name=package.name, architecture=installed.arch, installed=installed.ver_str,
            candidate=candidate.ver_str, origin="Ubuntu", suite=SUITE,
            component=indexes[security[0][0].filename], sha256=digest, eligibility="eligible",
        )
        if package.selected_state == apt.SELSTATE_HOLD:
            row.update(eligibility="held", reason="Held by dpkg")
        elif package.current_state != apt.CURSTATE_INSTALLED or candidate.arch != installed.arch:
            row.update(eligibility="blocked", reason="Incomplete installation or architecture change")
        rows[key] = row
        if len(rows) > 10_000:
            raise Unavailable("The local preview exceeds the package limit.")
    return [rows[key] for key in sorted(rows)]


def generation(paths):
    return [(info.st_dev, info.st_ino, info.st_ctime_ns) for info in map(os.stat, paths)]


def collect(report, now):
    import apt_pkg as apt

    apt.init()
    # Build policy in memory, respecting configured pins. Never write a binary cache.
    apt.config.set("Dir::Cache::pkgcache", "")
    apt.config.set("Dir::Cache::srcpkgcache", "")
    status = Path(apt.config.find_file("Dir::State::status"))
    lists = Path(apt.config.find_dir("Dir::State::lists"))
    if not status.stat().st_size:
        raise Unavailable("The installed package database is empty.")
    paths = [status, lists]
    before = generation(paths)
    indexes = security_indexes(apt, report, now)
    if indexes is None:
        return
    rows = candidates(apt, indexes)
    if before != generation(paths):
        raise Unavailable("APT or dpkg changed during collection. Try again.")
    report.update(state="complete", updates=rows, reason="Security updates available." if rows else "No applicable security updates.")


def assess(now):
    report = dict(
        localPreview=True, schemaRevision="brewmdm.native-updates/v1",
        observationId=str(uuid.uuid4()), observedAt=timestamp(now),
        distribution=None, release=None, architecture=platform.machine(), ecosystem="deb",
        indexDate=None, indexExpiresAt=None, rebootRequired=None, observations=[],
    )
    try:
        system = platform.freedesktop_os_release()
        report.update(distribution=system["ID"], release=system.get("VERSION_ID"))
        if (report["distribution"], report["release"]) != ("ubuntu", "24.04"):
            report.update(state="unsupported", reason="Only Ubuntu 24.04 is supported.")
        elif os.geteuid() == 0:
            raise Unavailable("Run brewmdm updates as an unprivileged user.")
        else:
            report["architecture"] = output("/usr/bin/dpkg", "--print-architecture").decode().strip()
            try:
                os.stat("/run/reboot-required")
                report["rebootRequired"] = True
            except FileNotFoundError:
                report["rebootRequired"] = False
            except OSError:
                pass
            collect(report, now)
    except Unavailable as error:
        report.update(state="failed", reason=str(error))
    except Exception:
        # APT errors can contain repository addresses and local configuration.
        report.update(state="failed", reason="Cannot read the system, dpkg status or APT indexes.")
    if len(json.dumps(report)) + 1 > 4 * 1024 * 1024:
        report.pop("updates", None)
        report.update(state="failed", reason="The local preview exceeds the size limit.")
    return report


def main(arguments):
    if arguments == ["--help"]:
        print(HELP)
        return 0
    if arguments not in ([], ["--json"]):
        print(HELP, file=sys.stderr)
        return 2
    return display(assess(datetime.now(timezone.utc)), bool(arguments))


def display(report, as_json):
    if as_json:
        print(json.dumps(report))
    else:
        print("Ubuntu security updates (local preview) —", report["state"])
        print(report["distribution"], report["release"], report["architecture"], "at", report["observedAt"])
        if report["indexDate"]:
            print("Security index from", report["indexDate"], "expires", report["indexExpiresAt"])
        print(report["reason"])
        for row in report.get("updates", []):
            print(f"{row['name']}:{row['architecture']}  {row['installed']} -> {row['candidate']}  {row.get('reason', 'eligible')}")
    if report["state"] == "complete":
        return 10 if report["updates"] else 0
    return {"failed": 1, "stale": 3, "unsupported": 4}[report["state"]]


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
