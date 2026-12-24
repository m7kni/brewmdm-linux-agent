"""Exercise the same acceptance checks used on the guest's second serial port."""

import contextlib
import io
import unittest

from lifecycle import drive, check_operations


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
