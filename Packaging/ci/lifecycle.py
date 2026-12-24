"""Drive one KVM guest over its second serial port. Only print verified milestones."""

import json
import re
import subprocess
import sys


def check_operations(stage, rows):
    expected = [("install", "cancelled")]
    if stage != "Cancelled":
        expected.append(("install", "succeeded"))
    if stage in ("Running", "Upgraded", "Removed"):
        expected.append(("upgrade", "running" if stage == "Running" else "succeeded"))
    if stage == "Removed":
        expected.append(("uninstall", "succeeded"))
    actual = []
    for row in rows:
        operation = row["operation"]
        if not operation["kind"].startswith("homebrew-"):
            raise RuntimeError("Unexpected operation kind")
        if operation["target"] != {"kind": "formula", "identity": "homebrew/core/tree"}:
            raise RuntimeError("Unexpected operation target")
        counts = row["targetCounts"]
        if sum(counts.values()) != 1:
            raise RuntimeError("Expected a single target")
        actual.append((operation["kind"].removeprefix("homebrew-"), next(k for k, v in counts.items() if v)))
    if sorted(actual) != sorted(expected):
        raise RuntimeError(f"Wrong operation outcomes at {stage}")


def drive(guest, read, send, console, bootstrap):
    def receive():
        line = read()
        if line == "failed line 0":
            raise RuntimeError("Guest cloud-init setup failed")
        if re.fullmatch(r"failed line [0-9]+", line):
            raise RuntimeError(f"Guest {line}")
        return line

    def expect(value):
        if receive() != value:
            raise RuntimeError(f"Missing or wrong guest evidence for {value.split()[0]}")
        print(value, flush=True)

    def boot(label):
        line = receive()
        if not re.fullmatch(label + r" [a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}", line):
            raise RuntimeError(f"Expected boot ID for {label}")
        print(label, flush=True)
        return line.rsplit(" ", 1)[1]

    expect("fedora enforcing" if guest == "fedora" else "ubuntu")
    # Wait for enrolment before looking up the one issued bootstrap.
    line = receive()
    digest = bootstrap()
    if not re.fullmatch("[a-f0-9]{64}", digest) or line != "bootstrap " + digest:
        raise RuntimeError("Bootstrap does not match the server")
    send("trust")
    expect("reader ready")
    console("Cancel")
    send("cancel")
    expect("cancelled launches=0")
    console("Cancelled")
    console("Install")
    send("install")
    expect("inspected install 2.2.1")
    expect("discarded committed result reply")
    console("Installed")
    send("retry")
    expect("identical retry launches=1")
    console("Upgrade")
    send("upgrade")
    line = receive()
    upgrade = re.fullmatch(r"inspected upgrade 2\.2\.1,([0-9]+(?:[._][0-9]+)*)", line)
    if not upgrade or tuple(map(int, re.split("[._]", upgrade[1]))) <= (2, 2, 1):
        raise RuntimeError("Inspector did not find both the old and a newer keg")
    print(line, flush=True)
    first = boot("result pending")
    console("Running")
    send("reboot")
    if boot("rebooted") == first:
        raise RuntimeError("The guest did not reboot")
    send("recover")
    expect("recovered launches=2")
    console("Upgraded")
    console("Remove")
    send("remove")
    expect("inspected uninstall")
    expect("removed launches=3")
    console("Removed")
    send("finish")
    if guest == "fedora":
        expect("denials=0")
    expect("done")


def main(guest, command):
    def control(*args):
        return subprocess.check_output(["docker", "compose", *args], text=True, stderr=subprocess.DEVNULL, timeout=240).strip()

    def console(action):
        print("Console", action, flush=True)
        rows = control("exec", "-T", "browser", "python3", "-I", "/proof/actions.py", action)
        if action in ("Cancelled", "Installed", "Running", "Upgraded", "Removed"):
            check_operations(action, json.loads(rows))

    def bootstrap():
        return control("exec", "-T", "postgres", "psql", "-U", "brewmdm_migration", "-d", "brewmdm", "-Atc",
                       "SELECT encode(sha256(bootstrap_transport),'hex') FROM policy_bootstrap_entitlements "
                       "WHERE issued_at IS NOT NULL")

    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as vm:
        try:
            def send(label):
                print(label, file=vm.stdin, flush=True)
            drive(guest, lambda: vm.stdout.readline(128).strip(), send, console, bootstrap)
            if vm.wait(timeout=90):
                raise RuntimeError("Guest did not shut down cleanly")
        finally:
            if vm.poll() is None:
                vm.kill()


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2:])
