#!/usr/bin/env bash
# Enrol the packaged agent under a real systemd, with the packaged signer and a stand-in server.
# Called by systemd-proof.sh after signer-proof.sh, with the package installed and its path as argument.
# It needs the Homebrew that systemd-proof.sh installed, with the formula hello, and removes that formula.
set -Eeuo pipefail
if [[ ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted || $(id -u) != 0 ]]; then
    echo 'enrol-proof.sh changes the whole machine: run it only as root on a disposable GitHub-hosted runner' >&2
    exit 2
fi
trap 'echo "enrol proof failed at line $LINENO" >&2; cat "${work:-}/err" >&2 || true; journalctl -u brewmdm-signer.service -u brewmdm-agent.service -u brewmdm-report.service -u brewmdm-enrol-server.service -n 80 --no-pager >&2' ERR

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
signer=brewmdm-signer.service
daemon=brewmdm-agent.service
binding=/var/lib/brewmdm/enrolment-binding.v5
request=/run/brewmdm-enrolment/request.json
observation=/run/brewmdm-report/snapshot.json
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
    test "$status" -eq 1
    test ! -s "$work/out"
    grep -Fq "$text" "$work/err"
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
        if [[ $(steps) == *inventory-repeated ]]; then break; fi
        sleep 0.5
    done
    for _ in $(seq 50); do
        if [[ $(systemctl show "$daemon" -p ActiveState --value) == inactive ]]; then break; fi
        sleep 0.2
    done
    test "$(systemctl show "$daemon" -p ActiveState --value)" = inactive
}
# The status of an enrolled device, which must not start the daemon.
status_is_local() {
    local before
    before=$(systemctl show "$daemon" -p InvocationID -p ExecMainStartTimestampMonotonic)
    test "$(brewmdm status)" = 'This device is enrolled.'
    test "$(systemctl show "$daemon" -p InvocationID -p ExecMainStartTimestampMonotonic)" = "$before"
}
packages() { python3 -c 'import json, sys; print(*[name for line in open(sys.argv[1]) for name in json.loads(line).get("packages", [])])' "$log"; }
no_enrolment() {
    test ! -e "$binding"
    test "$(stat -c '%U %a %s' "$request")" = 'root 600 0'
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
test "$(steps)" = claim
no_enrolment

echo '== A redirect is not followed, and an answer that is too long is refused'
: >"$log"
fails 'The server gave no usable answer.' enrol 2
test "$(steps | tr ' ' '\n' | sort -u)" = claim
if grep -q elsewhere "$log"; then exit 1; fi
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
test "$(steps)" = claim
# The token is in the file now, and only root can read it.
test "$(stat -c '%U %a' "$request")" = 'root 600'
test -s "$request"
if runuser -u brewmdm -- cat "$request" >/dev/null 2>&1; then
    echo "The daemon's account can read the token" >&2
    exit 1
fi
agent=$(systemctl show "$daemon" -p MainPID --value)
grep -Eq '^Seccomp:[[:space:]]+2$' "/proc/$agent/status"
grep -Eq '^NoNewPrivs:[[:space:]]+1$' "/proc/$agent/status"
before=$(systemctl show "$signer" -p MainPID --value)
test "$agent" -ne 0
systemctl kill --signal=KILL "$signer"
# The server keeps this daemon waiting for 20 seconds, so only the end of the signer can end it here.
for _ in $(seq 25); do
    if [[ ! -e /proc/$agent ]]; then break; fi
    sleep 0.2
done
test ! -e "/proc/$agent"
wait "$waiting" || status=$?
test "$status" -eq 1
for _ in $(seq 50); do
    if [[ $(systemctl show "$signer" -p ActiveState --value) == active ]]; then break; fi
    sleep 0.2
done
test "$(systemctl show "$signer" -p ActiveState --value)" = active
test "$(systemctl show "$signer" -p MainPID --value)" != "$before"
# The daemon stopped with its signer. A weaker dependency would only start it again with the next one.
test "$(steps)" = claim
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
test "$(steps)" = claim
test "$(stat -c '%U %a' /run/brewmdm-enrolment/lock)" = 'root 600'
before=$(sha256sum "$request" /etc/brewmdm/agent.json)
agent=$(systemctl show "$daemon" -p MainPID --value)
fails 'Another enrolment is running on this machine.' brewmdm enrol --server https://other.example.test --token-file "$work/token"
fails 'This device is not enrolled.' brewmdm status
kill -KILL "$first"
wait "$first" || true
# The service manager still runs what the killed command started.
fails 'The agent service is still working.' brewmdm enrol --server https://other.example.test --token-file "$work/token"
test "$(sha256sum "$request" /etc/brewmdm/agent.json)" = "$before"
test "$(systemctl show "$daemon" -p MainPID --value)" = "$agent"
systemctl stop "$daemon"
fails 'The server refused the token.' enrol 9
no_enrolment

echo '== The daemon protects itself without the help of its unit'
systemctl stop "$daemon"
program=/usr/lib/brewmdm/brewmdm-agent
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
test "$(readlink "/proc/$alone/exe")" = "$program"
# No unit gave this process a filter, so the filter is its own.
grep -Eq '^Seccomp:[[:space:]]+2$' "/proc/$alone/status"
kill "$alone"
wait "$alone" || true
exec 9>&-
# The kernel does not protect a program that its account can read while it starts.
install -m 0755 "$program" /usr/local/libexec/brewmdm-readable-agent
for candidate in "$program:10" /usr/local/libexec/brewmdm-readable-agent:18; do
    status=0
    "${outside[@]}" "${candidate%:*}" </dev/null 2>"$work/err" || status=$?
    cat "$work/err"
    test "$status" -eq "${candidate#*:}"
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
test "$(steps)" = claim
agent=$(systemctl show "$daemon" -p MainPID --value)
before=$(systemctl show "$signer" -p MainPID --value)
test "$agent" -ne 0
dpkg --install "$package"
test ! -e "/proc/$agent"
test ! -e "/proc/$before"
test "$(systemctl show "$signer" -p ActiveState --value)" = active
# The new daemon asked the new signer for the key before it sent this second claim.
for _ in $(seq 50); do
    if [[ $(steps) == 'claim claim' ]]; then break; fi
    sleep 0.2
done
test "$(steps)" = 'claim claim'
new=$(systemctl show "$daemon" -p MainPID --value)
test "$new" -ne 0
test "$new" != "$agent"
systemctl stop "$daemon"
wait "$waiting" || status=$?
test "$status" -eq 1
no_enrolment

echo '== Without an enrolment nothing is observed or sent'
: >"$log"
systemctl start brewmdm-report.service
test "$(systemctl show brewmdm-report.service -p ConditionResult --value)" = no
test "$(stat -c '%U:%G %a %s' "$observation")" = 'root:brewmdm 640 0'
test ! -s "$log"
# The package's timer runs already. From here only this script asks for a report.
test "$(systemctl is-active brewmdm-report.timer)" = active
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
test "$(enrol 1)" = 'This device is enrolled.'
enrolled='claim proof challenge completion-lost completion-repeated'
test "$(steps)" = "$enrolled"
grep -Fq '"version": 3, "platform": "linux"' "$log"
test "$(stat -c '%U %a %h' "$binding")" = 'brewmdm 600 1'
test "$(stat -c '%U %a' /var/lib/brewmdm)" = 'brewmdm 700'
test "$(stat -c '%s' "$request")" = 0
journalctl --sync
if grep -Fq "$(token 1)" <<<"$(journalctl --after-cursor="$cursor" --no-pager)"; then
    echo 'The token is in the journal' >&2
    exit 1
fi

echo '== Before the first report, the status starts no service and sends nothing'
test "$(systemctl show "$daemon" -p ExecMainStatus --value)" = 0
status_is_local
test "$(steps)" = "$enrolled"
# The enrolment asked for the first report, which has observed nothing yet.
test "$(systemctl show brewmdm-report.service -p ActiveState --value)" = activating
test "$(stat -c '%s' "$observation")" = 0

echo '== The enrolment starts the first report, which is stored once although its answer is lost'
touch /run/brewmdm-proof-go
reported
rm -r "$hold" /run/brewmdm-proof-go
systemctl daemon-reload
test "$(steps)" = "$enrolled reader-10 reader-9 session inventory-lost inventory-repeated"
[[ " $(packages) " == *' hello '* ]]
test "$(stat -c '%U:%G %a' "$observation")" = 'root:brewmdm 640'
if runuser -u nobody -- cat "$observation" >/dev/null 2>&1; then
    echo 'Every account can read the observation' >&2
    exit 1
fi

echo '== With an older observation, the status sends nothing either'
test -s "$observation"
: >"$log"
status_is_local
test ! -s "$log"

echo '== Offline, a report fails and the device stays enrolled'
systemctl stop brewmdm-enrol-server.service
sudo -u linuxbrew -H env HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_AUTOREMOVE=1 /home/linuxbrew/.linuxbrew/bin/brew uninstall hello
systemctl start brewmdm-report.service
for _ in $(seq 240); do
    if [[ $(systemctl show "$daemon" -p ActiveState --value) == failed ]]; then break; fi
    sleep 0.5
done
test "$(systemctl show "$daemon" -p ExecMainStatus --value)" = 20
status_is_local

echo '== Online again, with a new signer process, the same device reports the change once'
serve
systemctl restart "$signer"
systemctl start brewmdm-report.service
reported
test "$(steps)" = 'reader-10 reader-9 session inventory-lost inventory-repeated'
[[ " $(packages) " != *' hello '* ]]

echo '== The status does not need the signer, and the enrolment is kept'
: >"$log"
systemctl stop "$signer"
status_is_local
systemctl start "$signer"
status_is_local
fails 'This device already has an enrolment.' enrol 1
test ! -s "$log"

echo '== A changed enrolment is reported and kept'
cp --preserve=all "$binding" "$work/binding"
printf 'X' | dd of="$binding" bs=1 seek=40 conv=notrunc status=none
changed=$(sha256sum "$binding")
fails 'The stored enrolment is damaged' brewmdm status
if systemctl start "$daemon"; then
    echo 'The daemon used a changed enrolment' >&2
    exit 1
fi
test "$(systemctl show "$daemon" -p ExecMainStatus --value)" = 16
fails 'This device already has an enrolment.' enrol 1
test "$(sha256sum "$binding")" = "$changed"
test ! -s "$log"
cp --preserve=all "$work/binding" "$binding"
test "$(brewmdm status)" = 'This device is enrolled.'

echo '== The signer refuses the daemon when it starts outside its service'
status=0
"${outside[@]}" "$program" </dev/null 2>"$work/err" || status=$?
cat "$work/err"
test "$status" -eq 15

echo '== The documented reset leaves a device without an enrolment or a key'
key=$(sha256sum </var/lib/brewmdm-identity/device-key.public.v1)
systemctl stop brewmdm-report.service "$daemon" "$signer"
rm -r /var/lib/brewmdm /var/lib/brewmdm-identity
fails 'This device is not enrolled.' brewmdm status
systemctl start brewmdm-report.service
test "$(systemctl show brewmdm-report.service -p ConditionResult --value)" = no
test ! -s "$log"
systemctl start "$signer"
test "$(sha256sum </var/lib/brewmdm-identity/device-key.public.v1)" != "$key"
systemctl stop "$signer"

systemctl stop brewmdm-enrol-server.service
rm -r "$work" /usr/local/share/ca-certificates/brewmdm-proof.crt
update-ca-certificates >/dev/null
echo 'enrol proof passed'
