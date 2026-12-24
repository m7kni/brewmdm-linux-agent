"""Exercise the release commands with GitHub replaced by an in-memory release."""
from contextlib import redirect_stdout
import hashlib
from io import StringIO
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import release


class TagsTest(unittest.TestCase):
    def test_annotated_tag_and_numeric_predecessor(self):
        refs = {"v0.9.1": "1" * 40, "v0.10.1": "2" * 40, "v0.10.1^{}": "3" * 40,
                "v0.10.0": "4" * 40, "v0.10.2": "5" * 40}
        published = [[dict(tag_name="v0.9.1", draft=False), dict(tag_name="v0.10.0", draft=False)]]
        with (patch("release.tags", return_value=refs), patch("release.gh", return_value=json.dumps(published)),
              redirect_stdout(StringIO()) as out):
            release.resolve("v0.10.1")
            self.assertEqual(out.getvalue().splitlines(), ["tag=v0.10.1", "commit=" + "3" * 40, "previous=v0.10.0"])
            with self.assertRaises(ValueError):
                release.resolve("v0.10.2\nprevious=v0.10.1")

    def test_unfinished_draft_is_not_an_upgrade_baseline(self):
        refs = {"v1.0.1": "a" * 40, "v1.0.2": "b" * 40, "v1.0.3": "c" * 40}
        releases = [[dict(tag_name="v1.0.2", draft=True)], [dict(tag_name="v1.0.1", draft=False)]]
        with (patch("release.tags", return_value=refs), patch("release.gh", return_value=json.dumps(releases)),
              redirect_stdout(StringIO()) as out):
            release.resolve("v1.0.3")
        self.assertEqual(out.getvalue().splitlines()[-1], "previous=v1.0.1")


class ReleaseTest(unittest.TestCase):
    tag = "v1.2.3"
    commit = "a" * 40
    packages = {
        "brewmdm_1.2.3_amd64.deb", "brewmdm_1.2.3_arm64.deb",
        "brewmdm-1.2.3-1.x86_64.rpm", "brewmdm-1.2.3-1.aarch64.rpm",
    }

    files = packages | {"SHA256SUMS", "provenance.json"}

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        for name in self.packages:
            (self.folder / name).write_text(name)
        self.remote = dict(id=1, tag_name=self.tag, draft=False, immutable=False, assets=[], target_commitish=self.commit)
        self.uploads = 0
        self.published = {}
        self.interrupt = False
        self.corrupt = False
        self.ref = self.commit
        self.verified = set()
        self.bundled = set()
        self.downloaded = False
        self.corrupt_download = False
        self.moved_during_download = False
        self.enterContext(patch("release.gh", self.github))
        self.enterContext(patch("release.tag_commit", lambda tag: self.ref))

    def github(self, *args):
        if args[:2] == ("attestation", "verify"):
            if "--bundle" in args:
                bundle = Path(args[args.index("--bundle") + 1])
                self.assertEqual(bundle.read_bytes(), b"signed bundle")
                self.bundled.add(Path(args[2]).name)
            else:
                self.verified.add(Path(args[2]).name)
            return ""
        if args[:2] == ("release", "download"):
            self.downloaded = True
            if self.moved_during_download:
                self.ref = "b" * 40
            for name, body in self.published.items():
                if self.corrupt_download and name == "provenance.json":
                    body = b"changed"
                (Path(args[-1]) / name).write_bytes(body)
            return ""
        if args[:2] == ("release", "upload"):
            self.assertTrue(self.remote["draft"])
            self.assertEqual(self.verified, self.packages)
            self.assertEqual(self.bundled, self.packages)
            self.downloaded = False
            if self.remote["assets"]:
                self.assertIn("--clobber", args)
            self.uploads += 1
            self.remote["assets"] = []
            for arg in args:
                path = Path(arg)
                if path.name in self.files:
                    self.published[path.name] = path.read_bytes()
                    digest = hashlib.sha256(path.read_bytes()).hexdigest()
                    self.remote["assets"].append(dict(name=path.name, state="uploaded", size=path.stat().st_size,
                                                      digest="sha256:" + ("0" * 64 if self.corrupt else digest)))
                    if self.interrupt:
                        raise subprocess.CalledProcessError(1, "gh")
            return ""
        self.assertEqual(args[0], "api")
        if "--paginate" in args:
            return json.dumps([[self.remote]])
        if "draft=true" in args:
            self.fail("A published release must never return to draft")
        if "draft=false" in args:
            self.assertEqual({a["name"] for a in self.remote["assets"]}, self.files)
            self.assertTrue(self.downloaded)
            self.remote["draft"] = False
        return json.dumps(self.remote)

    def stage(self, draft=True):
        self.remote["draft"] = draft
        release.prepare(self.tag, self.folder)
        (self.folder / "provenance.json").write_bytes(b"signed bundle")

    def publish(self):
        release.publish(self.tag, self.commit, self.folder)

    def test_exact_set_and_version(self):
        for name in self.packages:
            path = self.folder / name
            wrong = self.folder / name.replace("1.2.3", "1.2.2")
            path.rename(wrong)
            with self.assertRaises(ValueError):
                release.prepare(self.tag, self.folder)
            wrong.rename(path)
        release.prepare(self.tag, self.folder)
        sums = (self.folder / "SHA256SUMS").read_text().splitlines()
        self.assertEqual(sums, [hashlib.sha256(n.encode()).hexdigest() + "  " + n for n in sorted(self.packages)])

    def test_interrupted_upload_stays_private_and_retry_is_idempotent(self):
        self.stage()
        self.interrupt = True
        with self.assertRaises(subprocess.CalledProcessError):
            self.publish()
        self.assertTrue(self.remote["draft"])
        self.assertEqual(len(self.remote["assets"]), 1)
        self.interrupt = False
        self.publish()
        self.assertFalse(self.remote["draft"])
        self.publish()
        self.assertEqual(self.uploads, 2)

    def test_damaged_published_package_is_reported_without_replacing_it(self):
        self.stage()
        self.publish()
        self.published[sorted(self.packages)[0]] = b"damaged"
        with self.assertRaises(ValueError):
            self.publish()
        self.assertFalse(self.remote["draft"])
        self.assertEqual(self.uploads, 1)

    def test_first_published_packages_remain_verifiable_without_a_bundle(self):
        self.tag = self.remote["tag_name"] = "v0.1.1"
        for name in self.packages:
            (self.folder / name).rename(self.folder / name.replace("1.2.3", "0.1.1"))
        self.stage(draft=False)
        for path in self.folder.iterdir():
            if path.name != "provenance.json":
                self.published[path.name] = path.read_bytes()
                self.remote["assets"].append(dict(name=path.name, size=path.stat().st_size, state="uploaded"))
        self.publish()
        self.assertTrue(self.downloaded)
        self.assertFalse(self.remote["draft"])
        self.assertEqual(self.uploads, 0)

    def test_refuses_to_upload_if_the_release_stays_public(self):
        self.stage(draft=False)
        self.remote["immutable"] = True
        with self.assertRaises(ValueError):
            self.publish()
        self.assertEqual(self.uploads, 0)

    def test_empty_published_release_is_never_reopened(self):
        self.stage(draft=False)
        with self.assertRaisesRegex(ValueError, "published"):
            self.publish()
        self.assertFalse(self.remote["draft"])
        self.assertEqual(self.uploads, 0)

    def test_draft_requires_tagged_commit_and_provenance_before_upload(self):
        self.stage()
        self.remote["target_commitish"] = "b" * 40
        with self.assertRaises(ValueError):
            self.publish()
        self.remote["target_commitish"] = self.commit
        (self.folder / "provenance.json").unlink()
        with self.assertRaises(ValueError):
            self.publish()
        self.assertEqual(self.uploads, 0)

    def test_corrupt_download_keeps_draft_private(self):
        self.stage()
        self.corrupt_download = True
        with self.assertRaises(ValueError):
            self.publish()
        self.assertTrue(self.downloaded)
        self.assertTrue(self.remote["draft"])

    def test_tag_moved_during_readback_keeps_draft_private(self):
        self.stage()
        self.moved_during_download = True
        with self.assertRaises(ValueError):
            self.publish()
        self.assertTrue(self.downloaded)
        self.assertTrue(self.remote["draft"])

    def test_bad_remote_digest_never_publishes(self):
        self.stage()
        self.corrupt = True
        with self.assertRaises(ValueError):
            self.publish()
        self.assertTrue(self.remote["draft"])

    def test_moved_tag_and_changed_package_fail_before_drafting(self):
        self.stage(draft=False)
        self.ref = "b" * 40
        with self.assertRaisesRegex(ValueError, "tag changed"):
            self.publish()
        self.ref = self.commit
        (self.folder / sorted(self.packages)[0]).write_text("changed")
        with self.assertRaisesRegex(ValueError, "checksums"):
            self.publish()
        self.assertFalse(self.remote["draft"])
        self.assertEqual(self.uploads, 0)


if __name__ == "__main__":
    unittest.main()
