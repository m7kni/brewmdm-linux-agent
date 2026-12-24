"""Build a complete checksum set and publish it only after checking the draft."""
import hashlib
import json
import re
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory


REPO = "m7kni/brewmdm-linux-agent"
TAGS = r"v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"


def gh(*args):
    return subprocess.check_output(["gh", *args], text=True)


def tags():
    refs = subprocess.check_output(
        ["git", "ls-remote", "--tags", f"https://github.com/{REPO}.git"], text=True
    )
    return {ref.removeprefix("refs/tags/"): sha for sha, ref in
            (line.split("\t") for line in refs.splitlines())}


def tag_commit(tag, refs=None):
    if refs is None:
        refs = tags()
    commit = refs.get(tag + "^{}", refs[tag])
    if not re.fullmatch("[0-9a-f]{40}", commit):
        raise ValueError("Expected a full commit SHA")
    return commit


def version(tag):
    if not re.fullmatch(TAGS, tag):
        raise ValueError("Expected a release tag such as v1.2.3")
    if tag == "v0.1.0":
        raise ValueError("v0.1.0 is source-only because its packages lack third-party notices.")
    return tag[1:]


def releases():
    # Writers see drafts here too. The tag endpoint only finds published releases.
    pages = json.loads(gh("api", "--paginate", "--slurp", f"repos/{REPO}/releases?per_page=100"))
    return [item for page in pages for item in page]


def resolve(tag):
    # Use the peeled commit for annotated tags. Both native jobs check out this exact SHA.
    version(tag)
    refs = tags()
    commit = tag_commit(tag, refs)
    ordered = sorted((name for name in refs if name != "v0.1.0" and re.fullmatch(TAGS, name)),
                     key=lambda name: tuple(map(int, name[1:].split("."))))
    earlier = ordered[:ordered.index(tag)]
    # A forced tag exists even when that version is still building.
    published = {r["tag_name"] for r in releases() if not r["draft"]} if earlier else set()
    previous = next((name for name in reversed(earlier) if name in published), "")
    print(f"tag={tag}")
    print(f"commit={commit}")
    print(f"previous={previous}")


def packages(tag):
    v = version(tag)
    return sorted([f"brewmdm_{v}_{arch}.deb" for arch in ("amd64", "arm64")] +
                  [f"brewmdm-{v}-1.{arch}.rpm" for arch in ("x86_64", "aarch64")])


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def checksums(tag, folder, assembled, bundled=False):
    names = packages(tag)
    expected = names + (["SHA256SUMS"] if assembled else [])
    if bundled:
        expected.append("provenance.json")
    if sorted(path.name for path in folder.iterdir()) != sorted(expected):
        raise ValueError("Expected exactly the release packages for both architectures")
    for name in expected:
        path = folder / name
        if path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise ValueError(f"Invalid release file: {name}")
    return "".join(f"{digest(folder / name)}  {name}\n" for name in names)


def prepare(tag, folder):
    (folder / "SHA256SUMS").write_text(checksums(tag, folder, False))


def verify(tag, folder, bundled=True):
    manifest = checksums(tag, folder, True, bundled)
    if (folder / "SHA256SUMS").read_text() != manifest:
        raise ValueError("The package checksums do not match")
    for name in packages(tag):
        args = ("attestation", "verify", str(folder / name), "--repo", REPO,
                "--signer-workflow", REPO + "/.github/workflows/ci.yml")
        gh(*args)
        if bundled:
            gh(*args, "--bundle", str(folder / "provenance.json"))


def publish(tag, commit, folder):
    if tag_commit(tag) != commit:
        raise ValueError("The release tag changed")
    verify(tag, folder)
    item, = [r for r in releases() if r["tag_name"] == tag]
    endpoint = f"repos/{REPO}/releases/{item['id']}"
    files = packages(tag) + ["SHA256SUMS", "provenance.json"]
    existing = {a["name"] for a in item["assets"]}
    if not item["draft"]:
        # A previous build may have different timestamps. Verify its downloads
        # independently. The first package release predates the bundled proof.
        bundled = tag != "v0.1.1" or "provenance.json" in existing
        expected = set(files if bundled else files[:-1])
        if (existing != expected or len(item["assets"]) != len(expected)
                or any(a["state"] != "uploaded" or not a["size"] for a in item["assets"])):
            raise ValueError("Cannot change an incomplete published release")
        with TemporaryDirectory() as saved:
            gh("release", "download", tag, "--repo", REPO, "--dir", saved)
            verify(tag, Path(saved), bundled)
        print(f"{tag} already has a complete release. Leaving it unchanged.")
        return

    def check_draft(draft):
        if (draft["draft"] is not True or draft["immutable"] or draft["tag_name"] != tag
                or draft["target_commitish"] != commit or tag_commit(tag) != commit):
            raise ValueError("Expected a mutable draft for the tagged commit")

    check_draft(item)
    if existing - set(files):
        raise ValueError("Unexpected assets on the draft")

    # Only a draft can be retried. Replace its whole set since archives can differ.
    gh("release", "upload", tag, "--repo", REPO, "--clobber", *(str(folder / f) for f in files))
    expected = {name: "sha256:" + digest(folder / name) for name in files}
    with TemporaryDirectory() as saved:
        gh("release", "download", tag, "--repo", REPO, "--dir", saved)
        downloaded = {p.name: "sha256:" + digest(p) for p in Path(saved).iterdir()}
        if downloaded != expected:
            raise ValueError("The downloaded draft differs from the verified files")

    draft = json.loads(gh("api", endpoint))
    check_draft(draft)
    uploaded = {a["name"]: a["digest"] for a in draft["assets"] if a["state"] == "uploaded"}
    if len(draft["assets"]) != len(files) or uploaded != expected:
        raise ValueError("The uploaded draft does not match the tagged build")
    result = json.loads(gh("api", "-X", "PATCH", endpoint, "-F", "draft=false", "-f", "make_latest=legacy"))
    if result["draft"] or result["tag_name"] != tag:
        raise ValueError("GitHub did not publish the verified draft")


if __name__ == "__main__":
    match sys.argv[1:]:
        case ["resolve", tag]:
            try:
                resolve(tag)
            except ValueError as error:
                raise SystemExit(str(error)) from None
        case ["prepare", tag, folder]:
            prepare(tag, Path(folder))
        case ["publish", tag, commit, folder]:
            publish(tag, commit, Path(folder))
        case _:
            raise SystemExit("Expected resolve, prepare or publish")
