#!/usr/bin/env bash
# Start the packaged brewmdm.service under a real systemd against a fresh Homebrew from the official
# installer, then show that the two faults it was fixed for still bite without their fixes.
set -euo pipefail
if [[ ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted || $(id -u) != 0 ]]; then
    echo 'systemd-proof.sh changes the whole machine: run it only as root on a disposable GitHub-hosted runner' >&2
    exit 2
fi
trap 'echo "systemd proof failed at line $LINENO" >&2' ERR
test "$(cat /proc/1/comm)" = systemd

package=$(realpath "$1")
source=$(cd -- "$(dirname -- "$0")" && pwd -P)
brew=/home/linuxbrew/.linuxbrew/bin/brew
unit=brewmdm.service
dropin=/etc/systemd/system/$unit.d
# The official installer at a reviewed commit. It installs the current Homebrew release.
installer=6e00322e1cb8d4a9f048a35857771ab8a3f4eb00
work=$(mktemp -d)
sudoers=/etc/sudoers.d/brewmdm-proof-install
trap 'rm -rf -- "$work" "$sudoers"' EXIT
cd /

# As the account that owns Homebrew, without the runner's own settings: its XDG_CONFIG_HOME names a
# directory that this account cannot write.
as_linuxbrew() {
    sudo -u linuxbrew env -i HOME=/home/linuxbrew PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C.UTF-8 "$@"
}

echo '== Install Homebrew with the official installer, as its own account'
# The runner image ships a Homebrew. Move it aside so that this one is a fresh install.
if [[ -e /home/linuxbrew ]]; then mv /home/linuxbrew /home/linuxbrew.image; fi
id linuxbrew >/dev/null 2>&1 || useradd -d /home/linuxbrew -s /bin/bash linuxbrew
install -d -m 0755 -o linuxbrew -g linuxbrew /home/linuxbrew
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y build-essential procps curl file git
curl -fsSL --retry 3 "https://raw.githubusercontent.com/Homebrew/install/$installer/install.sh" -o "$work/install.sh"
chmod 0755 "$work"
chmod 0644 "$work/install.sh"
echo 'linuxbrew ALL=(ALL) NOPASSWD:ALL' >"$sudoers"
chmod 0440 "$sudoers"
as_linuxbrew NONINTERACTIVE=1 bash "$work/install.sh"
rm "$sudoers"
as_linuxbrew "$brew" install hello
version=$(as_linuxbrew "$brew" --version | head -n 1)
echo "$version"
[[ $version =~ ^Homebrew\ ([0-9]+)\. ]]
((BASH_REMATCH[1] >= 7))

echo '== Install the package built by this run: it starts the metadata refresh by itself'
DEBIAN_FRONTEND=noninteractive apt-get install -y "$package"
systemctl daemon-reload

observe() { runuser -u brewmdm -- timeout -k 2s 90s brewmdm observe "$@" </dev/null; }
mark() { cursor=$(journalctl -n 0 --show-cursor | sed -n 's/^-- cursor: //p'); }
unit_log() {
    journalctl --sync
    journalctl -u "$unit" --after-cursor="$cursor" --no-pager | tee "$work/journal"
}
property() { systemctl show "$unit" -p "$1" --value; }
start_succeeds() {
    mark
    local started=$SECONDS status=0
    systemctl start "$unit" || status=$?
    echo "systemctl start exited $status after $((SECONDS - started))s"
    unit_log
    systemctl show "$unit" -p Result -p ExecMainStatus -p PrivateNetwork -p RestrictAddressFamilies
    test "$status" -eq 0
    test "$(property Result)" = success
    test "$(property ExecMainStatus)" = 0
}

refresh=brewmdm-refresh@linuxbrew
cache=/var/cache/brewmdm/homebrew
test "$(systemctl is-enabled "$refresh.timer")" = enabled
test "$(systemctl is-active "$refresh.timer")" = active
# Nothing here starts the service: the installation did.
for _ in $(seq 120); do
    state=$(systemctl show "$refresh.service" -p ActiveState --value)
    if [[ $state == failed || ($state == inactive && -L $cache/api) ]]; then break; fi
    sleep 5
done
journalctl -u "$refresh.service" --no-pager
test -L "$cache/api"
test "$(systemctl show "$refresh.service" -p Result --value)" = success
test "$(systemctl show "$refresh.service" -p User --value)" = linuxbrew
test "$(stat -L -c %U "$cache/api")" = linuxbrew
test -z "$(find -L "$cache/api" \( -perm /022 -o ! -user linuxbrew \) -print)"

observe_fails() {
    local status=0
    observe >"$work/out" 2>"$work/err" || status=$?
    cat "$work/err"
    test "$status" -eq 1
    test ! -s "$work/out"
    grep -Fxq "unavailable: $1" "$work/err"
}
observes_hello() {
    observe >"$work/out"
    grep -Fq '"token":"hello"' "$work/out"
}

echo '== Without a staged cache the observer reports unavailable'
mv "$cache/api" "$cache/api.aside"
observe_fails 'Homebrew inventory could not be read or was incomplete'
mv "$cache/api.aside" "$cache/api"

echo '== Old metadata is reported, and the next refresh replaces it'
touch -d '8 days ago' "$cache"/api/internal/packages.*.jws.json
observe_fails 'staged Homebrew metadata is more than seven days old'
systemctl start "$refresh.service"
observes_hello

echo '== A refresh that cannot download keeps the previous cache'
current=$(readlink "$cache/api")
install -d -m 0755 "/etc/systemd/system/$refresh.service.d"
printf '[Service]\nPrivateNetwork=yes\n' >"/etc/systemd/system/$refresh.service.d/offline.conf"
systemctl daemon-reload
status=0
systemctl start "$refresh.service" || status=$?
test "$status" -ne 0
test "$(readlink "$cache/api")" = "$current"
observes_hello
rm "/etc/systemd/system/$refresh.service.d/offline.conf"
systemctl daemon-reload
systemctl reset-failed "$refresh.service"

echo '== Start the unit as packaged'
test ! -e "$dropin"
start_succeeds
if grep -q 'wakeup socket pair' "$work/journal"; then
    echo 'The packaged unit still blocks the socket pair that Foundation needs' >&2
    exit 1
fi

echo '== PrivateNetwork applied: only loopback, in a namespace other than the host'
# systemd carries on without a private network where it cannot make one, so ask from inside the unit.
install -d -m 0755 /usr/local/libexec "$dropin"
cat >/usr/local/libexec/brewmdm-netns-probe <<'PROBE'
#!/bin/sh
echo "netns=$(readlink /proc/self/ns/net) interfaces=$(tail -n +3 /proc/self/net/dev | cut -d: -f1 | tr -d ' ' | tr '\n' ',')" >&2
PROBE
chmod 0755 /usr/local/libexec/brewmdm-netns-probe
printf '[Service]\nExecStartPost=/usr/local/libexec/brewmdm-netns-probe\n' >"$dropin/probe.conf"
systemctl daemon-reload
start_succeeds
host_netns=$(readlink /proc/1/ns/net)
grep -q 'netns=net:\[[0-9]*\] interfaces=lo,$' "$work/journal"
if grep -Fq "netns=$host_netns " "$work/journal"; then
    echo 'The unit ran in the host network namespace' >&2
    exit 1
fi
rm "$dropin/probe.conf"
systemctl daemon-reload

echo '== An unprivileged account observes the installed formula'
unshare --net runuser -u brewmdm -- /usr/bin/python3 -I - "$brew" "$cache" >"$work/serial-baseline.json" <<'PY'
import json
import subprocess
import sys
import time

brew, cache = sys.argv[1], sys.argv[2]
env = {
    "HOME": "/nonexistent",
    "PATH": "/usr/bin:/bin",
    "LC_ALL": "C.UTF-8",
    "HOMEBREW_NO_ANALYTICS": "1",
    "HOMEBREW_NO_ASK": "1",
    "HOMEBREW_NO_AUTO_UPDATE": "1",
    "HOMEBREW_NO_BOOTSNAP": "1",
    "HOMEBREW_CACHE": cache,
}

def timed(name, args):
    started = time.monotonic()
    res = subprocess.run([brew, *args], cwd="/", env=env, stdin=subprocess.DEVNULL, capture_output=True, check=True)
    ms = round((time.monotonic() - started) * 1000.0, 3)
    return {"probe": name, "durationMilliseconds": ms, "outputBytes": len(res.stdout), "succeeded": True}, res.stdout

probes = []
p_ver, _ = timed("version", ["--version"])
probes.append(p_ver)
p_inst, inst_out = timed("installed", ["info", "--json=v2", "--installed"])
probes.append(p_inst)
p_out, _ = timed("outdated", ["outdated", "--json=v2"])
probes.append(p_out)
p_names, _ = timed("formulaNames", ["list", "--formula", "-1"])
probes.append(p_names)
p_cellar, _ = timed("cellar", ["--cellar"])
probes.append(p_cellar)

installed_doc = json.loads(inst_out)
qualified = [f"{item['tap']}/{item['name']}" for item in installed_doc["formulae"]]
assert qualified, installed_doc
p_cat, _ = timed("catalogue", ["info", "--json=v2", "--formula", "--", *qualified])
probes.append(p_cat)

by_name = {p["probe"]: p for p in probes}
v1_names = ["version", "installed", "formulaNames", "cellar", "catalogue"]
v2_names = ["version", "installed", "outdated", "formulaNames", "cellar", "catalogue"]
summary = {
    "v1": {"format": "v1", "mode": "serial", "totalMilliseconds": round(sum(by_name[n]["durationMilliseconds"] for n in v1_names), 3), "probes": [by_name[n] for n in v1_names]},
    "v2": {"format": "v2", "mode": "serial", "totalMilliseconds": round(sum(by_name[n]["durationMilliseconds"] for n in v2_names), 3), "probes": [by_name[n] for n in v2_names]},
}
print(json.dumps(summary, sort_keys=True))
PY

for format in v1 v2; do
    args=()
    [[ $format == v1 ]] || args=(--format=v2)
    observe "${args[@]}" >"$work/out" 2>"$work/err"
    test -z "$(grep -Fxv 'The prefix lock is unavailable. This observation can overlap a package change.' "$work/err" || true)"
    test "$(wc -l <"$work/out")" -eq 1
    grep -Fq '"token":"hello"' "$work/out"
    echo "$format: $(wc -c <"$work/out") bytes, includes hello"
    observe "${args[@]}" --timings >"$work/timed-$format.out" 2>"$work/timed-$format.err"
    test "$(wc -l <"$work/timed-$format.out")" -eq 1
    grep -Fq '"token":"hello"' "$work/timed-$format.out"
done
/usr/bin/python3 -I - "$work/serial-baseline.json" "$work/timed-v1.err" "$work/timed-v2.err" <<'PY'
import json
import sys

with open(sys.argv[1], encoding="utf-8") as handle:
    baseline = json.load(handle)
expected = {
    "v1": ["version", "installed", "formulaNames", "cellar", "catalogue"],
    "v2": ["version", "installed", "outdated", "formulaNames", "cellar", "catalogue"],
}
for path, fmt in zip(sys.argv[2:], ("v1", "v2")):
    with open(path, encoding="utf-8") as handle:
        lines = [line.rstrip("\n") for line in handle]
    timings_lines = [line for line in lines if line.startswith("{")]
    other_lines = [line for line in lines if not line.startswith("{") and line != "The prefix lock is unavailable. This observation can overlap a package change."]
    assert not other_lines, other_lines
    assert len(timings_lines) == 1, lines
    after = json.loads(timings_lines[0])
    assert after["format"] == fmt, after
    assert after["mode"] == "parallel", after
    assert after["totalMilliseconds"] >= 0, after
    probes = after["probes"]
    assert [p["probe"] for p in probes] == expected[fmt], after
    assert all(p["succeeded"] and p["durationMilliseconds"] >= 0 for p in probes), after
    before = baseline[fmt]
    print(f"before ({fmt} serial): {json.dumps(before, sort_keys=True)}")
    print(f"after ({fmt} parallel): {json.dumps(after, sort_keys=True)}")
    delta_ms = round(before["totalMilliseconds"] - after["totalMilliseconds"], 3)
    print(f"comparison ({fmt}): before={before['totalMilliseconds']:.1f}ms after={after['totalMilliseconds']:.1f}ms saved={delta_ms:.1f}ms")
PY

echo '== Red: with AF_UNIX only, the unit runs into its start timeout'
printf '[Service]\nRestrictAddressFamilies=\nRestrictAddressFamilies=AF_UNIX\nTimeoutStartSec=30s\n' >"$dropin/red.conf"
systemctl daemon-reload
mark
status=0
systemctl start "$unit" || status=$?
unit_log
test "$status" -ne 0
test "$(property Result)" = timeout
grep -q 'Could not create wakeup socket pair' "$work/journal"
rm "$dropin/red.conf"
systemctl daemon-reload
systemctl reset-failed "$unit"
start_succeeds

echo '== Red: without HOMEBREW_NO_BOOTSNAP, Homebrew cannot use the read-only cache'
# Offline, as the observer's account, with the observer's environment.
homebrew_info() {
    unshare --net runuser -u brewmdm -- env -i HOME=/nonexistent PATH=/usr/bin:/bin LC_ALL=C.UTF-8 \
        HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_ASK=1 HOMEBREW_NO_AUTO_UPDATE=1 \
        HOMEBREW_CACHE=/var/cache/brewmdm/homebrew "$@" "$brew" info --json=v2 --installed </dev/null
}
status=0
homebrew_info >"$work/out" 2>"$work/err" || status=$?
head -n 5 "$work/err"
test "$status" -ne 0
grep -q 'Permission denied.*bootsnap' "$work/err"
homebrew_info HOMEBREW_NO_BOOTSNAP=1 >"$work/out"
grep -q '"name": *"hello"' "$work/out"

bash "$source/signer-proof.sh" "$package"
bash "$source/enrol-proof.sh" "$package"
bash "$source/joined-proof.sh" "$(dirname "$package")/../linux-observe.tar"

echo '== Removing the package stops the refresh, even one that runs without being enabled'
systemctl disable "$refresh.timer"
systemctl start "$refresh.timer"
test "$(systemctl is-active "$refresh.timer")" = active
apt-get remove -y brewmdm
test ! -L "/etc/systemd/system/timers.target.wants/$refresh.timer"
test "$(systemctl is-active "$refresh.timer" || true)" != active
test "$(systemctl is-active "$refresh.service" || true)" != active
test "$(systemctl is-active brewmdm-report.timer || true)" != active

echo "systemd proof passed: $version, $(. /etc/os-release && echo "$PRETTY_NAME"), $(uname -m)"
