"""Unit tests for the Ubuntu 24.04 security update solver, root applier refusals, and packaging limits."""

import hashlib
import os
import re
import runpy
import tempfile
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from types import SimpleNamespace


_SCRIPT_PARENTS = Path(__file__).resolve().parents
REPO_ROOT = _SCRIPT_PARENTS[2] if len(_SCRIPT_PARENTS) > 2 else None


def _resolve_script(name):
    candidates = []
    if REPO_ROOT is not None:
        candidates.append(REPO_ROOT / "Packaging" / name)
    candidates.append(Path("/usr/lib/brewmdm") / name)
    candidates.append(Path("/usr/libexec/brewmdm") / name)
    candidates.append(Path(__file__).resolve().parent / name)
    for path in candidates:
        if path.is_file():
            return path
    raise FileNotFoundError(f"Could not locate {name} in {candidates}")


UPDATES_PATH = _resolve_script("updates.py")
APPLY_PATH = _resolve_script("ubuntu-apply.py")

UPDATES = runpy.run_path(str(UPDATES_PATH))
APPLY = runpy.run_path(str(APPLY_PATH))

SHA_JQ = "a" * 64
SHA_LIBJQ = "b" * 64
SHA_OTHER = "c" * 64
INDEX_FILE = "/var/lib/apt/lists/security.ubuntu.com_ubuntu_dists_noble-security_main_binary-amd64_Packages"
NOW = datetime(2026, 12, 28, 12, 0, 0, tzinfo=timezone.utc)


class FakePackageFile:
    def __init__(self, filename, not_source=False):
        self.filename = filename
        self.not_source = not_source


class FakeVersion:
    def __init__(self, ver_str, arch="amd64", filename=INDEX_FILE, sha256=SHA_JQ, depends_list=None):
        self.ver_str = ver_str
        self.arch = arch
        self.file_list = [(FakePackageFile(filename), 0)]
        self.sha256 = sha256
        self.depends_list = depends_list or {}


class FakePackage:
    def __init__(
        self,
        name,
        arch="amd64",
        installed=None,
        candidate=None,
        held=False,
        incomplete=False,
        auto_installed=False,
        versions=None,
        current_state=None,
        inst_state=0,
    ):
        self.name = name
        self.architecture = arch
        self.current_ver = FakeVersion(installed, arch=arch) if installed is not None else None
        self.policy_candidate = candidate
        self.dep_candidate = candidate
        self.selected_state = 2 if held else 1
        if current_state is not None:
            self.current_state = current_state
        elif incomplete:
            self.current_state = 1
        elif installed is None:
            self.current_state = 0
        else:
            self.current_state = 6
        self.inst_state = inst_state
        self.auto_installed = auto_installed
        self.version_list = list(versions or ([candidate] if candidate is not None else []))


class FakePolicy:
    def get_candidate_ver(self, pkg):
        return pkg.policy_candidate


class FakeCache:
    def __init__(self, packages, index_files=(INDEX_FILE,)):
        self.packages = list(packages)
        self.policy = FakePolicy()
        self.file_list = [FakePackageFile(f) for f in index_files]
        self._by_key = {(pkg.name, pkg.architecture): pkg for pkg in self.packages}

    def __getitem__(self, key):
        return self._by_key[key]


class FakeRecords:
    def __init__(self, digests):
        self._digests = digests
        self.sha256_hash = ""

    def lookup(self, entry):
        filename = entry[0].filename
        if filename not in self._digests:
            return False
        self.sha256_hash = self._digests[filename]
        return True


class FakeDepCache:
    def __init__(self, cache, behavior=None):
        self.cache = cache
        self.behavior = behavior or {}
        self.init_calls = 0
        self.reset()

    def reset(self):
        self.upgraded = set()
        self.installed_new = set()
        self.deleted = set()
        self.downgraded = set()
        self.broken_count = 0
        self.marked_auto_calls = []

    def init(self, /):
        self.init_calls += 1
        self.reset()

    def mark_keep(self, pkg, /):
        self.upgraded.discard(pkg.name)
        self.installed_new.discard(pkg.name)
        self.deleted.discard(pkg.name)
        self.downgraded.discard(pkg.name)

    def get_candidate_ver(self, pkg, /):
        return pkg.dep_candidate

    def is_upgradable(self, pkg, /):
        if pkg.name in self.behavior.get("phased", set()):
            return False
        return pkg.dep_candidate is not None and pkg.current_ver is not None

    def is_auto_installed(self, pkg, /):
        return pkg.auto_installed

    def mark_auto(self, pkg, auto, /):
        pkg.auto_installed = auto
        self.marked_auto_calls.append((pkg.name, auto))

    def mark_install(self, pkg, auto_inst=True, from_user=True, /):
        if self.behavior.get("raise_on_mark"):
            raise RuntimeError("solver boom")
        if pkg.name in self.behavior.get("no_upgrade", set()):
            self.broken_count = self.behavior.get("broken_count", 0)
            return
        self.upgraded.add(pkg.name)
        for extra in self.behavior.get("extra_upgrades", {}).get(pkg.name, []):
            self.upgraded.add(extra)
        for new_pkg in self.behavior.get("new_installs", {}).get(pkg.name, []):
            self.installed_new.add(new_pkg)
        for removed in self.behavior.get("removals", {}).get(pkg.name, []):
            self.deleted.add(removed)
        for down in self.behavior.get("downgrades", {}).get(pkg.name, []):
            self.downgraded.add(down)
        self.broken_count = self.behavior.get("broken_count", 0)

    @property
    def del_count(self):
        return len(self.deleted)

    @property
    def inst_count(self):
        return len(self.upgraded) + len(self.installed_new) + len(self.downgraded)

    def marked_delete(self, pkg, /):
        return pkg.name in self.deleted

    def marked_downgrade(self, pkg, /):
        return pkg.name in self.downgraded

    def marked_install(self, pkg, /):
        return pkg.name in self.installed_new

    def marked_upgrade(self, pkg, /):
        return pkg.name in self.upgraded


class FakeActionGroup:
    def __init__(self, depcache):
        self.depcache = depcache
        self.released = False

    def release(self):
        self.released = True


class FakeProblemResolver:
    def __init__(self, depcache):
        self.depcache = depcache

    def protect(self, _pkg, /):
        pass

    def resolve(self, fix_broken=True, /):
        pass


class FakeConfig:
    def __init__(self):
        self.values = {}

    def clear(self, key):
        self.values[key] = []

    def set(self, key, value):
        self.values.setdefault(key, []).append(value)


def make_fake_apt(behavior=None, records_map=None, lock_fail_on=None):
    behavior = behavior or {}
    records_map = records_map or {INDEX_FILE: SHA_JQ}
    lock_calls = []

    def version_compare(left, right):
        if left == right:
            return 0
        return 1 if left > right else -1

    def get_lock(path, _errors=False):
        lock_calls.append(path)
        if lock_fail_on == path:
            return -1
        return os.dup(0)

    apt = SimpleNamespace(
        SELSTATE_HOLD=2,
        CURSTATE_NOT_INSTALLED=0,
        CURSTATE_UNPACKED=1,
        CURSTATE_HALF_CONFIGURED=2,
        CURSTATE_HALF_INSTALLED=4,
        CURSTATE_CONFIG_FILES=5,
        CURSTATE_INSTALLED=6,
        INSTSTATE_OK=0,
        INSTSTATE_REINSTREQ=1,
        config=FakeConfig(),
        version_compare=version_compare,
        get_lock=get_lock,
        DepCache=lambda cache: FakeDepCache(cache, behavior=behavior),
        ActionGroup=FakeActionGroup,
        PackageRecords=lambda _cache: FakeRecords(records_map),
        ProblemResolver=FakeProblemResolver,
        lock_calls=lock_calls,
    )
    return apt


def make_plan_entry(
    name="jq",
    arch="amd64",
    installed="1.7.1-3build1",
    candidate="1.7.1-3ubuntu0.24.04.1",
    component="main",
    sha256=SHA_JQ,
    selection="requested",
):
    return {
        "name": name,
        "architecture": arch,
        "installed": installed,
        "candidate": candidate,
        "component": component,
        "sha256": sha256,
        "selection": selection,
    }


class SolverTests(unittest.TestCase):
    def _solve(self, packages, target_name="jq", behavior=None):
        apt = make_fake_apt(behavior=behavior)
        cache = FakeCache(packages)
        depcache = apt.DepCache(cache)
        eligible = {}
        held = set()
        for pkg in packages:
            if pkg.current_ver is None:
                continue
            if pkg.selected_state == apt.SELSTATE_HOLD:
                held.add((pkg.name, pkg.current_ver.arch))
            elif pkg.policy_candidate is not None and pkg.policy_candidate.file_list[0][0].filename == INDEX_FILE:
                eligible[(pkg.name, pkg.current_ver.arch)] = {
                    "name": pkg.name,
                    "architecture": pkg.current_ver.arch,
                    "candidate": pkg.policy_candidate.ver_str,
                }
        target = cache[target_name, "amd64"]
        row = eligible[target_name, "amd64"]
        installed = [pkg for pkg in packages if pkg.current_ver is not None]
        return UPDATES["solve_plan"](apt, depcache, target, row, eligible, held, installed)

    def test_single_ready_upgrade(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        status, reqs, reason = self._solve([jq])
        self.assertEqual((status, reqs, reason), ("ready", [], None))

    def test_linked_security_upgrade(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        libjq = FakePackage("libjq1", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1", sha256=SHA_LIBJQ))
        status, reqs, reason = self._solve([jq, libjq], behavior={"extra_upgrades": {"jq": ["libjq1"]}})
        self.assertEqual(status, "ready")
        self.assertEqual(reqs, [{"name": "libjq1", "architecture": "amd64"}])
        self.assertIsNone(reason)

    def test_phased_deferred(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        status, reqs, reason = self._solve([jq], behavior={"phased": {"jq"}})
        self.assertEqual((status, reqs, reason), ("blocked", [], "phased-deferred"))

    def test_requires_removal(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        old = FakePackage("obsolete", installed="1.0")
        status, reqs, reason = self._solve([jq, old], behavior={"removals": {"jq": ["obsolete"]}})
        self.assertEqual((status, reqs, reason), ("requires-additional-changes", [], "requires-removal"))

    def test_requires_downgrade(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        other = FakePackage("libfoo", installed="2.0", candidate=FakeVersion("1.9"))
        status, reqs, reason = self._solve([jq, other], behavior={"downgrades": {"jq": ["libfoo"]}})
        self.assertEqual((status, reqs, reason), ("requires-additional-changes", [], "requires-downgrade"))

    def test_requires_new_package(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        status, reqs, reason = self._solve([jq], behavior={"new_installs": {"jq": ["brand-new-dep"]}})
        self.assertEqual((status, reqs, reason), ("requires-additional-changes", [], "requires-new-package"))

    def test_requires_held_package(self):
        held_dep = FakePackage("libjq1", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"), held=True)
        jq_cand = FakeVersion(
            "1.7.1-3ubuntu0.24.04.1",
            depends_list={"Depends": [[SimpleNamespace(target_pkg=held_dep)]]},
        )
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=jq_cand)
        status, reqs, reason = self._solve([jq, held_dep], behavior={"no_upgrade": {"jq"}, "broken_count": 1})
        self.assertEqual((status, reqs, reason), ("requires-additional-changes", [], "requires-held-package"))

    def test_requires_non_security_package(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        other = FakePackage(
            "libother",
            installed="1.0",
            candidate=FakeVersion("1.1", filename="/var/lib/apt/lists/other_Packages", sha256=SHA_OTHER),
        )
        status, reqs, reason = self._solve([jq, other], behavior={"extra_upgrades": {"jq": ["libother"]}})
        self.assertEqual((status, reqs, reason), ("requires-additional-changes", [], "requires-non-security-package"))

    def test_solver_failed(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        status, reqs, reason = self._solve([jq], behavior={"raise_on_mark": True})
        self.assertEqual((status, reqs, reason), ("blocked", [], "solver-failed"))

    def test_candidates_reuses_depcache_without_reinit_per_ready_package(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"), auto_installed=True)
        libjq = FakePackage(
            "libjq1",
            installed="1.7.1-3build1",
            candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1", sha256=SHA_LIBJQ),
            auto_installed=True,
        )
        curl = FakePackage("curl", installed="8.5.0-2ubuntu10", candidate=FakeVersion("8.5.0-2ubuntu10.6"))
        created_depcaches = []
        created_groups = []
        apt = make_fake_apt(behavior={"extra_upgrades": {"jq": ["libjq1"]}})
        apt.Cache = lambda _progress: FakeCache([jq, libjq, curl])

        def make_depcache(cache):
            dc = FakeDepCache(cache, behavior={"extra_upgrades": {"jq": ["libjq1"]}})
            created_depcaches.append(dc)
            return dc

        def make_group(dc):
            group = FakeActionGroup(dc)
            created_groups.append(group)
            return group

        apt.DepCache = make_depcache
        apt.ActionGroup = make_group
        rows = UPDATES["candidates"](apt, {INDEX_FILE: "main"})
        by_name = {row["name"]: row for row in rows}
        self.assertEqual(by_name["jq"]["planStatus"], "ready")
        self.assertEqual(by_name["jq"]["requiredUpgrades"], [{"name": "libjq1", "architecture": "amd64"}])
        self.assertEqual(by_name["libjq1"]["planStatus"], "ready")
        self.assertEqual(by_name["curl"]["planStatus"], "ready")
        self.assertEqual(len(created_depcaches), 1)
        self.assertEqual(created_depcaches[0].init_calls, 1)
        self.assertEqual(created_depcaches[0].inst_count, 0)
        self.assertEqual(created_depcaches[0].del_count, 0)
        self.assertEqual(created_depcaches[0].broken_count, 0)
        self.assertTrue(all(group.released for group in created_groups))
        self.assertTrue(jq.auto_installed)
        self.assertTrue(libjq.auto_installed)

    def test_candidates_falls_back_to_full_reset_after_new_package_plan(self):
        broken_pkg = FakePackage("alpha", installed="1.0", candidate=FakeVersion("1.1"))
        clean_pkg = FakePackage("beta", installed="1.0", candidate=FakeVersion("1.1"))
        created_depcaches = []
        created_groups = []
        behavior = {"new_installs": {"alpha": ["brand-new-dep"]}}
        apt = make_fake_apt(behavior=behavior)
        apt.Cache = lambda _progress: FakeCache([broken_pkg, clean_pkg])

        def make_depcache(cache):
            dc = FakeDepCache(cache, behavior=behavior)
            created_depcaches.append(dc)
            return dc

        def make_group(dc):
            group = FakeActionGroup(dc)
            created_groups.append(group)
            return group

        apt.DepCache = make_depcache
        apt.ActionGroup = make_group
        rows = UPDATES["candidates"](apt, {INDEX_FILE: "main"})
        by_name = {row["name"]: row for row in rows}
        self.assertEqual(by_name["alpha"]["planStatus"], "requires-additional-changes")
        self.assertEqual(by_name["alpha"]["blockReason"], "requires-new-package")
        self.assertEqual(by_name["beta"]["planStatus"], "ready")
        self.assertEqual(created_depcaches[0].init_calls, 2)
        self.assertEqual(created_depcaches[0].inst_count, 0)
        self.assertTrue(all(group.released for group in created_groups))


class ApplierRefusalTests(unittest.TestCase):
    def _plan(self, packages=None, expires_delta=timedelta(hours=12)):
        return {
            "runId": "11111111-1111-4111-8111-111111111111",
            "indexExpiresAt": (NOW + expires_delta).strftime("%Y-%m-%dT%H:%M:%SZ"),
            "packages": packages if packages is not None else [make_plan_entry()],
        }

    def _run_apply(
        self,
        packages,
        plan=None,
        behavior=None,
        records_map=None,
        lock_fail_on=None,
        index_fn=None,
        fetch_fn=None,
        proceed=True,
        post_packages=None,
        install_result=0,
        reboot_before=False,
        reboot_after=False,
        audit_clean=True,
    ):
        plan = plan or self._plan()
        apt = make_fake_apt(behavior=behavior, records_map=records_map, lock_fail_on=lock_fail_on)
        caches = [FakeCache(packages), FakeCache(post_packages if post_packages is not None else packages)]
        cache_idx = {"value": 0}

        def open_cache():
            current = caches[min(cache_idx["value"], len(caches) - 1)]
            cache_idx["value"] += 1
            return current

        emitted = []
        do_install_called = {"value": 0}
        with tempfile.TemporaryDirectory() as tmp:
            reboot_file = Path(tmp) / "reboot-required"
            if reboot_before:
                reboot_file.write_text("*** System restart required ***\n")

            class FakePM:
                RESULT_COMPLETED = 0
                RESULT_FAILED = 1

                def do_install(self, status_fd=-1, /):
                    do_install_called["value"] += 1
                    if reboot_after:
                        reboot_file.write_text("*** System restart required ***\n")
                    elif reboot_file.exists():
                        reboot_file.unlink()
                    return install_result

            def default_index(_apt, _now, _exp):
                return {INDEX_FILE: "main"}

            def default_fetch(_apt, _depcache, _records, _plan_pkgs):
                return FakePM()

            result = APPLY["apply_plan"](
                apt,
                plan,
                NOW,
                emit=emitted.append,
                await_proceed=lambda: proceed,
                reboot_path=str(reboot_file),
                index_fn=index_fn or default_index,
                fetch_fn=fetch_fn or default_fetch,
                open_cache_fn=open_cache,
                audit_fn=lambda: audit_clean,
            )
            return result, emitted, do_install_called["value"], apt

    def test_lock_busy_returns_unavailable(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        result, emitted, calls, _ = self._run_apply([jq], lock_fail_on=APPLY["LOCK_FRONTEND"])
        self.assertEqual(result["outcome"], "unavailable")
        self.assertEqual(result["refusalReason"], "package-lock-busy")
        self.assertEqual(calls, 0)
        self.assertEqual(emitted, [])

    def test_stale_and_untrusted_index_refused(self):
        apt = SimpleNamespace(get_architectures=lambda: ["amd64"])
        with self.assertRaises(APPLY["Refusal"]) as ctx:
            APPLY["verify_security_indexes"](apt, NOW, "2026-12-28T11:59:59Z")
        self.assertEqual((ctx.exception.outcome, ctx.exception.reason), ("refused", "stale-index"))

        target = {
            ("http://security.ubuntu.com/ubuntu/", "main/binary-amd64/Packages"): {
                "Architecture": "amd64",
                "Component": "main",
                "Trusted": "yes",
                "Filename": INDEX_FILE,
            }
        }
        old_release = {
            "Date": "Fri, 25 Dec 2026 00:00:00 UTC",
            "SHA256": f"{'1' * 64} 100 main/binary-amd64/Packages\n",
        }
        with self.assertRaises(APPLY["Refusal"]) as ctx:
            APPLY["verify_security_indexes"](
                apt,
                NOW,
                "2026-12-29T00:00:00Z",
                targets_fn=lambda _a, _c: target,
                release_fn=lambda _a, _b: old_release,
                verify_index_fn=lambda _p, _d: None,
            )
        self.assertEqual(ctx.exception.reason, "stale-index")

        untrusted_target = {
            ("http://security.ubuntu.com/ubuntu/", "main/binary-amd64/Packages"): {
                "Architecture": "amd64",
                "Component": "main",
                "Trusted": "no",
                "Filename": INDEX_FILE,
            }
        }
        fresh_release = {
            "Date": "Mon, 28 Dec 2026 11:00:00 UTC",
            "SHA256": f"{'1' * 64} 100 main/binary-amd64/Packages\n",
        }
        with self.assertRaises(APPLY["Refusal"]) as ctx:
            APPLY["verify_security_indexes"](
                apt,
                NOW,
                "2026-12-29T00:00:00Z",
                targets_fn=lambda _a, _c: untrusted_target,
                release_fn=lambda _a, _b: fresh_release,
                verify_index_fn=lambda _p, _d: None,
            )
        self.assertEqual(ctx.exception.reason, "index-untrusted")

    def test_already_installed_skips_dpkg(self):
        jq = FakePackage("jq", installed="1.7.1-3ubuntu0.24.04.1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        result, emitted, calls, _ = self._run_apply([jq])
        self.assertEqual(result["outcome"], "already-installed")
        self.assertIsNone(result["refusalReason"])
        self.assertEqual(result["packages"][0]["status"], "already-installed")
        self.assertEqual(calls, 0)
        self.assertEqual(emitted, [])

    def test_held_package_refused(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"), held=True)
        result, _, calls, _ = self._run_apply([jq])
        self.assertEqual((result["outcome"], result["refusalReason"], calls), ("refused", "package-held", 0))

    def test_installed_version_changed_refused(self):
        jq = FakePackage("jq", installed="1.7.1-3build2", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        result, _, calls, _ = self._run_apply([jq])
        self.assertEqual((result["outcome"], result["refusalReason"], calls), ("refused", "installed-version-changed", 0))

    def test_phased_or_pinned_refused(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        result, _, calls, _ = self._run_apply([jq], behavior={"phased": {"jq"}})
        self.assertEqual((result["outcome"], result["refusalReason"], calls), ("refused", "package-phased-or-pinned", 0))

    def test_candidate_changed_refused(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.2"))
        result, _, calls, _ = self._run_apply([jq])
        self.assertEqual((result["outcome"], result["refusalReason"], calls), ("refused", "candidate-changed", 0))

        jq_same = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        result_hash, _, calls_hash, _ = self._run_apply([jq_same], records_map={INDEX_FILE: SHA_OTHER})
        self.assertEqual((result_hash["outcome"], result_hash["refusalReason"], calls_hash), ("refused", "candidate-changed", 0))

    def test_removal_downgrade_and_plan_changed_refused(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        other = FakePackage("libjq1", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))

        rem, _, c1, _ = self._run_apply([jq, other], behavior={"removals": {"jq": ["libjq1"]}})
        self.assertEqual((rem["outcome"], rem["refusalReason"], c1), ("refused", "removal-in-plan", 0))

        down, _, c2, _ = self._run_apply([jq, other], behavior={"downgrades": {"jq": ["libjq1"]}})
        self.assertEqual((down["outcome"], down["refusalReason"], c2), ("refused", "downgrade-in-plan", 0))

        extra, _, c3, _ = self._run_apply([jq, other], behavior={"extra_upgrades": {"jq": ["libjq1"]}})
        self.assertEqual((extra["outcome"], extra["refusalReason"], c3), ("refused", "plan-changed", 0))

        new_pkg, _, c4, _ = self._run_apply([jq], behavior={"new_installs": {"jq": ["unexpected-new"]}})
        self.assertEqual((new_pkg["outcome"], new_pkg["refusalReason"], c4), ("refused", "plan-changed", 0))

    def test_unrelated_pending_dpkg_configuration_refused(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        for label, extra in (
            ("unpacked", FakePackage("unrelated", installed="1.0", current_state=1)),
            ("half-configured", FakePackage("unrelated", installed="1.0", current_state=2)),
            ("half-installed", FakePackage("unrelated", installed="1.0", current_state=4)),
            ("triggers-pending", FakePackage("unrelated", installed="1.0", current_state=7)),
            ("reinstreq", FakePackage("unrelated", installed="1.0", current_state=6, inst_state=1)),
        ):
            with self.subTest(state=label):
                res, emitted, calls, _ = self._run_apply([jq, extra])
                self.assertEqual((res["outcome"], res["refusalReason"], calls), ("refused", "plan-changed", 0))
                self.assertEqual(emitted, [])

        # Even if cache states look clean, a non-clean dpkg --audit refuses before download/commit.
        audit_res, audit_emitted, audit_calls, _ = self._run_apply([jq], audit_clean=False)
        self.assertEqual((audit_res["outcome"], audit_res["refusalReason"], audit_calls), ("refused", "plan-changed", 0))
        self.assertEqual(audit_emitted, [])

        # Clean uninstalled (0) and config-files (5) states on unrelated packages are allowed.
        uninstalled = FakePackage("absent-pkg", installed=None, current_state=0)
        config_only = FakePackage("removed-rc", installed=None, current_state=5)
        after = FakePackage("jq", installed="1.7.1-3ubuntu0.24.04.1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        ok, _, ok_calls, _ = self._run_apply([jq, uninstalled, config_only], post_packages=[after, uninstalled, config_only])
        self.assertEqual((ok["outcome"], ok_calls), ("succeeded", 1))

    def test_archive_hash_mismatch_and_download_failed(self):
        with tempfile.TemporaryDirectory() as tmp:
            deb = Path(tmp) / "jq_1.7.1-3ubuntu0.24.04.1_amd64.deb"
            deb.write_bytes(b"corrupted-deb-bytes")
            with self.assertRaises(APPLY["Refusal"]) as ctx:
                APPLY["verify_archive_hashes"]([make_plan_entry()], {("jq", "amd64"): str(deb)})
            self.assertEqual(ctx.exception.reason, "archive-hash-mismatch")

            good_bytes = b"exact-deb-bytes"
            deb.write_bytes(good_bytes)
            good_sha = hashlib.sha256(good_bytes).hexdigest()
            APPLY["verify_archive_hashes"]([make_plan_entry(sha256=good_sha)], {("jq", "amd64"): str(deb)})

        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))

        def fail_download(_apt, _dc, _rec, _pkgs):
            raise APPLY["Refusal"]("refused", "download-failed")

        res, _, calls, _ = self._run_apply([jq], fetch_fn=fail_download)
        self.assertEqual((res["outcome"], res["refusalReason"], calls), ("refused", "download-failed", 0))

    def test_handshake_abort_stops_before_commit(self):
        jq = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        result, emitted, calls, _ = self._run_apply([jq], proceed=False)
        self.assertIsNone(result)
        self.assertEqual(len(emitted), 1)
        self.assertEqual(emitted[0]["phase"], "ready-to-commit")
        self.assertEqual(calls, 0)

    def test_successful_and_failed_commit_with_reboot_transition(self):
        before = FakePackage("jq", installed="1.7.1-3build1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        after = FakePackage("jq", installed="1.7.1-3ubuntu0.24.04.1", candidate=FakeVersion("1.7.1-3ubuntu0.24.04.1"))
        result, emitted, calls, apt = self._run_apply(
            [before], post_packages=[after], install_result=0, reboot_before=False, reboot_after=True,
        )
        self.assertEqual(calls, 1)
        self.assertEqual(emitted[0]["phase"], "ready-to-commit")
        self.assertEqual(result["outcome"], "succeeded")
        self.assertEqual(result["dpkgExitCode"], 0)
        self.assertEqual(result["rebootRequiredBefore"], False)
        self.assertEqual(result["rebootRequiredAfter"], True)
        self.assertEqual(result["packages"][0]["status"], "upgraded")
        self.assertEqual(apt.config.values["DPkg::Options::"], ["--force-confdef", "--force-confold"])

        failed, _, fail_calls, _ = self._run_apply([before], post_packages=[before], install_result=1)
        self.assertEqual(fail_calls, 1)
        self.assertEqual(failed["outcome"], "failed")
        self.assertEqual(failed["dpkgExitCode"], 1)
        self.assertEqual(failed["packages"][0]["status"], "unchanged")


class PackagingBoundaryTests(unittest.TestCase):
    def test_rpm_and_existing_service_boundaries(self):
        packaging = (REPO_ROOT / "Packaging") if REPO_ROOT is not None else None
        if packaging is None or not (packaging / "brewmdm.spec").is_file():
            self.skipTest("Packaging source tree not present in container venue")

        spec = (packaging / "brewmdm.spec").read_text(encoding="utf-8")
        for forbidden in ("brewmdm-ubuntu-updater", "ubuntu-apply.py", "ubuntu-updater.conf"):
            self.assertNotIn(forbidden, spec)

        signer = (packaging / "brewmdm-signer.service").read_text(encoding="utf-8")
        self.assertIn("CapabilityBoundingSet=\n", signer)
        self.assertIn("NoNewPrivileges=yes\n", signer)
        self.assertIn("PrivateNetwork=yes\n", signer)

        formula = (packaging / "brewmdm-formula.service").read_text(encoding="utf-8")
        self.assertIn("User=brewmdm-formula\n", formula)
        self.assertIn("CapabilityBoundingSet=\n", formula)
        self.assertIn("NoNewPrivileges=yes\n", formula)

        updater_service = (packaging / "brewmdm-ubuntu-updater.service").read_text(encoding="utf-8")
        self.assertIn("ProtectHome=yes\n", updater_service)
        self.assertIn("ReadOnlyPaths=/etc/brewmdm /var/lib/brewmdm /var/lib/brewmdm-identity\n", updater_service)
        self.assertIn("InaccessiblePaths=-/var/lib/brewmdm-identity/device-key.v1", updater_service)
        self.assertNotIn("RuntimeDirectory=", updater_service)
        for forbidden_cap in (
            "CAP_SYS_BOOT", "CAP_SYS_MODULE", "CAP_SYS_TIME", "CAP_SYS_ADMIN",
            "CAP_SYS_RAWIO", "CAP_NET_ADMIN", "CAP_BPF", "CAP_PERFMON",
        ):
            self.assertNotIn(forbidden_cap, updater_service)

        updater_socket = (packaging / "brewmdm-ubuntu-updater.socket").read_text(encoding="utf-8")
        self.assertIn("After=systemd-tmpfiles-setup.service\n", updater_socket)
        self.assertIn("ListenSequentialPacket=/run/brewmdm-ubuntu-updater/control.sock\n", updater_socket)
        self.assertIn("SocketMode=0660\n", updater_socket)
        self.assertIn("SocketGroup=brewmdm\n", updater_socket)
        self.assertIn("DirectoryMode=0750\n", updater_socket)
        self.assertIn("Accept=no\n", updater_socket)

        tmpfiles_base = (packaging / "brewmdm-tmpfiles.conf").read_text(encoding="utf-8")
        self.assertNotIn("brewmdm-ubuntu-updater", tmpfiles_base)

        build_sh = (packaging / "build.sh").read_text(encoding="utf-8")
        self.assertNotIn("enable-ubuntu-security-updates", build_sh)
        deb_section = build_sh.split("deb)", 1)[1].split("rpm)", 1)[0]
        rpm_section = build_sh.split("rpm)", 1)[1]
        self.assertIn("install -m 0700 \"$runtime/brewmdm-ubuntu-updater\"", deb_section)
        self.assertIn("install -m 0700 \"$source/ubuntu-apply.py\"", deb_section)
        self.assertIn("d /run/brewmdm-ubuntu-updater 0750 root brewmdm -", deb_section)
        self.assertNotIn("ubuntu-updater", rpm_section)
        self.assertNotIn("ubuntu-apply.py", rpm_section)
        self.assertIsNotNone(re.search(r"sockets\.target\.wants/brewmdm-ubuntu-updater\.socket", deb_section))


if __name__ == "__main__":
    unittest.main()
