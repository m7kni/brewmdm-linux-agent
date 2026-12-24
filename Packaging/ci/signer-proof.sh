#!/usr/bin/env bash
# Run the packaged signer under a real systemd. Called by systemd-proof.sh, with the package installed.
# A client stands in for the daemon, in a service with the daemon's name, because the daemon asks only
# for what an enrolment needs.
set -Eeuo pipefail
if [[ ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted || $(id -u) != 0 ]]; then
    echo 'signer-proof.sh changes the whole machine: run it only as root on a disposable GitHub-hosted runner' >&2
    exit 2
fi
trap 'echo "signer proof failed at line $LINENO" >&2; journalctl -u brewmdm-signer.service -u brewmdm-agent.service -n 60 --no-pager >&2' ERR

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
published=$here/../../.private-dependencies/protocol/vectors/valid/linux-signer-purposes-v1.json
signer=brewmdm-signer.service
daemon=brewmdm-agent.service
program=/usr/libexec/brewmdm-agent
state=/var/lib/brewmdm-identity
client=/usr/local/libexec/brewmdm-signer-client.py
vectors=/usr/local/libexec/brewmdm-signer-vectors.json
package=$(realpath "$1")
unit=/etc/systemd/system/$daemon
install -D -m 0644 "$here/signer-client.py" "$client"
install -m 0644 "$published" "$vectors"

mark() { cursor=$(journalctl -n 0 --show-cursor | sed -n 's/^-- cursor: //p'); }
log() {
    journalctl --sync
    journalctl -u "$1" --after-cursor="$cursor" --no-pager -o cat
}
main_pid() { systemctl show "$signer" -p MainPID --value; }
start_signer() {
    systemctl reset-failed "$signer" 2>/dev/null || true
    systemctl restart "$signer"
}
not_ready() {
    mark
    systemctl stop "$signer"
    systemctl reset-failed "$signer" 2>/dev/null || true
    if systemctl start "$signer"; then
        echo "The signer became ready although $1" >&2
        return 1
    fi
    test "$(systemctl show "$signer" -p ExecMainStatus --value)" = 78
    log "$signer" | grep -Fx "The signer is not ready: $1."
}
# The settings that the signer requires of the daemon's service, with one client command.
daemon_unit() {
    cat >"$unit" <<UNIT
[Unit]
After=$signer
[Service]
Type=$1
User=brewmdm
Group=brewmdm
NoNewPrivileges=yes
CapabilityBoundingSet=
PrivateTmp=yes
ExecStart=/usr/bin/python3 -I $client $2
UNIT
    systemctl daemon-reload
}
run_daemon() {
    mark
    systemctl reset-failed "$daemon" 2>/dev/null || true
    systemctl start "$daemon"
    log "$daemon"
}

mv "$program" /root/brewmdm-agent
echo '== Without the daemon program the signer is not ready and makes no key'
not_ready "the daemon's launch settings are not safe"
test -z "$(ls -A "$state")"

echo '== It becomes ready, and signs only the published purposes for the daemon service'
stat -c '%U %a %n' / /usr /usr/libexec /usr/lib /usr/lib/brewmdm
mv /root/brewmdm-agent "$program"
start_signer
test "$(systemctl show "$signer" -p ActiveState --value)" = active
daemon_unit oneshot "sign $vectors"
run_daemon | tee /tmp/signer-first
grep -q '^key=' /tmp/signer-first

echo '== Files, socket and process are as designed'
test "$(stat -c '%U %a' "$state")" = 'root 700'
for file in device-key.v1 device-key.public.v1; do
    test "$(stat -c '%U %a %h %F' "$state/$file")" = 'root 600 1 regular file'
done
test "$(find "$state" -mindepth 1 | wc -l)" -eq 2
test "$(stat -c '%U:%G %a' /run/brewmdm-identity)" = 'root:brewmdm 750'
test "$(stat -c '%U:%G %a' /run/brewmdm-identity/signer.sock)" = 'root:brewmdm 660'
status=/proc/$(main_pid)/status
grep -E '^(Uid|Threads|Cap|NoNewPrivs|Seccomp)' "$status"
for set in CapInh CapPrm CapEff CapBnd CapAmb; do grep -Eq "^$set:[[:space:]]+0+$" "$status"; done
grep -Eq '^NoNewPrivs:[[:space:]]+1$' "$status"
grep -Eq '^Seccomp:[[:space:]]+2$' "$status"
if runuser -u brewmdm -- cat "$state/device-key.v1" >/dev/null 2>&1; then
    echo 'The daemon account can read the key' >&2
    exit 1
fi

echo '== Callers outside the daemon service get no answer'
/usr/bin/python3 -I "$client" refused
runuser -u brewmdm -- /usr/bin/python3 -I "$client" refused
# The same account and settings as the daemon, so that only the name of the service differs.
other=brewmdm-other.service
daemon_unit oneshot refused
mv "$unit" "/etc/systemd/system/$other"
systemctl daemon-reload
mark
systemctl start "$other"
grep -qx refused <<<"$(log "$other")"
rm "/etc/systemd/system/$other"
systemctl daemon-reload

echo '== A crash leaves no memory image, even where the kernel hands one to a program'
cores=/usr/local/libexec/brewmdm-core-probe
cat >"$cores" <<'PROBE'
#!/bin/sh
cat >/dev/null
echo "$1" >>/run/brewmdm-core-probe
PROBE
chmod 0755 "$cores"
pattern=$(</proc/sys/kernel/core_pattern)
printf '|%s %%P\n' "$cores" >/proc/sys/kernel/core_pattern
# A service with the same limit on core files, to show that the probe sees a crash.
systemd-run --quiet --unit=brewmdm-crash -p LimitCORE=0 /usr/bin/sleep 300
crashed=$(systemctl show brewmdm-crash.service -p MainPID --value)
systemctl kill --signal=SEGV brewmdm-crash.service
for _ in $(seq 50); do
    if [[ -s /run/brewmdm-core-probe ]]; then break; fi
    sleep 0.2
done
grep -qx "$crashed" /run/brewmdm-core-probe
before=$(main_pid)
systemctl kill --signal=SEGV "$signer"
for _ in $(seq 50); do
    if [[ $(main_pid) != "$before" && $(systemctl show "$signer" -p ActiveState --value) == active ]]; then break; fi
    sleep 0.2
done
test "$(systemctl show "$signer" -p ActiveState --value)" = active
test "$(main_pid)" != "$before"
printf '%s\n' "$pattern" >/proc/sys/kernel/core_pattern
if grep -qx "$before" /run/brewmdm-core-probe; then
    echo 'The signer left a memory image' >&2
    exit 1
fi
rm "$cores" /run/brewmdm-core-probe
systemctl reset-failed brewmdm-crash.service

echo '== The daemon service gets no answer when it can gain privileges'
daemon_unit oneshot refused
sed -i 's/^NoNewPrivileges=yes$/NoNewPrivileges=no/' "$unit"
systemctl daemon-reload
run_daemon

echo '== After a crash systemd starts a new signer with the same key, which refuses the old daemon'
daemon_unit simple outlive
run_daemon
for _ in $(seq 50); do
    if grep -qx paired <<<"$(log "$daemon")"; then break; fi
    sleep 0.2
done
grep -qx paired <<<"$(log "$daemon")"
before=$(main_pid)
systemctl kill --signal=KILL "$signer"
for _ in $(seq 50); do
    if [[ $(systemctl show "$daemon" -p ActiveState --value) != active ]]; then break; fi
    sleep 0.5
done
grep -qx refused <<<"$(log "$daemon")"
test "$(systemctl show "$daemon" -p Result --value)" = success
test "$(systemctl show "$signer" -p ActiveState --value)" = active
test "$(main_pid)" != "$before"
daemon_unit oneshot "sign $vectors"
run_daemon | tee /tmp/signer-second
cmp <(grep '^key=' /tmp/signer-first) <(grep '^key=' /tmp/signer-second)

echo '== A package upgrade replaces a running signer and keeps the key'
before=$(main_pid)
dpkg --install "$package"
test "$(systemctl show "$signer" -p ActiveState --value)" = active
test "$(main_pid)" != "$before"
run_daemon | tee /tmp/signer-second
cmp <(grep '^key=' /tmp/signer-first) <(grep '^key=' /tmp/signer-second)

echo '== An unsafe daemon program stops all signing until the signer is replaced'
daemon_unit oneshot refused
chmod 0755 "$program"
run_daemon
chmod 0711 "$program"
run_daemon
start_signer
daemon_unit oneshot "sign $vectors"
run_daemon

echo '== Damaged key state is refused and not repaired'
sum=$(sha256sum "$state/device-key.v1")
chmod 0640 "$state/device-key.v1"
not_ready 'the device key state is incomplete, damaged or not its own'
chmod 0600 "$state/device-key.v1"
mv "$state/device-key.public.v1" /root/device-key.public.v1
not_ready 'the device key state is incomplete, damaged or not its own'
test "$(ls -A "$state")" = device-key.v1
mv /root/device-key.public.v1 "$state/device-key.public.v1"
test "$(sha256sum "$state/device-key.v1")" = "$sum"
start_signer
run_daemon | tee /tmp/signer-third
cmp <(grep '^key=' /tmp/signer-first) <(grep '^key=' /tmp/signer-third)

systemctl stop "$signer"
rm "$unit" "$client" "$vectors" /tmp/signer-first /tmp/signer-second /tmp/signer-third
systemctl daemon-reload
echo 'signer proof passed'
