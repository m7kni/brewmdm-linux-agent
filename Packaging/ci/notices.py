"""Account for release linker inputs, the Swift runtime and its system dependencies."""
import hashlib
from http.client import IncompleteRead
import json
from pathlib import Path
import re
import socket
import subprocess
import sys
import time
from urllib.error import HTTPError, URLError
from urllib.request import urlopen


ALLOWED = {
    "Apache-2.0", "Apache-2.0 WITH Swift-exception", "Apache-2.0 AND BSD-3-Clause",
    "(Apache-2.0 WITH Swift-exception) AND BSD-2-Clause AND MIT",
    "Unicode-3.0", "Unicode-DFS-2015", "CC0-1.0",
}
# The build distribution supplies startup objects and the system shared libraries.
SYSTEM = {
    "BSD-3-Clause", "BSD-4-Clause", "MIT", "MIT-style (SIPB)", "Apache-2.0", "Zlib", "curl",
    "LGPL-2.0-or-later", "LGPL-2.1-or-later with OpenSSL exception",
    "OLDAP-2.8", "LGPL-2.1-or-later", "LGPL-3.0-or-later",
    "GPL-3.0-or-later WITH GCC-exception-3.1",
}


def check(inventory, pins):
    locked = {pin["identity"] for pin in pins}
    recorded = {name for name, entry in inventory.items() if "revision" in entry}
    if locked != recorded or len(locked) != len(pins):
        raise ValueError(f"Package.resolved and notices differ: {sorted(locked ^ recorded)}")
    for pin in pins:
        name, state = pin["identity"], pin["state"]
        entry = inventory[name]
        version = state.get("version", state.get("branch", state["revision"]))
        if (entry["location"], entry["revision"], entry["version"]) != (
                pin["location"], state["revision"], version):
            raise ValueError(f"Update notices for {name} {version}")
        for kind in ("LICENSE", "NOTICE"):
            if not any(path.startswith(f".build/checkouts/{name}/{kind}") for path in entry["texts"]):
                raise ValueError(f"Missing {kind} for {name}")
    for name, entry in inventory.items():
        for child in entry.get("embedded", []):
            if child not in inventory:
                raise ValueError(f"Missing notice for {child} in {name}")
        if entry["licence"] not in (SYSTEM if entry.get("system") else ALLOWED):
            raise ValueError(f"Unapproved licence for {name}")
        if not entry["version"] or not entry["texts"] or any(
                not re.fullmatch("[0-9a-f]{64}", digest) for digest in entry["texts"].values()):
            raise ValueError(f"Missing version or pinned text for {name}")


def verified(source, data, expected):
    if hashlib.sha256(data).hexdigest() != expected:
        raise ValueError(f"Notice digest changed for {source}")
    return data.decode("utf-8")


def download(source):
    for attempt in range(3):
        try:
            with urlopen(source, timeout=30) as response:
                return response.read()
        except HTTPError as error:
            error.close()
            if attempt == 2 or not (error.code == 429 or 500 <= error.code < 600):
                raise
        except (URLError, ConnectionError, TimeoutError, IncompleteRead) as error:
            reason = error.reason if isinstance(error, URLError) else error
            temporary_dns = isinstance(reason, socket.gaierror) and reason.errno == socket.EAI_AGAIN
            if attempt == 2 or not (temporary_dns or isinstance(reason, (ConnectionError, TimeoutError, IncompleteRead))):
                raise
        time.sleep(attempt + 1)


def read_text(source, digest):
    if source.startswith("https://raw.githubusercontent.com/"):
        data = download(source)
    else:
        data = Path(source).read_bytes()
    text = verified(source, data, digest)
    if source.endswith("/KeccakHash.c"):
        # The waiver is the leading comment. Include the complete CC0 text separately.
        return text.split("*/", 1)[0] + "*/"
    return text


def link_inputs(trace):
    # In the pinned Linux toolchain the executable link runs from Scrt1.o
    # through crtn.o. Ignore compiler diagnostics outside that single link.
    lines = trace.splitlines()
    starts = [i for i, line in enumerate(lines) if re.fullmatch(r"/\S+/Scrt1\.o", line)]
    ends = [i for i, line in enumerate(lines) if re.fullmatch(r"/\S+/crtn\.o", line)]
    if len(starts) != 1 or len(ends) != 1 or starts[0] >= ends[0]:
        raise ValueError("Expected one complete executable link trace")
    inputs = []
    for line in lines[starts[0]:ends[0] + 1]:
        match = re.fullmatch(r"(/[^()\s]+?\.(?:o|a|so(?:\.\d+)*))(?:\([^)]+\))?", line)
        if not match:
            raise ValueError(f"Unexpected linker input: {line}")
        inputs.append(Path(match[1]).name)
    if inputs.count("swiftrt.o") != 1:
        raise ValueError("Expected one Swift runtime in the executable link trace")
    return set(inputs)


def classify(inventory, inputs):
    known = {item for entry in inventory.values() for item in entry["inputs"]}
    if inputs - known:
        raise ValueError(f"Missing notices for linked inputs: {sorted(inputs - known)}")


def inputs_for(traces, folder):
    inputs = set()
    for exe in ("brewmdm", "brewmdm-agent", "brewmdm-signer", "brewmdm-ubuntu-updater"):
        inputs.update(link_inputs((traces / exe).read_text()))
        output = subprocess.check_output(["ldd", folder / exe], text=True)
        if "not found" in output:
            raise ValueError(output)
        inputs.update(re.findall(r"^\s*(\S+) => /", output, re.MULTILINE))
    return inputs


def build(inventory, common, traces, folder):
    inputs = inputs_for(traces, folder)
    classify(inventory, inputs)
    swift = subprocess.check_output(["swift", "--version"], text=True).split()[2]
    if swift != inventory["Swift"]["version"]:
        raise ValueError(f"Update runtime notices for Swift {swift}")
    parts = ["BrewMDM Linux agent\nSource: https://github.com/m7kni/brewmdm-linux-agent",
             "Copyright and licences for the agent, locked Swift packages and runtime.\n"
             "System versions identify the build image. The host supplies system shared libraries."]
    texts = {}

    def reference(source, digest):
        text = read_text(source, digest)
        if source.startswith("/usr/share/doc/"):
            for licence in re.findall(r"/usr/share/common-licenses/[-A-Za-z0-9.]+", text):
                if licence.rstrip(".") not in common:
                    raise ValueError(f"Missing common licence {licence} for {source}")
        if digest not in texts:
            texts[digest] = (len(texts) + 1, text)
        return f"[{texts[digest][0]}] {source}"

    for name, entry in inventory.items():
        used = sorted(inputs.intersection(entry["inputs"]))
        if entry.get("system"):
            if not used:
                continue
            version = subprocess.check_output(["dpkg-query", "-W", "-f=${Version}", name], text=True)
            if version != entry["version"]:
                raise ValueError(f"Update system notices for {name} {version}")
        heading = f"{name} {entry['version']}\nLicence: {entry['licence']}"
        if "revision" in entry:
            heading += f"\nSource: {entry['location']} at {entry['revision']}"
        if used:
            heading += "\nLinked: " + ", ".join(used)
        print(heading)
        refs = [reference(path, digest) for path, digest in entry["texts"].items()]
        parts.append("\n".join([heading, *refs]))
    parts.append("Common licence texts referenced by the distribution\n" + "\n".join(
        reference(path, digest) for path, digest in common.items()))
    parts.extend(f"[{index}]\n{text}" for index, text in texts.values())
    (folder / "THIRD-PARTY-NOTICES").write_text("\n\n".join(parts) + "\n", encoding="utf-8")


if __name__ == "__main__":
    book = json.loads(Path("Packaging/notices.json").read_text())
    check(book["components"], json.loads(Path("Package.resolved").read_text())["pins"])
    if sys.argv[1:] != ["check"]:
        traces, destination = sys.argv[1:]
        build(book["components"], book["common"], Path(traces), Path(destination))
