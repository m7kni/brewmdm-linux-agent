"""Exercise the same acceptance checks used on the guest's second serial port."""

import contextlib
import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from lifecycle import drive, check_operations


class PackageTest(unittest.TestCase):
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
assert inputs == {{"Scrt1.o", "swiftrt.o", "crtn.o", "brewmdm.o", "brewmdm-agent.o", "brewmdm-signer.o"}}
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
        "fedora enforcing", "bootstrap " + "a" * 64, "reader ready", "cancelled launches=0",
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
            self.replay(self.events[:7] + ["inspected upgrade 2.2.1,2.1.0"] + self.events[8:])

    def test_false_successes(self):
        for i, answer in {
            0: "fedora permissive", 1: "bootstrap " + "b" * 64, 3: "cancelled launches=1",
            4: "inspected install 2.3.2", 6: "identical retry launches=2",
            7: "inspected upgrade 2.2.1,2.2.1", 9: "rebooted 11111111-1111-1111-1111-111111111111",
            10: "recovered launches=3", 11: "inspected uninstall 2.2.1", 13: "denials=1",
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
