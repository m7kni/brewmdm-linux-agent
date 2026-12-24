"""Drive one KVM guest over its second serial port. Only print verified milestones."""

from collections import deque
import json
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile


# The first serial port also carries firmware, cloud-init and arbitrary package output.
# Export a projection of the guest journal, never the raw stream or browser responses.
UNITS = {
    name + ".service" for name in (
        "cloud-final", "lifecycle", "brewmdm-agent", "brewmdm-report", "brewmdm-signer",
        "brewmdm-formula", "brewmdm-inspect", "brewmdm-refresh@brewmdm-formula", "auditd",
    )
}


def event(entry):
    message = entry.get("MESSAGE")
    status = entry.get("EXIT_STATUS")
    if isinstance(status, str) and re.fullmatch("[0-9]{1,3}", status):
        return "exit " + status
    if not isinstance(message, str):
        return None
    if message in ("PROOF launch", "PROOF discarded committed result reply", "PROOF identical retry"):
        return message
    if re.fullmatch(r"PROOF inspected (?:install|upgrade|uninstall)(?: [0-9.,_]{1,80})?", message):
        return message
    for pattern, label in (
        ("unable to locate package|no match for argument|no package matches", "package unavailable"),
        ("failed to fetch|failed to download|could not resolve|curl: ", "download failed"),
        ("no space left on device", "disk full"), ("permission denied", "permission denied"),
        ("certificate verify failed|certificate problem", "certificate verification failed"),
        ("formula operations unavailable", "formula reader unavailable"),
        ("formula operation could not finish", "formula operation incomplete"),
        ("This device is not enrolled[.]", "not enrolled"), ("stored enrolment is damaged", "damaged enrolment"),
        ("Homebrew inventory could not be read", "inventory unreadable"),
        ("This device is enrolled[.]", "enrolled"), ("could not start safely", "unsafe start"),
        ("could not confirm delivery", "delivery unconfirmed"),
        ("did not confirm the last report", "report refused"),
        ("could not prepare its report", "report preparation failed"),
        ("could not prepare device facts", "device facts unavailable"),
        ("delivery of device facts is uncertain", "device facts unconfirmed"),
        ("machine ID is missing or changed", "machine ID is missing or changed"),
        ("report could not be stored", "report storage full"),
        ("device key service did not answer", "signer unavailable"),
        ("no usable observation", "missing inventory"), ("refused the token", "enrolment refused"),
        ("service isolation or socket", "service isolation or socket unavailable"),
        ("timed out|timeout", "timeout"), ("failed|failure|error:", "failed"),
        ("starting ", "starting"), ("started ", "started"), ("finished |deactivated successfully", "finished"),
    ):
        if re.search(pattern, message, re.I):
            return label
    return None


def boot_event(line):
    # Only copy fixed markers. The rest of the console can include credentials.
    match = re.search(r"BdsDxe: (?:loading|starting|failed to load|failed to start) Boot[0-9A-Fa-f]{4}", line)
    if match:
        return match[0]
    for marker in ("Kernel panic", "Linux version", "Cloud-init v.", "Emergency mode",
                   "VFS: Unable to mount root fs", "UEFI Interactive Shell", "No bootable device"):
        if marker in line:
            return marker
    return None


def journal(path):
    records = deque(maxlen=300)
    if path.exists():
        with path.open("rb") as stream:
            # Bound memory even for a serial stream without newlines.
            stream.seek(max(0, path.stat().st_size - 4 * 1024 * 1024))
            for raw in stream:
                if not raw.startswith(b"{"):
                    if marker := boot_event(raw.decode("utf-8", "replace")):
                        records.append("Console " + marker)
                    continue
                try:
                    entry = json.loads(raw)
                except (ValueError, RecursionError):
                    continue
                if not isinstance(entry, dict):
                    continue
                unit = entry.get("UNIT", entry.get("_SYSTEMD_UNIT"))
                if not isinstance(unit, str) or unit not in UNITS:
                    continue
                label = event(entry)
                if label:
                    stamp = entry.get("__MONOTONIC_TIMESTAMP", "")
                    time = stamp if isinstance(stamp, str) and re.fullmatch("[0-9]{1,16}", stamp) else "?"
                    records.append(f"{time}us {unit} {label}")
    print("\n".join(records) or "No recognised guest journal events reached the runner.")


def check_operations(stage, rows):
    expected = [("install", "cancelled")]
    if stage != "Cancelled":
        expected.append(("install", "succeeded"))
    if stage in ("Running", "Upgraded", "Removed"):
        expected.append(("upgrade", "running" if stage == "Running" else "succeeded"))
    if stage == "Removed":
        expected.append(("uninstall", "succeeded"))
    # Only emit known verbs and target states. The response also carries
    # identifiers, creator details and arbitrary package names.
    states = {"queued", "offered", "acknowledged", "running", "succeeded", "failed",
              "cancelled", "expired", "targetAuthorityRevoked"}
    actual = []
    for row in rows:
        operation = row["operation"]
        kind = operation["kind"]
        verb = kind.removeprefix("homebrew-") if kind in (
            "homebrew-install", "homebrew-upgrade", "homebrew-uninstall") else "unknown"
        if operation["target"] != {"kind": "formula", "identity": "homebrew/core/tree"}:
            verb = "unexpected-target"
        counts = row["targetCounts"]
        if not all(key in states and type(value) is int and value in (0, 1) for key, value in counts.items()):
            outcome = "invalid-counts"
        elif sum(counts.values()) != 1:
            outcome = "not-single-target"
        else:
            outcome = next(key for key, value in counts.items() if value)
        actual.append((verb, outcome))
    if sorted(actual) != sorted(expected):
        summary = ", ".join(f"{verb} {outcome}" for verb, outcome in actual) or "no rows"
        raise RuntimeError(f"Wrong operation outcomes at {stage}, received {summary}")


def drive(guest, read, send, console, bootstrap):
    def receive():
        line = read()
        if line.startswith("avc "):
            while line.startswith("avc "):
                record = re.fullmatch(
                    r"avc (AVC|USER_AVC) ([a-zA-Z0-9_:.,?-]+) ([a-zA-Z0-9_:.,?-]+) "
                    r"([a-z0-9_?]+) ([a-z0-9_,?]+) ([a-zA-Z0-9_.()+?-]{1,15})", line)
                if not record:
                    raise RuntimeError("Invalid guest denial diagnostics")
                print(f"type={record[1]} scontext={record[2]} tcontext={record[3]} "
                      f"tclass={record[4]} permission={record[5]} comm={record[6]}", file=sys.stderr)
                line = read()
            raise RuntimeError("Guest recorded SELinux denials")
        if line.startswith("report "):
            logs = []
            units = []
            for _ in range(9):
                if line.startswith("report log "):
                    label = event({"MESSAGE": line.removeprefix("report log ")})
                    if label:
                        logs.append(label)
                elif re.fullmatch(r"report unit brewmdm-(?:agent|report) exit [0-9]{1,3} result "
                                  r"(?:success|exit-code|signal|core-dump|timeout|resources|protocol|"
                                  r"watchdog|start-limit-hit|oom-kill)", line):
                    units.append(line.removeprefix("report unit "))
                elif re.fullmatch(r"report failed expected [0-9]{1,3} job "
                                  r"(?:done|failed|missing|dependency|timeout|canceled|unexpected)", line):
                    raise RuntimeError("Guest " + ", ".join([line, *units, *logs]))
                else:
                    break
                line = read()
            raise RuntimeError("Invalid guest report diagnostics")
        if line == "failed line 0":
            raise RuntimeError("Guest cloud-init setup failed")
        if re.fullmatch(r"cloud-init (?:journal|mount|copy|start) exit [0-9]{1,3}", line):
            raise RuntimeError(f"Guest {line}")
        failure = re.fullmatch(r"failed line ([0-9]{1,5})(?: exit [0-9]{1,3})?", line)
        if failure:
            number = int(failure[1])
            source = Path(__file__).with_name("lifecycle-guest.sh").read_text().splitlines()
            command = source[number - 1].strip() if 0 < number <= len(source) else "unknown command"
            raise RuntimeError(f"Guest {line} at {command}")
        status = re.fullmatch(r"agent exit ([0-9]{1,3}) expected ([0-9]{1,3})", line)
        if status:
            raise RuntimeError(f"Guest agent exit {status[1]}, expected {status[2]}")
        if not line:
            raise RuntimeError("Guest serial channel closed before the proof completed")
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
    if guest == "fedora":
        policy = receive()
        version = re.fullmatch(r"selinux-policy-targeted-([0-9]{2})\.([0-9]{1,4})-[0-9.]+\.fc44\.noarch", policy)
        if not version:
            raise RuntimeError("Missing or invalid Fedora SELinux policy version")
        print(policy, flush=True)
        if tuple(map(int, version.groups())) < (44, 4):
            raise RuntimeError("The guest requires selinux-policy-targeted 44.4 or later")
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


def browser(action):
    # Selenium errors can include rendered page text, and API errors the response body.
    script = "console" if action == "token" else "actions"
    try:
        result = subprocess.run(["docker", "compose", "exec", "-T", "browser", "python3", "-I",
                                 f"/proof/{script}.py", action], capture_output=True, text=True, timeout=240)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f"Console {action} timed out after 240 seconds") from None
    if result.returncode:
        reason = f"browser exit {result.returncode}"
        if match := re.search(r"answered ([0-9]{3}):", result.stderr):
            reason = "HTTP " + match[1]
        for known in ("The page did not become ready", "Missing Linux formula reader",
                      "The console inventory does not match the expected kegs", "Connection refused"):
            if known in result.stderr:
                reason = known
                break
        raise RuntimeError(f"Console {action} failed with {reason}")
    return result.stdout


def evidence(stream):
    # Firmware writes terminal escapes and boot messages to both serial ports.
    # Ignore unframed bytes, including fragments of long lines, within the boot alarm.
    start = True
    while line := stream.readline(256):
        if start and line.startswith("BREWMDM "):
            if not line.endswith("\n"):
                raise RuntimeError("Incomplete guest evidence")
            return line.removeprefix("BREWMDM ").removesuffix("\n")
        start = line.endswith("\n")
    return ""


def diagnose(vm, errors):
    try:
        status = vm.wait(timeout=1)
    except subprocess.TimeoutExpired:
        vm.kill()
        status = vm.wait()
        print("QEMU was still running when the driver stopped it", file=sys.stderr)
    print(f"QEMU exited with status {status}", file=sys.stderr)
    # Keep stderr out of the protocol pipe. A guest can produce arbitrary text,
    # so expose only recognised diagnostics, never paths or command lines.
    errors.seek(max(0, errors.tell() - 65536))
    lines = errors.read().decode("utf-8", "replace").splitlines()
    if not lines:
        print("QEMU stderr was empty", file=sys.stderr)
    for line in lines[-12:]:
        failure = re.search(
            r"(?:failed to initialize kvm|Could not access KVM kernel module): "
            r"(?:Permission denied|No such file or directory|Operation not permitted|Device or resource busy)",
            line)
        label = next((part for part in (
            "Could not open", "Permission denied", "No such file or directory", "Cannot allocate memory",
            "cannot set up guest memory", "invalid accelerator", "doesn't support requested feature",
            "unable to find CPU model", "Image is not in qcow2 format", "Failed to get write lock",
            "KVM internal error", "KVM entry failed", "terminating on signal",
        ) if part in line), "unrecognised output withheld")
        print("QEMU stderr:", failure[0] if failure else label, file=sys.stderr)


def main(guest, command):
    def control(*args):
        return subprocess.check_output(["docker", "compose", *args], text=True, stderr=subprocess.DEVNULL, timeout=240).strip()

    def console(action):
        print("Console", action, flush=True)
        rows = browser(action)
        if action in ("Cancelled", "Installed", "Running", "Upgraded", "Removed"):
            check_operations(action, json.loads(rows))

    def bootstrap():
        return control("exec", "-T", "postgres", "psql", "-U", "brewmdm_migration", "-d", "brewmdm", "-Atc",
                       "SELECT encode(sha256(bootstrap_transport),'hex') FROM policy_bootstrap_entitlements "
                       "WHERE issued_at IS NOT NULL")

    def boot_timeout(_signum, _frame):
        raise TimeoutError("No guest response within five minutes of boot")

    with tempfile.TemporaryFile() as errors, subprocess.Popen(
        command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors, text=True, errors="replace"
    ) as vm:
        try:
            def send(label):
                print(label, file=vm.stdin, flush=True)
                if label == "reboot":
                    signal.alarm(300)

            def read():
                line = evidence(vm.stdout)
                signal.alarm(0)
                return line

            signal.signal(signal.SIGALRM, boot_timeout)
            signal.alarm(300)
            drive(guest, read, send, console, bootstrap)
            if vm.wait(timeout=90):
                raise RuntimeError("Guest did not shut down cleanly")
        except BaseException:
            signal.alarm(0)
            diagnose(vm, errors)
            raise
        finally:
            signal.alarm(0)


if __name__ == "__main__":
    if sys.argv[1] == "--journal":
        journal(Path(sys.argv[2]))
    elif sys.argv[1] == "--browser":
        sys.stdout.write(browser(sys.argv[2]))
    else:
        main(sys.argv[1], sys.argv[2:])
