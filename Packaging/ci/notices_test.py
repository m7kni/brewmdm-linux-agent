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

    # Verbose compiler output can resume with an object path after linker output.
    trace = ("/lib/x86_64-linux-gnu/Scrt1.o\n/usr/lib/swift/linux/x86_64/swiftrt.o\n"
             "/src/build/Crypto.o\n/src/build/CXKCP.o\n/src/build/CXKCPShims.o\n/usr/lib/libgcc.a(member.o)\n"
             "/lib/libc.so.6\n/lib/x86_64-linux-gnu/crtn.o\n")

    def test_linker_trace_includes_archives_and_objects(self):
        self.assertEqual(self.notices.link_inputs(self.trace), {
            "Scrt1.o", "swiftrt.o", "Crypto.o", "CXKCP.o", "CXKCPShims.o", "libgcc.a", "libc.so.6", "crtn.o",
        })

    def test_compiler_output_is_not_an_executable_input(self):
        log = ("    /usr/bin/clang -c KeccakHash.c -o\n" + self.trace +
               "/src/build/CXKCP-t.build/Objects-normal/x86_64/KeccakHash.o\n")
        inputs = self.notices.link_inputs(log)
        self.notices.classify(self.inventory, inputs)
        self.assertEqual(inputs, self.notices.link_inputs(self.trace))

    def test_manifest_link_command_is_not_a_trace(self):
        command = ' "/usr/bin/ld.gold" -o /tmp/Package /lib/Scrt1.o /lib/crtn.o\n'
        self.assertEqual(self.notices.link_inputs(command + self.trace), self.notices.link_inputs(self.trace))

    def test_unknown_object_in_the_executable_is_refused(self):
        for name in ("Extra.o", "KeccakHash.o"):
            trace = self.trace.replace("/src/build/CXKCP.o", f"/src/build/{name}")
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, name):
                self.notices.classify(self.inventory, self.notices.link_inputs(trace))

    def test_incomplete_or_combined_links_are_refused(self):
        for trace in ("", self.trace * 2, self.trace.partition("\n")[2],
                      self.trace.split("/lib/x86_64-linux-gnu/crtn.o")[0],
                      self.trace.replace("swiftrt.o", "other.o"),
                      self.trace.replace("/src/build/CXKCP.o", "truncated")):
            with self.subTest(trace=trace), self.assertRaises(ValueError):
                self.notices.link_inputs(trace)


if __name__ == "__main__":
    unittest.main()
