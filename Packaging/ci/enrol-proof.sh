#!/usr/bin/env bash
# Enrol the packaged agent under a real systemd, with the packaged signer and a stand-in server.
# Called by systemd-proof.sh after signer-proof.sh, with the package installed and its path as argument.
# It needs the Homebrew that systemd-proof.sh installed, with the formula hello, and removes that formula.
set -Eeuo pipefail
if [[ ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted || $(id -u) != 0 ]]; then
    echo 'enrol-proof.sh changes the whole machine: run it only as root on a disposable GitHub-hosted runner' >&2
    exit 2
fi
# The lines that the script is at, the innermost first.
at() { echo "enrol proof failed at line $*" >&2; }
journal() {
    journalctl -u brewmdm-signer.service -u brewmdm-agent.service -u brewmdm-report.service \
        -u brewmdm-ubuntu-updates.service -u brewmdm-enrol-server.service -n "$1" --no-pager >&2
}
# Only the script itself reports: a trap in a subshell would write into the output that the script checks.
trap 'if ((BASH_SUBSHELL == 0)); then at "$LINENO" "${BASH_LINENO[@]}"; journal 200; fi' ERR

# A failed comparison shows what it found, and the script goes on, so that one run shows every difference.
# The end of the script fails if there was one.
failures=0
differs() {
    failures=$((failures + 1))
    at "${BASH_LINENO[@]:1}"
    printf '  %s\n' "$@" >&2
    journal 20
}
same() { [[ $1 == "$2" ]] || differs "expected: $2" "found:    $1"; }
other() { [[ $1 != "$2" ]] || differs "expected something other than: $2"; }
# For a condition that can only be true or false. A file that grep searched is shown.
holds() {
    "$@" || {
        differs "not true: $*"
        if [[ $1 == grep ]]; then tail -c 2000 "${!#}" >&2 || true; fi
    }
}
quiet() { [[ ! -s $log ]] || differs 'the server had requests:' "$(cat "$log")"; }

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
signer=brewmdm-signer.service
daemon=brewmdm-agent.service
binding=/var/lib/brewmdm/enrolment-binding.v5
request=/run/brewmdm-enrolment/request.json
observation=/run/brewmdm-report/snapshot.json
updates=/run/brewmdm-report/ubuntu-updates.json
collector=brewmdm-ubuntu-updates.service
# Manual publication retries exercise the original installers.
if [[ $(dpkg-query -W -f='${Version}' brewmdm) == 0.1.[12345] ]]; then collector=; fi
host=mdm.example.test
package=$(realpath "$1")
work=$(mktemp -d)
log=$work/requests

token() { python3 -c 'import base64, sys; print(base64.urlsafe_b64encode(bytes([int(sys.argv[1])]) * 32).rstrip(b"=").decode())' "$1"; }
steps() { python3 -c 'import json, sys; print(*[json.loads(line)["step"] for line in open(sys.argv[1])])' "$log"; }
enrol() { token "$1" | brewmdm enrol --server "https://$host" --name 'Build host'; }
# Runs a command that must fail, and checks what it tells the administrator.
fails() {
    local text=$1 status=0
    shift
    "$@" >"$work/out" 2>"$work/err" || status=$?
    cat "$work/err"
    same "$status" 1
    same "$(cat "$work/out")" ''
    holds grep -Fq "$text" "$work/err"
}
serve() {
    systemd-run --quiet --unit=brewmdm-enrol-server /usr/bin/python3 -I "$here/enrol-server.py" \
        "$work/certificate.pem" "$work/key.pem" "$log"
    for _ in $(seq 50); do
        if curl -s -o /dev/null "https://$host/"; then break; fi
        sleep 0.2
    done
    curl -s -o /dev/null "https://$host/"
    : >"$log"
}
# Waits until the server has a whole report and the daemon has ended.
reported() {
    for _ in $(seq 240); do
        if [[ $(steps) == *facts ]]; then break; fi
        sleep 0.5
    done
    for _ in $(seq 50); do
        if [[ $(systemctl show "$daemon" -p ActiveState --value) == inactive ]]; then break; fi
        sleep 0.2
    done
    same "$(systemctl show "$daemon" -p ActiveState --value)" inactive
}
# The first line is the answer. The second says what the command cannot know.
is_enrolled() { same "$(brewmdm status | head -n 1)" 'This device is enrolled.'; }
# The status of an enrolled device, which must not start the daemon.
status_is_local() {
    local before
    before=$(systemctl show "$daemon" -p InvocationID -p ExecMainStartTimestampMonotonic)
    is_enrolled
    same "$(systemctl show "$daemon" -p InvocationID -p ExecMainStartTimestampMonotonic)" "$before"
}
packages() { python3 -c 'import json, sys; print(*[name for line in open(sys.argv[1]) for name in json.loads(line).get("packages", [])])' "$log"; }
no_enrolment() {
    holds test ! -e "$binding"
    same "$(stat -c '%U %a %s' "$request")" 'root 600 0'
}

echo '== A server with a certificate that this machine trusts'
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$host" -addext "subjectAltName=DNS:$host" \
    -keyout "$work/key.pem" -out "$work/certificate.pem" 2>/dev/null
install -m 0644 "$work/certificate.pem" /usr/local/share/ca-certificates/brewmdm-proof.crt
update-ca-certificates >/dev/null
echo "127.0.0.1 $host" >>/etc/hosts
serve

echo '== Before an enrolment'
no_enrolment
fails 'This device is not enrolled.' brewmdm status

echo '== A refused token is tried once and leaves nothing'
fails 'The server refused the token.' enrol 9
same "$(steps)" claim
no_enrolment

echo '== A redirect is not followed, and an answer that is too long is refused'
: >"$log"
fails 'The server gave no usable answer.' enrol 2
same "$(steps | tr ' ' '\n' | sort -u)" claim
same "$(grep elsewhere "$log" || true)" ''
fails 'The server gave no usable answer.' enrol 3
no_enrolment

echo '== When the signer is replaced, the daemon that it knew stops'
: >"$log"
status=0
enrol 4 >"$work/out" 2>"$work/err" &
waiting=$!
for _ in $(seq 50); do
    if [[ -s $log ]]; then break; fi
    sleep 0.2
done
same "$(steps)" claim
# The token is in the file now, and only root can read it.
same "$(stat -c '%U %a' "$request")" 'root 600'
holds test -s "$request"
if runuser -u brewmdm -- cat "$request" >/dev/null 2>&1; then
    echo "The daemon's account can read the token" >&2
    exit 1
fi
agent=$(systemctl show "$daemon" -p MainPID --value)
holds grep -Eq '^Seccomp:[[:space:]]+2$' "/proc/$agent/status"
holds grep -Eq '^NoNewPrivs:[[:space:]]+1$' "/proc/$agent/status"
before=$(systemctl show "$signer" -p MainPID --value)
other "$agent" 0
systemctl kill --signal=KILL "$signer"
# The server keeps this daemon waiting for 20 seconds, so only the end of the signer can end it here.
for _ in $(seq 25); do
    if [[ ! -e /proc/$agent ]]; then break; fi
    sleep 0.2
done
holds test ! -e "/proc/$agent"
wait "$waiting" || status=$?
same "$status" 1
for _ in $(seq 50); do
    if [[ $(systemctl show "$signer" -p ActiveState --value) == active ]]; then break; fi
    sleep 0.2
done
same "$(systemctl show "$signer" -p ActiveState --value)" active
other "$(systemctl show "$signer" -p MainPID --value)" "$before"
# The daemon stopped with its signer. A weaker dependency would only start it again with the next one.
same "$(steps)" claim
no_enrolment

echo '== One enrolment runs at a time, and a killed command leaves no lock'
: >"$log"
token 4 >"$work/token"
brewmdm enrol --server "https://$host" --name 'Build host' --token-file "$work/token" >"$work/first.out" 2>&1 &
first=$!
for _ in $(seq 50); do
    if [[ -s $log ]]; then break; fi
    sleep 0.2
done
same "$(steps)" claim
same "$(stat -c '%U %a' /run/brewmdm-enrolment/lock)" 'root 600'
before=$(sha256sum "$request" /etc/brewmdm/agent.json)
agent=$(systemctl show "$daemon" -p MainPID --value)
fails 'Another enrolment is running on this machine.' brewmdm enrol --server https://other.example.test --token-file "$work/token"
fails 'This device is not enrolled.' brewmdm status
kill -KILL "$first"
wait "$first" || true
# The service manager still runs what the killed command started.
fails 'The agent service is still working.' brewmdm enrol --server https://other.example.test --token-file "$work/token"
same "$(sha256sum "$request" /etc/brewmdm/agent.json)" "$before"
same "$(systemctl show "$daemon" -p MainPID --value)" "$agent"
systemctl stop "$daemon"
fails 'The server refused the token.' enrol 9
no_enrolment

echo '== The daemon protects itself without the help of its unit'
systemctl stop "$daemon"
program=/usr/libexec/brewmdm-agent
# Like the service manager, chroot drops root's capabilities before it starts the program. setpriv keeps
# them until then, so the kernel would let the program be read and the daemon would refuse to run.
# The path is looked up here, because env clears PATH before it looks for a command.
outside=(env -i LD_LIBRARY_PATH=/usr/lib/brewmdm "$(command -v chroot)" --userspec=brewmdm:brewmdm --groups= /)
# It has settings and no enrolment, so it waits for a request on its standard input, which stays open here.
mkfifo "$work/request"
exec 9<>"$work/request"
"${outside[@]}" "$program" <"$work/request" 2>"$work/err" 9>&- &
alone=$!
for _ in $(seq 25); do
    if [[ $(readlink "/proc/$alone/exe" || true) == "$program" ]] && grep -Eq '^Seccomp:[[:space:]]+2$' "/proc/$alone/status"; then break; fi
    sleep 0.2
done
same "$(readlink "/proc/$alone/exe")" "$program"
# No unit gave this process a filter, so the filter is its own.
holds grep -Eq '^Seccomp:[[:space:]]+2$' "/proc/$alone/status"
kill "$alone"
wait "$alone" || true
exec 9>&-
# The kernel does not protect a program that its account can read while it starts.
install -m 0755 "$program" /usr/local/libexec/brewmdm-readable-agent
for candidate in "$program:10" /usr/local/libexec/brewmdm-readable-agent:18; do
    status=0
    "${outside[@]}" "${candidate%:*}" </dev/null 2>"$work/err" || status=$?
    cat "$work/err"
    same "$status" "${candidate#*:}"
done
rm /usr/local/libexec/brewmdm-readable-agent

echo '== A package upgrade during an enrolment replaces the signer and the daemon'
: >"$log"
status=0
enrol 4 >"$work/out" 2>"$work/err" &
waiting=$!
for _ in $(seq 50); do
    if [[ -s $log ]]; then break; fi
    sleep 0.2
done
same "$(steps)" claim
agent=$(systemctl show "$daemon" -p MainPID --value)
before=$(systemctl show "$signer" -p MainPID --value)
other "$agent" 0
dpkg --install "$package"
holds test ! -e "/proc/$agent"
holds test ! -e "/proc/$before"
same "$(systemctl show "$signer" -p ActiveState --value)" active
# The new daemon asked the new signer for the key before it sent this second claim.
for _ in $(seq 50); do
    if [[ $(steps) == 'claim claim' ]]; then break; fi
    sleep 0.2
done
same "$(steps)" 'claim claim'
new=$(systemctl show "$daemon" -p MainPID --value)
other "$new" 0
other "$new" "$agent"
systemctl stop "$daemon"
wait "$waiting" || status=$?
same "$status" 1
no_enrolment

echo '== Without an enrolment nothing is observed or sent'
: >"$log"
systemctl start brewmdm-report.service
same "$(systemctl show brewmdm-report.service -p ConditionResult --value)" no
same "$(stat -c '%U:%G %a %s' "$observation")" 'root:brewmdm 640 0'
if [[ -n $collector ]]; then
    same "$(systemctl show "$collector" -p ConditionResult --value)" no
    same "$(stat -c '%U:%G %a %s' "$updates")" 'root:brewmdm 640 0'
fi
quiet
# The package's timer runs already. From here only this script asks for a report.
same "$(systemctl is-active brewmdm-report.timer)" active
systemctl stop brewmdm-report.timer
# Hold the first report at its beginning, to look at the device before it has an observation.
hold=/run/systemd/system/brewmdm-report.service.d
mkdir -p "$hold"
cat >"$hold/proof.conf" <<EOF
[Service]
ExecStartPre=/bin/sh -c 'until test -e /run/brewmdm-proof-go; do sleep 0.2; done'
EOF
systemctl daemon-reload

echo '== A token enrols the device, although the answer to the completion is lost once'
: >"$log"
cursor=$(journalctl -n 0 --show-cursor | sed -n 's/^-- cursor: //p')
same "$(enrol 1)" 'This device is enrolled.'
enrolled='claim proof challenge completion-lost completion-repeated'
same "$(steps)" "$enrolled"
holds grep -Fq '"version": 3, "platform": "linux"' "$log"
same "$(stat -c '%U %a %h' "$binding")" 'brewmdm 600 1'
same "$(stat -c '%U %a' /var/lib/brewmdm)" 'brewmdm 700'
same "$(stat -c '%s' "$request")" 0
journalctl --sync
if grep -Fq "$(token 1)" <<<"$(journalctl --after-cursor="$cursor" --no-pager)"; then
    echo 'The token is in the journal' >&2
    exit 1
fi

echo '== Before the first report, the status starts no service and sends nothing'
same "$(systemctl show "$daemon" -p ExecMainStatus --value)" 0
status_is_local
same "$(steps)" "$enrolled"
# The report is queued until the offline collector finishes. The hold keeps
# the Homebrew observation from starting while we inspect the result.
for _ in $(seq 210); do
    if [[ $(systemctl show brewmdm-report.service -p ActiveState --value) == activating ]]; then break; fi
    sleep 0.5
done
same "$(systemctl show brewmdm-report.service -p ActiveState --value)" activating
same "$(stat -c '%s' "$observation")" 0
if [[ -n $collector ]]; then
    same "$(stat -c '%U:%G %a %h' "$updates")" 'root:brewmdm 640 1'
    runuser -u brewmdm -- /usr/bin/python3 -I -c '
import json, sys
result = json.load(open(sys.argv[1]))
assert (result["distribution"], result["release"]) == ("ubuntu", "24.04")
assert result["state"] == "complete", result["reason"]
assert isinstance(result["updates"], list)
' "$updates"
    if runuser -u nobody -- test -r "$updates"; then differs 'Every account can read the update assessment'; fi
fi

echo '== The enrolment starts the first report, which is stored once although its answer is lost'
touch /run/brewmdm-proof-go
reported
rm -r "$hold" /run/brewmdm-proof-go
systemctl daemon-reload
same "$(steps)" "$enrolled reader-1 session inventory-lost inventory-repeated facts"
same "$(packages)" hello
# shellcheck source=/dev/null
machine=$(. /etc/os-release && echo "$ID $VERSION_ID $(uname -r) $(uname -m | sed s/aarch64/arm64/)")
sent=$(python3 -c 'import json, sys; print(*[value for line in open(sys.argv[1]) for value in json.loads(line).get("machine", [])])' "$log")
same "$sent" "$machine"
assert_assessment() {
    python3 -c '
import json, sys
fact, = [item for item in map(json.loads, open(sys.argv[1])) if item["step"] == "facts"]
assert fact["revision"] == "brewmdm.device-facts/v5"
assert fact["updates"] == sys.argv[2], fact["updates"]
' "$log" "$1"
}
if [[ -n $collector ]]; then assert_assessment complete; fi
same "$(stat -c '%U:%G %a' "$observation")" 'root:brewmdm 640'
if runuser -u nobody -- cat "$observation" >/dev/null 2>&1; then
    echo 'Every account can read the observation' >&2
    exit 1
fi

echo '== With an older observation, the status sends nothing either'
holds test -s "$observation"
: >"$log"
status_is_local
quiet

echo '== Offline, a report fails and the device stays enrolled'
systemctl stop brewmdm-enrol-server.service
# With its own settings only: the runner's XDG_CONFIG_HOME names a directory that this account cannot write.
sudo -u linuxbrew env -i HOME=/home/linuxbrew PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C.UTF-8 \
    HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_AUTOREMOVE=1 /home/linuxbrew/.linuxbrew/bin/brew uninstall hello
systemctl start brewmdm-report.service
for _ in $(seq 240); do
    if [[ $(systemctl show "$daemon" -p ActiveState --value) == failed ]]; then break; fi
    sleep 0.5
done
same "$(systemctl show "$daemon" -p ExecMainStatus --value)" 20
status_is_local

echo '== Online again, with a new signer process, the same device reports the change once'
serve
systemctl restart "$signer"
if [[ -n $collector ]]; then
    echo '== A failed collector discards its previous assessment and inventory still reports'
    holds test -s "$updates"
    override=/run/systemd/system/$collector.d
    mkdir "$override"
    printf '%s\n' '[Service]' 'ExecStart=' 'ExecStart=/usr/bin/false' >"$override/fail.conf"
    systemctl daemon-reload
fi
systemctl start brewmdm-report.service
reported
same "$(steps)" 'reader-1 session inventory-lost inventory-repeated facts'
same "$(packages)" ''
if [[ -n $collector ]]; then
    assert_assessment unavailable
    same "$(systemctl show "$collector" -p Result --value)" exit-code
    same "$(stat -c '%s' "$updates")" 0
    rm "$override/fail.conf"
    rmdir "$override"
    systemctl daemon-reload
    systemctl reset-failed "$collector"
fi

echo '== The status does not need the signer, and the enrolment is kept'
: >"$log"
systemctl stop "$signer"
status_is_local
systemctl start "$signer"
status_is_local
fails 'This device already has an enrolment.' enrol 1
quiet

echo '== A device key that the signer would refuse is reported'
private=/var/lib/brewmdm-identity/device-key.v1
mv "$private" /root/device-key.v1
fails 'the files of its device key are missing or changed' brewmdm status
mv /root/device-key.v1 "$private"
chmod 0640 "$private"
fails 'the files of its device key are missing or changed' brewmdm status
chmod 0600 "$private"
status_is_local
quiet

echo '== A changed enrolment is reported and kept'
cp --preserve=all "$binding" "$work/binding"
byte=X
if [[ $(dd if="$binding" bs=1 skip=40 count=1 status=none) == X ]]; then byte=Y; fi
printf %s "$byte" | dd of="$binding" bs=1 seek=40 conv=notrunc status=none
changed=$(sha256sum "$binding")
fails 'The stored enrolment is damaged' brewmdm status
if systemctl start "$daemon"; then
    echo 'The daemon used a changed enrolment' >&2
    exit 1
fi
same "$(systemctl show "$daemon" -p ExecMainStatus --value)" 16
fails 'This device already has an enrolment.' enrol 1
same "$(sha256sum "$binding")" "$changed"
quiet
cp --preserve=all "$work/binding" "$binding"
is_enrolled

echo '== The signer refuses the daemon when it starts outside its service'
status=0
"${outside[@]}" "$program" </dev/null 2>"$work/err" || status=$?
cat "$work/err"
same "$status" 15

echo '== The documented reset leaves a device without an enrolment or a key'
key=$(sha256sum </var/lib/brewmdm-identity/device-key.public.v1)
systemctl stop brewmdm-report.service "$daemon" "$signer"
rm -r /var/lib/brewmdm /var/lib/brewmdm-identity
fails 'This device is not enrolled.' brewmdm status
systemctl start brewmdm-report.service
same "$(systemctl show brewmdm-report.service -p ConditionResult --value)" no
quiet
systemctl start "$signer"
other "$(sha256sum </var/lib/brewmdm-identity/device-key.public.v1)" "$key"
systemctl stop "$signer"

systemctl stop brewmdm-enrol-server.service
rm -r "$work" /usr/local/share/ca-certificates/brewmdm-proof.crt
update-ca-certificates >/dev/null
if ((failures > 0)); then
    echo "enrol proof failed: $failures differences, shown above" >&2
    exit 1
fi
echo 'enrol proof passed'
