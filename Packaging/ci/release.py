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


def resolve(tag):
    # Use the peeled commit for annotated tags. Both native jobs check out this exact SHA.
    version(tag)
    refs = tags()
    commit = tag_commit(tag, refs)
    ordered = sorted((name for name in refs if name != "v0.1.0" and re.fullmatch(TAGS, name)),
                     key=lambda name: tuple(map(int, name[1:].split("."))))
    index = ordered.index(tag)
    print(f"tag={tag}")
    print(f"commit={commit}")
    print(f"previous={ordered[index - 1] if index else ''}")


def packages(tag):
    v = version(tag)
    return sorted([f"brewmdm_{v}_{arch}.deb" for arch in ("amd64", "arm64")] +
                  [f"brewmdm-{v}-1.{arch}.rpm" for arch in ("x86_64", "aarch64")])


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def checksums(tag, folder, assembled):
    names = packages(tag)
    expected = names + (["SHA256SUMS"] if assembled else [])
    if sorted(path.name for path in folder.iterdir()) != sorted(expected):
        raise ValueError("Expected exactly the release packages for both architectures")
    for name in expected:
        path = folder / name
        if path.is_symlink() or not path.is_file() or not path.stat().st_size:
            raise ValueError(f"Invalid release file: {name}")
    return "".join(f"{digest(folder / name)}  {name}\n" for name in names)


def prepare(tag, folder):
    (folder / "SHA256SUMS").write_text(checksums(tag, folder, False))


def verify(tag, folder):
    manifest = checksums(tag, folder, True)
    if (folder / "SHA256SUMS").read_text() != manifest:
        raise ValueError("The package checksums do not match")
    for name in packages(tag):
        gh("attestation", "verify", str(folder / name), "--repo", REPO,
           "--signer-workflow", REPO + "/.github/workflows/ci.yml")


def publish(tag, commit, folder):
    if tag_commit(tag) != commit:
        raise ValueError("The release tag changed")
    verify(tag, folder)
    # Listing includes drafts for a writer. The tag endpoint only finds published releases.
    releases = json.loads(gh("api", "--paginate", "--slurp", f"repos/{REPO}/releases?per_page=100"))
    item, = [r for page in releases for r in page if r["tag_name"] == tag]
    endpoint = f"repos/{REPO}/releases/{item['id']}"
    files = packages(tag) + ["SHA256SUMS"]
    existing = {a["name"] for a in item["assets"]}
    if not item["draft"] and existing == set(files) and all(
        a["state"] == "uploaded" and a["size"] > 0 for a in item["assets"]
    ):
        # A repeat build can have different archive timestamps. Verify the published
        # bytes independently instead of overwriting a working download.
        with TemporaryDirectory() as saved:
            gh("release", "download", tag, "--repo", REPO, "--dir", saved)
            verify(tag, Path(saved))
        print(f"{tag} already has a complete release. Leaving it unchanged.")
        return
    if item["immutable"] or existing - set(files):
        raise ValueError("Expected a mutable package release without unrelated assets")
    if not item["draft"]:
        item = json.loads(gh("api", "-X", "PATCH", endpoint, "-F", "draft=true"))
    if item["draft"] is not True or item["tag_name"] != tag:
        raise ValueError("The release is not a draft")

    # An interruption, including runner loss, leaves only a private draft. Retry replaces
    # its assets together since native package archives need not be reproducible.
    gh("release", "upload", tag, "--repo", REPO, "--clobber", *(str(folder / f) for f in files))
    draft = json.loads(gh("api", endpoint))
    uploaded = {a["name"]: a["digest"] for a in draft["assets"] if a["state"] == "uploaded"}
    expected = {name: "sha256:" + digest(folder / name) for name in files}
    if (not draft["draft"] or draft["tag_name"] != tag or len(draft["assets"]) != len(files)
            or uploaded != expected or tag_commit(tag) != commit):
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
