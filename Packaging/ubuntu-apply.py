"""Root Ubuntu 24.04 security update applier invoked only by brewmdm-ubuntu-updater."""

import hashlib
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from email.utils import parsedate_to_datetime
from pathlib import Path

SUITE = "noble-security"
KEYRING = "/usr/share/keyrings/ubuntu-archive-keyring.gpg"
LOCK_FRONTEND = "/var/lib/dpkg/lock-frontend"
LOCK_DPKG = "/var/lib/dpkg/lock"
LOCK_ARCHIVES = "/var/cache/apt/archives/lock"
REBOOT_REQUIRED = "/run/reboot-required"


class Refusal(Exception):
    """A pre-commit refusal or temporary unavailability with a closed protocol reason."""

    def __init__(self, outcome, reason):
        super().__init__(reason)
        self.outcome = outcome
        self.reason = reason


def read_reboot_required(path=REBOOT_REQUIRED):
    try:
        os.stat(path)
        return True
    except FileNotFoundError:
        return False
    except OSError:
        return None


def _output(*args):
    return subprocess.check_output(args, stderr=subprocess.DEVNULL, timeout=60)


def _index_targets(apt, configured):
    args = ["--no-release-info"] if configured else []
    data = _output("/usr/bin/apt-get", "indextargets", *args, "Created-By: Packages", f"Release: {SUITE}")
    result = {}
    for paragraph in data.decode().strip().split("\n\n"):
        if not paragraph:
            continue
        item = apt.TagSection(paragraph + "\n\n")
        if item["Architecture"] != "all":
            result[item["Base-URI"], item["MetaKey"]] = item
    return result


def _signed_release(apt, base, keyring=KEYRING):
    path = Path(apt.config.find_dir("Dir::State::lists")) / apt.uri_to_filename(base + "InRelease")
    try:
        data = _output("/usr/bin/gpgv", "--keyring", keyring, "--output", "-", path)
    except (subprocess.CalledProcessError, OSError) as error:
        raise Refusal("refused", "index-untrusted") from error
    release = apt.TagSection(data.decode() + "\n")
    if (release["Origin"], release["Suite"], release["Codename"], release["Version"]) != ("Ubuntu", SUITE, "noble", "24.04"):
        raise Refusal("refused", "index-untrusted")
    return release


def _verify_index_digest(path, digest):
    try:
        with subprocess.Popen(
            ["/usr/lib/apt/apt-helper", "cat-file", path],
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
        ) as reader:
            actual = hashlib.file_digest(reader.stdout, "sha256").hexdigest()
            if reader.wait() or actual != digest:
                raise Refusal("refused", "index-untrusted")
    except Refusal:
        raise
    except OSError as error:
        raise Refusal("refused", "index-untrusted") from error


def parse_utc_timestamp(text):
    if not isinstance(text, str) or not text.endswith("Z"):
        raise Refusal("refused", "stale-index")
    try:
        return datetime.fromisoformat(text.replace("Z", "+00:00")).astimezone(timezone.utc)
    except ValueError as error:
        raise Refusal("refused", "stale-index") from error


def verify_security_indexes(
    apt,
    now,
    plan_index_expires_at,
    targets_fn=_index_targets,
    release_fn=_signed_release,
    verify_index_fn=_verify_index_digest,
):
    plan_expiry = parse_utc_timestamp(plan_index_expires_at)
    if plan_expiry <= now:
        raise Refusal("refused", "stale-index")

    try:
        expected = targets_fn(apt, True)
        available = targets_fn(apt, False)
    except Exception as error:
        raise Refusal("refused", "index-untrusted") from error

    architectures = {item["Architecture"] for item in available.values()}
    if not expected or expected.keys() != available.keys() or not set(apt.get_architectures()) <= architectures:
        raise Refusal("refused", "index-untrusted")

    indexes = {}
    previous = None
    for base in sorted({base for base, _ in expected}):
        release = release_fn(apt, base)
        identity = (release["Date"], release.get("Valid-Until"), release["SHA256"])
        if previous is not None and previous != identity:
            raise Refusal("refused", "index-untrusted")
        previous = identity
        date = parsedate_to_datetime(release["Date"]).astimezone(timezone.utc)
        expires = date + timedelta(hours=48)
        if "Valid-Until" in release:
            expires = min(expires, parsedate_to_datetime(release["Valid-Until"]).astimezone(timezone.utc))
        if date > now:
            raise Refusal("refused", "index-untrusted")
        if expires <= now:
            raise Refusal("refused", "stale-index")

        hashes = {}
        for line in release["SHA256"].splitlines():
            if line.strip():
                digest, _, name = line.split()
                hashes[name] = digest
        for (source, name), item in available.items():
            if source != base:
                continue
            if item.get("Trusted") != "yes" or name not in hashes:
                raise Refusal("refused", "index-untrusted")
            path = item["Filename"]
            verify_index_fn(path, hashes[name])
            indexes[path] = item["Component"]
    return indexes


def acquire_locks(apt, frontend_path=LOCK_FRONTEND, archives_path=LOCK_ARCHIVES, dpkg_path=LOCK_DPKG):
    fds = {}
    for key, path in (("frontend", frontend_path), ("archives", archives_path), ("dpkg", dpkg_path)):
        try:
            fd = apt.get_lock(path, False)
        except Exception as error:
            release_locks(fds)
            raise Refusal("unavailable", "package-lock-busy") from error
        if fd < 0:
            release_locks(fds)
            raise Refusal("unavailable", "package-lock-busy")
        fds[key] = fd
    return fds


def release_locks(fds, keys=None):
    target_keys = list(fds.keys()) if keys is None else list(keys)
    for key in target_keys:
        fd = fds.pop(key, None)
        if fd is not None and fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


def lookup_package(cache, name, architecture):
    try:
        return cache[name, architecture]
    except KeyError:
        pass
    for pkg in cache.packages:
        if pkg.name == name and pkg.architecture == architecture:
            return pkg
        if pkg.name == name and pkg.current_ver is not None and pkg.current_ver.arch == architecture:
            return pkg
    return None


def _candidate_security_digest(records, version, indexes, expected_component):
    sources = [entry for entry in version.file_list if not entry[0].not_source]
    security = [entry for entry in sources if entry[0].filename in indexes]
    if not security:
        return None
    if not any(indexes[entry[0].filename] == expected_component for entry in security):
        return None
    hashes = set()
    for entry in sources:
        if not records.lookup(entry):
            return None
        hashes.add(records.sha256_hash)
    if len(hashes) != 1:
        return None
    digest = hashes.pop()
    if not re.fullmatch("[0-9a-f]{64}", digest):
        return None
    return digest


def _version_in_security(version_list, target_version, target_arch, indexes):
    for ver in version_list:
        if ver.ver_str != target_version or ver.arch != target_arch:
            continue
        if any(not entry[0].not_source and entry[0].filename in indexes for entry in ver.file_list):
            return True
    return False


def build_package_outcomes(plan_packages, observed_before, observed_after, status_map):
    outcomes = []
    for entry in plan_packages:
        key = (entry["name"], entry["architecture"])
        outcomes.append(
            dict(
                name=entry["name"],
                architecture=entry["architecture"],
                expectedInstalled=entry["installed"],
                expectedCandidate=entry["candidate"],
                observedBefore=observed_before.get(key),
                observedAfter=observed_after.get(key),
                status=status_map[key],
            )
        )
    return outcomes


def _dpkg_audit_clean():
    try:
        completed = subprocess.run(
            ["/usr/bin/dpkg", "--audit"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            timeout=60,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return completed.returncode == 0 and not completed.stdout.strip() and not completed.stderr.strip()


def verify_and_stage_plan(apt, cache, depcache, records, indexes, plan_packages, audit_fn=_dpkg_audit_clean):
    if not indexes.keys() <= {item.filename for item in cache.file_list}:
        raise Refusal("refused", "index-untrusted")

    observed_before = {}
    planned_pkgs = []
    for entry in plan_packages:
        key = (entry["name"], entry["architecture"])
        pkg = lookup_package(cache, entry["name"], entry["architecture"])
        observed_before[key] = pkg.current_ver.ver_str if (pkg is not None and pkg.current_ver is not None) else None
        planned_pkgs.append((entry, pkg))

    if all(
        pkg is not None
        and pkg.current_state == apt.CURSTATE_INSTALLED
        and pkg.inst_state == apt.INSTSTATE_OK
        and pkg.current_ver is not None
        and pkg.current_ver.ver_str == entry["candidate"]
        and pkg.current_ver.arch == entry["architecture"]
        for entry, pkg in planned_pkgs
    ):
        return "already-installed", observed_before, planned_pkgs

    for entry, pkg in planned_pkgs:
        if pkg is None:
            raise Refusal("refused", "installed-version-changed")
        if pkg.selected_state == apt.SELSTATE_HOLD:
            raise Refusal("refused", "package-held")
        if (
            pkg.current_state != apt.CURSTATE_INSTALLED
            or pkg.inst_state != apt.INSTSTATE_OK
            or pkg.current_ver is None
            or pkg.current_ver.ver_str != entry["installed"]
            or pkg.current_ver.arch != entry["architecture"]
        ):
            raise Refusal("refused", "installed-version-changed")

    # Refuse before download or commit if any unrelated package has pending dpkg configuration
    # or an unclean install state (pm.do_install() runs `dpkg --configure --pending`).
    clean_states = (apt.CURSTATE_NOT_INSTALLED, apt.CURSTATE_INSTALLED, apt.CURSTATE_CONFIG_FILES)
    for pkg in cache.packages:
        if pkg.current_state not in clean_states or pkg.inst_state != apt.INSTSTATE_OK:
            raise Refusal("refused", "plan-changed")
    if not audit_fn():
        raise Refusal("refused", "plan-changed")

    for entry, pkg in planned_pkgs:

        policy_cand = cache.policy.get_candidate_ver(pkg)
        dep_cand = depcache.get_candidate_ver(pkg)

        if (
            policy_cand is not None
            and policy_cand.ver_str == entry["candidate"]
            and policy_cand.arch == entry["architecture"]
            and (
                dep_cand is None
                or dep_cand.ver_str != entry["candidate"]
                or dep_cand.arch != entry["architecture"]
                or not depcache.is_upgradable(pkg)
            )
        ):
            raise Refusal("refused", "package-phased-or-pinned")

        if dep_cand is None:
            if _version_in_security(pkg.version_list, entry["candidate"], entry["architecture"], indexes):
                raise Refusal("refused", "package-phased-or-pinned")
            raise Refusal("refused", "candidate-changed")

        if dep_cand.ver_str != entry["candidate"] or dep_cand.arch != entry["architecture"]:
            if _version_in_security(pkg.version_list, entry["candidate"], entry["architecture"], indexes):
                if apt.version_compare(dep_cand.ver_str, entry["installed"]) <= 0:
                    raise Refusal("refused", "package-phased-or-pinned")
            raise Refusal("refused", "candidate-changed")

        cmp_ver = apt.version_compare(dep_cand.ver_str, entry["installed"])
        if cmp_ver < 0:
            raise Refusal("refused", "downgrade-in-plan")
        if cmp_ver == 0:
            raise Refusal("refused", "candidate-changed")

        digest = _candidate_security_digest(records, dep_cand, indexes, entry["component"])
        if digest != entry["sha256"]:
            raise Refusal("refused", "candidate-changed")

    auto_flags = [(pkg, entry["selection"], depcache.is_auto_installed(pkg)) for entry, pkg in planned_pkgs]
    try:
        for entry, pkg in planned_pkgs:
            depcache.mark_install(pkg, True, entry["selection"] == "requested")
        for pkg, selection, was_auto in auto_flags:
            if selection == "linked" or was_auto:
                depcache.mark_auto(pkg, was_auto)
        resolver = apt.ProblemResolver(depcache)
        for _, pkg in planned_pkgs:
            resolver.protect(pkg)
        resolver.resolve()
    except Exception as error:
        raise Refusal("refused", "plan-changed") from error

    if depcache.del_count != 0:
        raise Refusal("refused", "removal-in-plan")

    upgraded = set()
    for pkg in cache.packages:
        if depcache.marked_delete(pkg):
            raise Refusal("refused", "removal-in-plan")
        if depcache.marked_downgrade(pkg):
            raise Refusal("refused", "downgrade-in-plan")
        if pkg.current_ver is None:
            if depcache.marked_install(pkg):
                raise Refusal("refused", "plan-changed")
            continue
        if depcache.marked_upgrade(pkg):
            cand = depcache.get_candidate_ver(pkg)
            if cand is None:
                raise Refusal("refused", "plan-changed")
            upgraded.add((pkg.name, pkg.current_ver.arch, cand.ver_str))

    if depcache.broken_count != 0 or depcache.inst_count != len(upgraded):
        raise Refusal("refused", "plan-changed")

    expected_set = {(entry["name"], entry["architecture"], entry["candidate"]) for entry in plan_packages}
    if upgraded != expected_set:
        raise Refusal("refused", "plan-changed")

    return "ready", observed_before, planned_pkgs


def verify_archive_hashes(plan_packages, downloaded_paths):
    expected_keys = {(entry["name"], entry["architecture"]) for entry in plan_packages}
    if set(downloaded_paths.keys()) != expected_keys:
        raise Refusal("refused", "archive-hash-mismatch")
    for entry in plan_packages:
        key = (entry["name"], entry["architecture"])
        path = Path(downloaded_paths[key])
        if not path.is_file() or path.is_symlink():
            raise Refusal("refused", "archive-hash-mismatch")
        try:
            with path.open("rb") as handle:
                actual = hashlib.file_digest(handle, "sha256").hexdigest()
        except OSError as error:
            raise Refusal("refused", "archive-hash-mismatch") from error
        if actual != entry["sha256"]:
            raise Refusal("refused", "archive-hash-mismatch")


def _extract_item_package_key(item, plan_packages):
    desc = getattr(item, "desc_uri", "") or ""
    dest = Path(getattr(item, "destfile", "") or "").name
    for entry in plan_packages:
        prefix = f"{entry['name']}_"
        suffix = f"_{entry['architecture']}.deb"
        if dest.startswith(prefix) and dest.endswith(suffix):
            return (entry["name"], entry["architecture"])
    name_matches = [
        (entry["name"], entry["architecture"])
        for entry in plan_packages
        if dest.startswith(f"{entry['name']}_") and dest.endswith(".deb")
    ]
    if len(name_matches) == 1:
        return name_matches[0]
    desc_matches = [
        (entry["name"], entry["architecture"])
        for entry in plan_packages
        if f"/{entry['name']}_" in desc and desc.endswith(f"_{entry['architecture']}.deb")
    ]
    if len(desc_matches) == 1:
        return desc_matches[0]
    return None


def fetch_and_verify_archives(apt, depcache, records, plan_packages, acquire=None, source_list=None, package_manager=None):
    if acquire is None:
        acquire = apt.Acquire()
    if source_list is None:
        source_list = apt.SourceList()
        source_list.read_main_list()
    if package_manager is None:
        package_manager = apt.PackageManager(depcache)

    try:
        package_manager.get_archives(acquire, source_list, records)
        result = acquire.run()
    except Exception as error:
        raise Refusal("refused", "download-failed") from error

    if result != acquire.RESULT_CONTINUE:
        raise Refusal("refused", "download-failed")

    downloaded_paths = {}
    for item in acquire.items:
        if item.status != item.STAT_DONE:
            raise Refusal("refused", "download-failed")
        key = _extract_item_package_key(item, plan_packages)
        if key is None or key in downloaded_paths:
            raise Refusal("refused", "archive-hash-mismatch")
        downloaded_paths[key] = item.destfile

    verify_archive_hashes(plan_packages, downloaded_paths)
    return package_manager


def observe_packages(apt, cache, plan_packages):
    observed = {}
    installed_ok = {}
    for entry in plan_packages:
        key = (entry["name"], entry["architecture"])
        pkg = lookup_package(cache, entry["name"], entry["architecture"])
        if pkg is not None and pkg.current_ver is not None:
            observed[key] = pkg.current_ver.ver_str
            installed_ok[key] = (
                pkg.current_state == apt.CURSTATE_INSTALLED
                and pkg.current_ver.arch == entry["architecture"]
            )
        else:
            observed[key] = None
            installed_ok[key] = False
    return observed, installed_ok


def classify_post_commit(install_result, result_completed, plan_packages, observed_before, observed_after, installed_ok):
    status_map = {}
    all_upgraded = True
    for entry in plan_packages:
        key = (entry["name"], entry["architecture"])
        after_ver = observed_after.get(key)
        is_clean = installed_ok.get(key, False)
        if is_clean and after_ver == entry["candidate"]:
            status_map[key] = "upgraded"
        elif is_clean and after_ver == entry["installed"]:
            status_map[key] = "unchanged"
            all_upgraded = False
        else:
            status_map[key] = "failed"
            all_upgraded = False
    outcome = "succeeded" if (install_result == result_completed and all_upgraded) else "failed"
    exit_code = int(install_result) if isinstance(install_result, int) and 0 <= int(install_result) <= 255 else None
    return outcome, exit_code, build_package_outcomes(plan_packages, observed_before, observed_after, status_map)


def inspect_only(apt, plan_packages, reboot_path=REBOOT_REQUIRED):
    cache = apt.Cache(None)
    observed, installed_ok = observe_packages(apt, cache, plan_packages)
    rows = {}
    for entry in plan_packages:
        key = (entry["name"], entry["architecture"])
        rows[f"{entry['name']}:{entry['architecture']}"] = {
            "version": observed[key],
            "installed": installed_ok[key],
        }
    return {
        "phase": "inspect",
        "rebootRequired": read_reboot_required(reboot_path),
        "observed": rows,
    }


def apply_plan(
    apt,
    plan,
    now,
    emit,
    await_proceed,
    reboot_path=REBOOT_REQUIRED,
    lock_fn=acquire_locks,
    index_fn=verify_security_indexes,
    fetch_fn=fetch_and_verify_archives,
    open_cache_fn=None,
    audit_fn=_dpkg_audit_clean,
):
    plan_packages = plan["packages"]
    reboot_before = read_reboot_required(reboot_path)
    observed_before = {(entry["name"], entry["architecture"]): None for entry in plan_packages}
    locks = {}

    def refusal_payload(outcome, reason):
        status_map = {(entry["name"], entry["architecture"]): "unchanged" for entry in plan_packages}
        return {
            "phase": "result",
            "outcome": outcome,
            "refusalReason": reason,
            "rebootRequiredBefore": reboot_before,
            "rebootRequiredAfter": read_reboot_required(reboot_path),
            "dpkgExitCode": None,
            "packages": build_package_outcomes(plan_packages, observed_before, observed_before, status_map),
        }

    try:
        locks = lock_fn(apt)
        reboot_before = read_reboot_required(reboot_path)
        indexes = index_fn(apt, now, plan["indexExpiresAt"])
        cache = open_cache_fn() if open_cache_fn is not None else apt.Cache(None)
        depcache = apt.DepCache(cache)
        records = apt.PackageRecords(cache)

        stage, observed_before, _ = verify_and_stage_plan(
            apt, cache, depcache, records, indexes, plan_packages, audit_fn=audit_fn
        )
        if stage == "already-installed":
            status_map = {(entry["name"], entry["architecture"]): "already-installed" for entry in plan_packages}
            return {
                "phase": "result",
                "outcome": "already-installed",
                "refusalReason": None,
                "rebootRequiredBefore": reboot_before,
                "rebootRequiredAfter": read_reboot_required(reboot_path),
                "dpkgExitCode": None,
                "packages": build_package_outcomes(plan_packages, observed_before, observed_before, status_map),
            }

        package_manager = fetch_fn(apt, depcache, records, plan_packages)

        emit(
            {
                "phase": "ready-to-commit",
                "rebootRequiredBefore": reboot_before,
                "observedBefore": {f"{k[0]}:{k[1]}": v for k, v in observed_before.items()},
            }
        )
        if not await_proceed():
            return None

        apt.config.clear("DPkg::Options")
        apt.config.set("DPkg::Options::", "--force-confdef")
        apt.config.set("DPkg::Options::", "--force-confold")
        os.environ["DPKG_FRONTEND_LOCKED"] = "true"
        release_locks(locks, keys=["dpkg"])

        install_result = package_manager.do_install()
        reboot_after = read_reboot_required(reboot_path)
        post_cache = open_cache_fn() if open_cache_fn is not None else apt.Cache(None)
        observed_after, installed_ok = observe_packages(apt, post_cache, plan_packages)
        outcome, exit_code, package_outcomes = classify_post_commit(
            install_result,
            package_manager.RESULT_COMPLETED,
            plan_packages,
            observed_before,
            observed_after,
            installed_ok,
        )
        return {
            "phase": "result",
            "outcome": outcome,
            "refusalReason": None,
            "rebootRequiredBefore": reboot_before,
            "rebootRequiredAfter": reboot_after,
            "dpkgExitCode": exit_code,
            "packages": package_outcomes,
        }
    except Refusal as refusal:
        return refusal_payload(refusal.outcome, refusal.reason)
    finally:
        release_locks(locks)


def main(arguments):
    if arguments not in ([], ["--inspect-only"]):
        return 2

    # Keep protocol output isolated on a CLOEXEC duplicate of stdout so dpkg output never corrupts it.
    proto_fd = os.dup(1)
    os.set_inheritable(proto_fd, False)
    os.dup2(2, 1)
    proto_out = os.fdopen(proto_fd, "w", encoding="utf-8")

    def emit(obj):
        proto_out.write(json.dumps(obj, sort_keys=True) + "\n")
        proto_out.flush()

    def await_proceed():
        line = sys.stdin.readline()
        if not line:
            return False
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            return False
        return msg == {"proceed": True}

    try:
        raw_plan = sys.stdin.readline()
        if not raw_plan:
            return 2
        plan = json.loads(raw_plan)
    except (OSError, json.JSONDecodeError):
        return 2

    import apt_pkg as apt

    apt.init()
    apt.config.set("Dir::Cache::pkgcache", "")
    apt.config.set("Dir::Cache::srcpkgcache", "")
    apt.config.set("APT::Get::Always-Include-Phased-Updates", "false")

    if arguments == ["--inspect-only"]:
        emit(inspect_only(apt, plan["packages"]))
        return 0

    result = apply_plan(apt, plan, datetime.now(timezone.utc), emit, await_proceed)
    if result is None:
        return 1
    emit(result)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
