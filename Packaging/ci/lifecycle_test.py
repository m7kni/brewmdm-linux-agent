"""Exercise the same acceptance checks used on the guest's second serial port."""

import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from lifecycle import drive, check_operations


class PackageTest(unittest.TestCase):
    def test_rpm_install_refreshes_metadata_and_fails_after_three_attempts(self):
        dockerfile = Path(__file__).with_name("Dockerfile.rpm").read_text()
        install = dockerfile.split("\nRUN ", 1)[1].replace("\\\n", "")
        script = r"""
install_calls=0
dnf() {
    if [ "$1" = clean ]; then
        echo "clean $2"
        return 0
    fi
    install_calls=$((install_calls + 1))
    echo "install $install_calls"
    [ "$install_calls" -gt "$FAILURES" ]
}
sleep() { :; }
"""
        retries = ["install 1", "clean all", "install 2", "clean all", "install 3"]
        for failures, expected in ((0, ["install 1", "clean all"]), (2, retries + ["clean all"]), (3, retries)):
            with self.subTest(failures=failures):
                result = subprocess.run(["sh", "-c", script + install], capture_output=True,
                                        env=dict(os.environ, FAILURES=str(failures)), text=True, timeout=5)
                self.assertEqual(result.returncode == 0, failures < 3)
                self.assertEqual(result.stdout.splitlines(), expected)

    def test_private_build_feeds_each_link_trace_to_notices(self):
        # Run the actual package script without Docker, a Swift build or a guest.
        ci = Path(__file__).resolve().parent
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fixture = root / "Packaging/ci"
            fixture.mkdir(parents=True)
            (fixture / "lifecycle_build.py").touch()
            (fixture / "Dockerfile.deb").touch()
            (fixture / "swift-runtime.sh").write_text("mkdir runtime; tar cf - runtime")
            (fixture / "notices.py").write_text(f"""
import sys
from pathlib import Path
sys.path.insert(0, {str(ci)!r})
from notices import inputs_for
inputs = inputs_for(Path(sys.argv[1]), Path(sys.argv[2]))
assert inputs == {{"Scrt1.o", "swiftrt.o", "crtn.o", "brewmdm.o", "brewmdm-agent.o", "brewmdm-signer.o", "brewmdm-ubuntu-updater.o"}}
Path("THIRD-PARTY-NOTICES").write_text("verified")
""")

            def tool(name, body):
                path = root / name
                path.write_text("#!/bin/bash\nset -eu\n" + body)
                path.chmod(0o755)

            tool("git", """
case "$*" in
    "rev-parse --verify HEAD") echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ;;
    "archive aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa") tar cf - Packaging ;;
    *) exit 1 ;;
esac
""")
            tool("ldd", "exit 0")
            tool("swift", """
if [[ "$*" == *--show-bin-path* ]]; then pwd; exit; fi
exe=combined
while (( $# )); do
    if [[ $1 == --product ]]; then exe=$2; fi
    shift
done
echo /lib/Scrt1.o >&2
echo 'compiler output must stay out of the trace'
echo /lib/swiftrt.o >&2
echo "/lib/$exe.o" >&2
echo /lib/crtn.o >&2
""")
            tool("docker", r"""
if [[ $1 == build ]]; then
    echo image > "$WORK/image"
elif [[ "$*" == *"/work/src "* ]]; then
    cd "$WORK/src"
    bash -euc "${!#//\/work/$WORK}"
elif [[ $PACKAGE == present ]]; then
    cp "$WORK/runtime/THIRD-PARTY-NOTICES" "$WORK/payload/brewmdm_0.0.0_amd64.deb"
fi
""")
            for package in ("present", "absent"):
                work = root / package
                work.mkdir()
                env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"],
                           WORK=str(work), SWIFT_IMAGE="test", PACKAGE=package)
                run = subprocess.run(["bash", ci / "lifecycle-package.sh", work, "deb"], env=env,
                                     cwd=root, capture_output=True, text=True, timeout=15)
                if package == "present":
                    self.assertEqual(run.returncode, 0, run.stderr)
                    self.assertEqual((work / "runtime/source-commit").read_bytes(), b"a" * 40 + b"\n")
                    self.assertEqual((work / "payload/brewmdm_0.0.0_amd64.deb").read_text(), "verified")
                else:
                    self.assertNotEqual(run.returncode, 0)


class LifecycleTest(unittest.TestCase):
    events = [
        "fedora enforcing", "selinux-policy-targeted-44.13-1.fc44.noarch", "bootstrap " + "a" * 64,
        "reader ready", "cancelled launches=0",
        "inspected install 2.2.1", "discarded committed result reply", "identical retry launches=1",
        "inspected upgrade 2.2.1,2.3.2", "result pending 11111111-1111-1111-1111-111111111111",
        "rebooted 22222222-2222-2222-2222-222222222222",
        "recovered launches=2", "inspected uninstall", "removed launches=3", "denials=0", "done",
    ]

    def replay(self, events):
        answers = iter(events)
        calls = []
        with contextlib.redirect_stdout(io.StringIO()):
            drive("fedora", lambda: next(answers, ""), calls.append, calls.append, lambda: "a" * 64)
        return calls

    def run_vm(self, program):
        return subprocess.run(["python3", "-I", Path(__file__).with_name("lifecycle.py"), "fedora",
                               "python3", "-I", "-c", program],
                              capture_output=True, text=True, timeout=10)

    def test_firmware_on_the_control_port_is_not_guest_evidence(self):
        result = self.run_vm(r"""
import sys
sys.stdout.buffer.write(b'\x1b[2J\x1b[01;01H' * 12 + b'BdsDxe: loading Boot0001 "UEFI Misc Device"\r\n')
sys.stdout.buffer.write(b'\xffprivate\nfedora enforcing\nBREWMDM fedora enforcing\nBREWMDM agent exit 23 expected 20\n')
""")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "fedora enforcing\n")
        self.assertIn("Guest agent exit 23, expected 20", result.stderr)
        self.assertNotIn("private", result.stderr)

    def test_early_exit_shows_status_and_filtered_stderr(self):
        result = self.run_vm(r"""
import sys
print("private ::warning::" + "z" * 200000, file=sys.stderr)
print("qemu-system-x86_64: failed to initialize kvm: Permission denied", file=sys.stderr)
print("private " + "X" * 43, file=sys.stderr)
sys.exit(17)
""")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("QEMU exited with status 17", result.stderr)
        self.assertIn("failed to initialize kvm: Permission denied", result.stderr)
        self.assertIn("serial channel closed", result.stderr)
        self.assertNotIn("private", result.stderr)
        self.assertNotIn("X" * 43, result.stderr)
        self.assertNotIn("::warning::", result.stderr)
        self.assertLess(len(result.stderr), 4096)

    def test_wrong_framed_reply_stops_a_live_guest(self):
        result = self.run_vm(r"""
import time
print("BREWMDM private", flush=True)
time.sleep(30)
""")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Missing or wrong guest evidence for fedora", result.stderr)
        self.assertIn("QEMU was still running", result.stderr)
        self.assertNotIn("private", result.stderr)

    def test_guest_failure_names_the_command_and_exit_code(self):
        script = Path(__file__).with_name("lifecycle-guest.sh").read_text().splitlines()
        line = next(i for i, command in enumerate(script, 1) if command.strip() == "apt-get update")
        with self.assertRaisesRegex(RuntimeError, r"exit 100.*apt-get update"):
            self.replay([f"failed line {line} exit 100"])
        with self.assertRaisesRegex(RuntimeError, "agent exit 23, expected 20"):
            self.replay(["agent exit 23 expected 20"])

    def test_journal_exports_only_recognised_service_events(self):
        with tempfile.TemporaryDirectory() as tmp:
            serial = Path(tmp) / "console"

            def entry(unit, message):
                return json.dumps({"_SYSTEMD_UNIT": unit, "MESSAGE": message,
                                   "__MONOTONIC_TIMESTAMP": "23456", "HOSTNAME": "private"})

            serial.write_bytes(b"firmware\xff private\n" + "\n".join([
                entry("brewmdm-agent.service", "PROOF launch"),
                entry("brewmdm-agent.service", "PROOF launch private"),
                entry("lifecycle.service", "E: Unable to locate package private"),
                entry("lifecycle.service", "private ::warning::untrusted"),
                entry("other.service", "PROOF launch"),
                json.dumps({"UNIT": "brewmdm-agent.service", "EXIT_STATUS": "23", "MESSAGE": "private"}),
                json.dumps({"UNIT": "brewmdm-agent.service", "MESSAGE": [1, 2, 3]}),
                "broken private",
                "\x1b[2JBdsDxe: starting Boot0001 private ::warning::",
                "Kernel panic - not syncing: private",
            ]).encode())
            result = subprocess.run(["python3", "-I", Path(__file__).with_name("lifecycle.py"), "--journal", serial],
                                    capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("brewmdm-agent.service exit 23", result.stdout)
            self.assertIn("lifecycle.service package unavailable", result.stdout)
            self.assertIn("BdsDxe: starting Boot0001", result.stdout)
            self.assertIn("Kernel panic", result.stdout)
            self.assertEqual(result.stdout.count("PROOF launch"), 1)
            self.assertNotIn("private", result.stdout + result.stderr)
            self.assertNotIn("::warning::", result.stdout)

    def test_browser_failure_keeps_http_status_without_response_body(self):
        with tempfile.TemporaryDirectory() as tmp:
            docker = Path(tmp) / "docker"
            docker.write_text("#!/bin/sh\necho 'POST /example answered 503: private response' >&2\nexit 1\n")
            docker.chmod(0o755)
            result = subprocess.run(["python3", "-I", Path(__file__).with_name("lifecycle.py"), "--browser", "Policy"],
                                    env=dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"]),
                                    capture_output=True, text=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Console Policy failed with HTTP 503", result.stderr)
            self.assertNotIn("private response", result.stdout + result.stderr)

    def test_fedora_updates_policy_without_passing_the_control_port_to_load_policy(self):
        guest = Path(__file__).with_name("lifecycle-guest.sh")
        script = r"""
set -eu
exec 3<>control
say() { echo "$1" >&3; }
rpm() { test -f updated && echo selinux-policy-targeted-44.4-1.fc44.noarch; }
eval "$(sed -n "/say 'fedora enforcing'/,/dnf install /p" "$1")"
"""
        with tempfile.TemporaryDirectory() as tmp:
            dnf = Path(tmp) / "dnf"
            dnf.write_text("""#!/usr/bin/env python3
import os, sys
from pathlib import Path
if sys.argv[1] == "upgrade":
    assert os.getsid(0) != int(os.environ["GUEST_SESSION"]), "inherited the guest terminal session"
    assert not Path("/dev/fd/3").exists(), "inherited the control port"
    Path("updated").touch()
else:
    assert "selinux-policy-targeted-44.4-1.fc44.noarch" in Path("control").read_text()
""")
            dnf.chmod(0o755)
            env = dict(os.environ, PATH=tmp + os.pathsep + os.environ["PATH"], GUEST_SESSION=str(os.getsid(0)))
            result = subprocess.run(["bash", "-c", script, "guest", guest], cwd=tmp, env=env,
                                    capture_output=True, text=True, timeout=5)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_fedora_checks_policy_before_enrolment(self):
        for version in ("43.3", "44.3"):
            with self.subTest(version=version), self.assertRaisesRegex(RuntimeError, "44.4 or later"):
                self.replay(["fedora enforcing", f"selinux-policy-targeted-{version}-1.fc44.noarch"])
        result = self.run_vm(r"""
print("BREWMDM fedora enforcing")
print("BREWMDM selinux-policy-targeted-44.4-1.fc44.noarch")
print("BREWMDM agent exit 23 expected 20")
""")
        self.assertIn("selinux-policy-targeted-44.4-1.fc44.noarch", result.stdout)
        self.assertIn("Guest agent exit 23", result.stderr)

    def test_audit_denials_fail_with_safe_fields_from_all_segments(self):
        guest = Path(__file__).with_name("lifecycle-guest.sh")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            script = r"""
set -Eeuo pipefail
ID=fedora
boot=fixture
say() { echo "$1"; }
trap 'say "failed line $LINENO exit $?"' ERR
getenforce() { echo Enforcing; }
systemctl() { :; }
auditctl() {
    if [[ $1 == -s ]]; then printf 'enabled 1\nlost 0\n'; else echo "$2" >>audit.log; fi
}
eval "$(sed -n '/^audit_check() {/,/^}/p' "$1" | sed 's|/var/log/audit/||g')"
audit_check
"""
            def check():
                return subprocess.run(["bash", "-c", script, "guest", guest], cwd=root,
                                      capture_output=True, text=True, timeout=5)

            (root / "audit.log").write_text("type=AVC msg=avc: granted { read }\n")
            self.assertEqual(check().returncode, 0)
            (root / "audit.log.1").write_text(
                'type=AVC msg=audit(1:1): avc:  denied  { read open } for pid=42 comm="ruby" '
                'path="/private/token" scontext=system_u:system_r:init_t:s0 '
                'tcontext=system_u:object_r:user_home_t:s0 tclass=file permissive=0\n')
            (root / "audit.log").write_text(
                'type=USER_AVC msg=audit(2:2): msg=\'avc: denied { send_msg } '
                'comm="/private/key" tclass=dbus\'\n')
            run = check()
            self.assertNotEqual(run.returncode, 0)
            self.assertEqual((root / "denials").read_text().strip(), "2")
            self.assertNotIn("private", run.stdout)
            output = io.StringIO()
            with contextlib.redirect_stderr(output), self.assertRaises(RuntimeError):
                self.replay(self.events[:3] + run.stdout.splitlines())
            for field in ("type=AVC", "type=USER_AVC", "scontext=system_u:system_r:init_t:s0",
                          "tcontext=system_u:object_r:user_home_t:s0", "tclass=file", "comm=ruby",
                          "permission=read,open", "permission=send_msg", "tclass=dbus"):
                self.assertIn(field, output.getvalue())
            self.assertNotIn("private", output.getvalue())

    def guest_report(self, job, status=0, expected=0):
        # A successful oneshot has already been unloaded at the first poll.
        # Only the manager's journal distinguishes it from an earlier report.
        guest = Path(__file__).with_name("lifecycle-guest.sh")
        script = r"""
set -Eeuo pipefail
exec 3>&1
say() { echo "$1" >&3; }
trap 'say "failed line $LINENO exit $?"' ERR
sleep() { :; }
seq() { echo 1; }
systemctl() {
    case "$*" in
        "start brewmdm-report") touch started ;;
        *InvocationID*) echo ;;
        *ActiveState*) echo inactive ;;
        *ExecMainStatus*) echo "$status" ;;
        *Result*) if [[ $status == 0 ]]; then echo success; else echo exit-code; fi ;;
    esac
}
journalctl() {
    case "$*" in
        *--show-cursor*) test ! -e started && echo '-- cursor: initial' ;;
        *--after-cursor=initial*"_PID=1 UNIT=brewmdm-agent.service JOB_TYPE=start"*JOB_RESULT*)
            test -e started && echo "$job" ;;
        *"-u brewmdm-agent"*)
            echo 'private data'
            if [[ $status == 26 ]]; then echo 'The machine ID is missing or changed. Reporting stopped.'; fi ;;
        *--sync*) : ;;
        *) echo done ;;
    esac
}
eval "$(sed -n '/^report() {/,/^}/p' "$1")"
report "$expected"
"""
        with tempfile.TemporaryDirectory() as tmp:
            return subprocess.run(["bash", "-c", script, "guest", guest], cwd=tmp,
                                  env=dict(os.environ, job=job, status=str(status), expected=str(expected)),
                                  timeout=5, capture_output=True, text=True)

    def test_report_survives_unloaded_agent_and_requires_fresh_completion(self):
        run = self.guest_report("done")
        self.assertEqual(run.returncode, 0, run.stderr)
        missing = self.guest_report("")
        self.assertNotEqual(missing.returncode, 0)
        with self.assertRaisesRegex(RuntimeError, "job missing.*brewmdm-agent exit 0 result success"):
            self.replay(self.events[:3] + missing.stdout.splitlines())
        self.assertNotEqual(self.guest_report("failed").returncode, 0)
        self.assertEqual(self.guest_report("failed", 77, 77).returncode, 0)
        self.assertNotEqual(self.guest_report("done", 77, 77).returncode, 0)

    def test_report_failure_preserves_reason_without_journal_text(self):
        run = self.guest_report("failed", 26)
        self.assertNotEqual(run.returncode, 0)
        self.assertNotIn("private", run.stdout)
        with self.assertRaisesRegex(RuntimeError, "exit 26.*exit-code.*machine ID is missing or changed"):
            self.replay(self.events[:3] + run.stdout.splitlines())

    def test_worker_and_inspector_change_catalogues_together_after_retry(self):
        # Run the guest's recipe setup through the upgrade handoff with a
        # disposable prefix. The observer uses the local tap until refresh.
        guest = Path(__file__).with_name("lifecycle-guest.sh")
        script = r"""
set -euo pipefail
exec 3>&1 >/dev/null
prefix=$PWD/prefix
worker_home=$PWD/home
tap=$prefix/tap
ID=ubuntu
mkdir -p "$prefix" "$worker_home"
touch authorisation
owner() {
    case "$1" in
        mkdir|tee) "$@" ;;
        *) if [[ $2 == info ]]; then echo '{"formulae":[{"versions":{"stable":"2.2.1"}}]}'; fi ;;
    esac
}
systemctl() {
    if [[ $* == "start brewmdm-refresh@"* ]]; then touch published; fi
}
brewmdm() { echo 'allowed locally'; }
install() { :; }
sha256sum() { echo digest; }
say() { :; }
audit_check() { :; }
launches() { :; }
inspected() { :; }
wait_for() { stage=$1; }
report() {
    if [[ $stage == install ]]; then
        mkdir -p "$prefix/Cellar/tree/2.2.1"
        echo 'PROOF discarded committed result reply' > journal
    elif [[ $stage == retry ]]; then
        echo 'PROOF identical retry' > journal
    fi
    worker=api
    if [[ -f $worker_home/.homebrew/brew.env && -d $tap ]]; then worker=tap; fi
    inspector=tap
    if [[ -e published ]]; then inspector=api; fi
    echo "$stage $worker $inspector" >&3
}
eval "$(sed -n '/^    owner ln -s /,/^    wait_for upgrade$/p' "$1")"
"""
        with tempfile.TemporaryDirectory() as tmp:
            run = subprocess.run(["bash", "-c", script, "guest", guest], cwd=tmp,
                                 capture_output=True, text=True, timeout=5)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout.splitlines(),
                         ["trust tap tap", "cancel tap tap", "install tap tap", "retry tap tap", "retry api api"])

    def test_empty_inspection_matches_removal_evidence(self):
        guest = Path(__file__).with_name("lifecycle-guest.sh")
        with tempfile.TemporaryDirectory() as tmp:
            # The proof hook separates the verb and the joined versions with a space.
            Path(tmp, "journal").write_text("PROOF inspected uninstall \n")
            run = subprocess.run(["bash", "-ec", r"""
say() { echo "$1"; }
eval "$(sed -n '/^inspected() {/,/^}/p' "$1")"
inspected uninstall
""", "guest", guest], cwd=tmp, capture_output=True, text=True, timeout=5)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(run.stdout, "inspected uninstall\n")

    def test_failed_verdict_shows_only_safe_operation_fields(self):
        operation = {"kind": "homebrew-install", "target": {"kind": "formula", "identity": "homebrew/core/tree"}}
        rows = [{"operation": operation, "targetCounts": {state: 1}, "operationId": "private"}
                for state in ("cancelled", "failed")]
        with self.assertRaises(RuntimeError) as error:
            check_operations("Installed", rows)
        self.assertIn("install cancelled", str(error.exception))
        self.assertIn("install failed", str(error.exception))
        self.assertNotIn("private", str(error.exception))
        rows[1]["targetCounts"] = {"private": 1}
        with self.assertRaises(RuntimeError) as error:
            check_operations("Installed", rows)
        self.assertNotIn("private", str(error.exception))

    def test_console_and_guest_order(self):
        self.assertEqual(self.replay(self.events), [
            "trust", "Cancel", "cancel", "Cancelled", "Install", "install", "Installed",
            "retry", "Upgrade", "upgrade", "Running", "reboot", "recover", "Upgraded",
            "Remove", "remove", "Removed", "finish",
        ])

    def test_every_missing_or_wrong_answer_fails(self):
        for i, event in enumerate(self.events):
            for change in ([], ["failure"], [event, event]):
                with self.subTest(event=event, change=change):
                    if i == len(self.events) - 1 and len(change) == 2:
                        continue  # The guest powers off after its last message.
                    with self.assertRaises(RuntimeError):
                        self.replay(self.events[:i] + change + self.events[i + 1:])

    def test_guest_errors_and_downgrade_fail(self):
        for i in range(len(self.events)):
            with self.subTest(i=i), self.assertRaisesRegex(RuntimeError, "Guest failed line 10"):
                self.replay(self.events[:i] + ["failed line 10"])
        with self.assertRaises(RuntimeError):
            self.replay(self.events[:8] + ["inspected upgrade 2.2.1,2.1.0"] + self.events[9:])

    def test_false_successes(self):
        for i, answer in {
            0: "fedora permissive", 1: "selinux-policy-targeted-44.4-1.fc44.noarch private",
            2: "bootstrap " + "b" * 64, 4: "cancelled launches=1",
            5: "inspected install 2.3.2", 7: "identical retry launches=2",
            8: "inspected upgrade 2.2.1,2.2.1", 10: "rebooted 11111111-1111-1111-1111-111111111111",
            11: "recovered launches=3", 12: "inspected uninstall 2.2.1", 14: "denials=1",
        }.items():
            with self.subTest(answer=answer), self.assertRaises(RuntimeError):
                self.replay(self.events[:i] + [answer] + self.events[i + 1:])

    def test_terminal_includes_failures(self):
        def row(kind, outcome):
            return {"operation": {"kind": "homebrew-" + kind,
                                  "target": {"kind": "formula", "identity": "homebrew/core/tree"}},
                    "targetCounts": {outcome: 1, "failed": 0}}
        rows = [row("install", "cancelled"), row("install", "succeeded"), row("upgrade", "running")]
        check_operations("Running", rows)
        rows[2]["targetCounts"] = {"succeeded": 1}
        check_operations("Upgraded", rows)
        rows.append(row("uninstall", "succeeded"))
        check_operations("Removed", rows)
        for item in rows:
            counts = item["targetCounts"]
            item["targetCounts"] = {"failed": 1}
            with self.assertRaises(RuntimeError):
                check_operations("Removed", rows)
            item["targetCounts"] = counts
        with self.assertRaises(RuntimeError):
            check_operations("Removed", rows + [rows[1]])


if __name__ == "__main__":
    unittest.main()
