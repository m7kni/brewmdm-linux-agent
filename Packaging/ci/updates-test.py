"""Exercise the installed command in each network-isolated package venue."""

import contextlib
import io
import json
import os
import platform
import runpy
import subprocess
import tempfile
from datetime import datetime, timedelta, timezone
from pathlib import Path

CLI = "/usr/bin/brewmdm"


def invoke(*args, expected):
    result = subprocess.run([CLI, "updates", *args], capture_output=True, text=True, timeout=60)
    assert result.returncode == expected, (result.returncode, result.stdout, result.stderr)
    if expected != 2:
        assert not result.stderr, result.stderr
    return result.stdout


def check_noble():
    import apt_pkg

    apt_pkg.init()
    # The container has no network. Neither the CLI nor the bindings may refresh these files.
    status = Path("/var/lib/dpkg/status")
    lists = Path("/var/lib/apt/lists")

    def evidence():
        return {p: p.stat().st_ctime_ns for p in [status, lists, *lists.iterdir()]}

    before = evidence()
    report = json.loads(invoke("--json", expected=10))
    assert report["localPreview"] and report["state"] == "complete"
    assert report["distribution"] == "ubuntu" and report["release"] == "24.04"
    assert report["ecosystem"] == "deb" and report["observations"] == []
    arch = subprocess.check_output(["dpkg", "--print-architecture"], text=True).strip()
    assert report["architecture"] == arch
    rows = {(row["name"], row["architecture"]): row for row in report["updates"]}
    assert len(rows) == len(report["updates"])
    # jq also has a formula. Only the installed Debian binary is relevant here.
    for name, version in [("jq", "1.7.1-3build1"), ("vim-tiny", "2:9.1.0016-1ubuntu7")]:
        row = rows[name, arch]
        assert row["installed"] == version
        assert row["origin"] == "Ubuntu" and row["suite"] == "noble-security"
        assert row["component"] == "main"
        subprocess.run(["dpkg", "--compare-versions", row["candidate"], "gt", version], check=True)
        details = subprocess.check_output(["apt-cache", "show", f"{name}={row['candidate']}"], text=True)
        assert f"SHA256: {row['sha256']}\n" in details
    assert rows["jq", arch]["eligibility"] == "eligible"
    assert rows["jq", arch]["planStatus"] == "ready"
    assert "blockReason" not in rows["jq", arch]
    assert isinstance(rows["jq", arch]["requiredUpgrades"], list)
    for ref in rows["jq", arch]["requiredUpgrades"]:
        assert (ref["name"], ref["architecture"]) in rows
        assert rows[ref["name"], ref["architecture"]]["eligibility"] == "eligible"
    assert rows["vim-tiny", arch]["eligibility"] == "held"
    assert rows["vim-tiny", arch]["planStatus"] == "held"
    assert rows["vim-tiny", arch]["blockReason"] == "dpkg-hold"
    assert rows["vim-tiny", arch]["requiredUpgrades"] == []
    assert rows["vim-tiny", arch]["candidate"].startswith("2:")
    text = invoke(expected=10)
    assert f"jq:{arch}  1.7.1-3build1 -> " in text and "Held by dpkg" in text

    # Drive the same collector with a known clock without touching the machine clock.
    module = runpy.run_path("/usr/lib/brewmdm/updates.py")
    assess = module["assess"]
    # A higher candidate in APT alone is insufficient. Exclude main from the
    # verified indexes and neither binary should appear, even from updates.
    others = {
        t["Filename"]: t["Component"] for t in module["targets"](apt_pkg, False).values()
        if t["Component"] != "main"
    }
    assert others
    assert not {"jq", "vim-tiny"}.intersection(row["name"] for row in module["candidates"](apt_pkg, others))
    published = datetime.fromisoformat(report["indexDate"])
    stale = assess(published + timedelta(hours=48))
    assert stale["state"] == "stale" and "updates" not in stale
    future = assess(published - timedelta(seconds=1))
    assert future["state"] == "failed" and "updates" not in future
    for result, code in [(stale, 3), (future, 1)]:
        with contextlib.redirect_stdout(io.StringIO()) as out:
            assert module["display"](result, True) == code
            assert json.loads(out.getvalue()) == result

    # APT preferences pin this process's candidates to the installed versions.
    # An empty complete report must be distinguishable from missing evidence.
    with tempfile.NamedTemporaryFile("w") as pins:
        print("Package: *\nPin: release a=*\nPin-Priority: -1", file=pins, flush=True)
        apt_pkg.config.set("Dir::Etc::preferences", pins.name)
        empty = assess(datetime.now(timezone.utc))
        assert empty["state"] == "complete" and empty["updates"] == [], empty
        with contextlib.redirect_stdout(io.StringIO()):
            assert module["display"](empty, False) == 0

    # Neither a repacked list with different bytes nor an unsigned release may pass.
    with tempfile.TemporaryDirectory() as work:
        bad = Path(work) / "Packages"
        bad.write_bytes(b"changed\n")
        try:
            module["verify_index"](str(bad), "0" * 64)
        except module["Unavailable"]:
            pass
        else:
            raise AssertionError("An index with the wrong digest was accepted")
        base = next(iter(module["targets"](apt_pkg, True)))[0]
        apt_pkg.config.set("Dir::State::lists", work)
        (Path(work) / apt_pkg.uri_to_filename(base + "InRelease")).write_text("Suite: noble-security\n")
        try:
            module["signed_release"](apt_pkg, base)
        except module["Unavailable"]:
            pass
        else:
            raise AssertionError("An unsigned release was accepted")
    assert evidence() == before
    print("Offline security assessment passed for jq, held Vim, empty, stale and invalid indexes")


assert os.geteuid() != 0
assert "local preview" in invoke("--help", expected=0)
assert not invoke("--install", expected=2)
system = platform.freedesktop_os_release()
if (system["ID"], system["VERSION_ID"]) == ("ubuntu", "24.04"):
    check_noble()
else:
    unsupported = json.loads(invoke("--json", expected=4))
    assert unsupported["state"] == "unsupported" and "updates" not in unsupported
