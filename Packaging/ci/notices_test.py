"""Keep source-only tags and unreviewed link inputs out of release packages."""
from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import unittest
from unittest.mock import patch

import release


class ReleaseEligibility(unittest.TestCase):
    @patch("release.tags", return_value={"v0.1.0": "a" * 40, "v0.1.1": "b" * 40})
    def test_source_only_release_is_neither_a_target_nor_an_upgrade_baseline(self, _):
        with redirect_stdout(StringIO()) as output:
            with self.assertRaisesRegex(ValueError, "notices"):
                release.resolve("v0.1.0")
            release.resolve("v0.1.1")
        self.assertEqual(output.getvalue().splitlines()[-1], "previous=")


class Notices(unittest.TestCase):
    def setUp(self):
        import notices
        self.notices = notices
        self.inventory = json.loads(Path("Packaging/notices.json").read_text())["components"]
        self.pins = json.loads(Path("Package.resolved").read_text())["pins"]
        notices.check(self.inventory, self.pins)

    def test_new_pin_needs_a_notice(self):
        self.pins.append(dict(self.pins[0], identity="extra"))
        with self.assertRaisesRegex(ValueError, "extra"):
            self.notices.check(self.inventory, self.pins)

    def test_version_and_revision_must_match(self):
        pin = next(p for p in self.pins if p["identity"] == "swift-crypto")
        for field in ("version", "revision"):
            with self.subTest(field=field), patch.dict(pin["state"], {field: "changed"}):
                with self.assertRaisesRegex(ValueError, "swift-crypto"):
                    self.notices.check(self.inventory, self.pins)

    def test_unapproved_licence_and_missing_text_fail(self):
        for key, value in (("licence", "unknown"), ("texts", {})):
            with self.subTest(key=key), patch.dict(self.inventory["swift-crypto"], {key: value}):
                with self.assertRaisesRegex(ValueError, "swift-crypto"):
                    self.notices.check(self.inventory, self.pins)

    def test_keep_the_licence_even_when_the_notice_is_present(self):
        del self.inventory["swift-crypto"]["texts"][".build/checkouts/swift-crypto/LICENSE.txt"]
        with self.assertRaisesRegex(ValueError, "swift-crypto"):
            self.notices.check(self.inventory, self.pins)

    def test_runtime_requires_embedded_notices(self):
        del self.inventory["ICU and Unicode data"]
        with self.assertRaisesRegex(ValueError, "ICU"):
            self.notices.check(self.inventory, self.pins)

    def test_digest_checks_the_bytes_that_ship(self):
        with self.assertRaisesRegex(ValueError, "LICENSE"):
            self.notices.verified("LICENSE", b"changed", "0" * 64)

    def test_unknown_static_and_dynamic_inputs_fail(self):
        for name in ("libextra.a", "Extra.o", "libextra.so.2"):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, name):
                self.notices.classify(self.inventory, {name})

    def test_linker_trace_includes_archives_and_objects(self):
        trace = "/src/build/Crypto.o\n/usr/lib/libgcc.a(member.o)\n/lib/libc.so.6\n"
        self.assertEqual(self.notices.link_inputs(trace), {"Crypto.o", "libgcc.a", "libc.so.6"})


if __name__ == "__main__":
    unittest.main()
