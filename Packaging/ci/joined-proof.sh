#!/usr/bin/env bash
# Enrol the packaged agent under a real systemd with a real control plane, and read what its console shows.
# Called by systemd-proof.sh after enrol-proof.sh, with the package installed and the device not enrolled.
# It needs Docker with Compose, the Homebrew that systemd-proof.sh installed, and the network.
# BREWMDM_PROOF_SERVER_IMAGE names another control plane than the one that joined/compose.yaml pins.
# Set BREWMDM_PROOF_UBUNTU_UPDATES=1 for a server that accepts Linux device facts v5.
set -Eeuo pipefail
if [[ ${GITHUB_ACTIONS:-} != true || ${RUNNER_ENVIRONMENT:-} != github-hosted || $(id -u) != 0 ]]; then
    echo 'joined-proof.sh changes the whole machine: run it only as root on a disposable GitHub-hosted runner' >&2
    exit 2
fi
signer=brewmdm-signer.service
daemon=brewmdm-agent.service
observation=/run/brewmdm-report/snapshot.json
ubuntu_updates=${BREWMDM_PROOF_UBUNTU_UPDATES:-0}
ubuntu_pin=/etc/apt/preferences.d/brewmdm-proof
# With its own settings only: the runner's XDG_CONFIG_HOME names a directory that this account cannot write.
brew() {
    sudo -u linuxbrew env -i HOME=/home/linuxbrew PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C.UTF-8 \
        HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_AUTOREMOVE=1 /home/linuxbrew/.linuxbrew/bin/brew "$@"
}
invocation() { systemctl show "$daemon" -p InvocationID --value; }
# Waits for the run of the daemon that follows a report, and checks how it ended.
sent() {
    local before=$1 status=$2 state
    for _ in $(seq 1200); do
        state=$(systemctl show "$daemon" -p ActiveState --value)
        if [[ $(invocation) != "$before" && ($state == inactive || $state == failed) ]]; then break; fi
        # A report that failed starts no daemon.
        if [[ $(systemctl show brewmdm-report.service -p Result --value) != success ]]; then return 1; fi
        sleep 0.5
    done
    same "$(systemctl show "$daemon" -p ExecMainStatus --value)" "$status"
}
# Check the Ubuntu host as the unprivileged daemon account, without assuming AppArmor is enabled.
apparmor_state() {
    local modules
    modules=$(runuser -u brewmdm -- cat /sys/kernel/security/lsm 2>/dev/null) || modules=
    if [[ ,$modules, != *,capability,* ]]; then
        echo Unknown
    elif [[ ,$modules, != *,apparmor,* ]]; then
        echo 'Not active'
    elif runuser -u brewmdm -- grep -qx Y /sys/module/apparmor/parameters/enabled; then
        echo Enabled
    else
        echo Unknown
    fi
}
# Seed the same release packages as Dockerfile.deb on this disposable runner before enrolment.
# Download only those two versions. In particular, never install the newer security candidate.
prepare_ubuntu_updates() {
    # shellcheck source=/dev/null
    (. /etc/os-release && [[ $ID == ubuntu && $VERSION_ID == 24.04 ]])
    native_arch=$(dpkg --print-architecture)
    installed=1.7.1-3build1
    (
        cd "$work"
        apt-get download "jq=$installed" "libjq1=$installed"
        dpkg --install "libjq1_${installed}_${native_arch}.deb" "jq_${installed}_${native_arch}.deb"
    )
    [[ ! -e $ubuntu_pin ]]
    printf 'Package: jq\nPin: release a=noble-security\nPin-Priority: 990\n' >"$ubuntu_pin"
    same "$(dpkg-query -W -f='${Version}' jq)" "$installed"
    candidate=$(LC_ALL=C apt-cache policy jq | awk '$1 == "Candidate:" {print $2}')
    dpkg --compare-versions "$candidate" gt "$installed"
    LC_ALL=C apt-cache madison jq | awk -v version="$candidate" -v arch="$native_arch" \
        '$3 == version && $6 == "noble-security/main" && $7 == arch {found = 1} END {exit !found}'
    package_status=$(sha256sum /var/lib/dpkg/status)
}
assessed() {
    python3 -c 'import json; print(json.load(open("/run/brewmdm-report/ubuntu-updates.json"))["observedAt"])'
}
# What the console must show: the only device, with the packages in $1 and these observations, the newest first.
shows() {
    local packages=$1 newest=$2
    shift
    if [[ $ubuntu_updates == 1 ]]; then
        console ubuntu >"$work/shown"
    else
        console devices >"$work/shown"
    fi
    [[ -n ${device:-} ]] || device=$(sed -n 's/^id: //p' "$work/shown")
    # shellcheck source=/dev/null
    cat >"$work/expected" <<EOF
devices: 1
id: $device
name: Build host
platform: linux
packages: $packages
observed: $newest
observations: $*
page packages: $(sed -E 's#[^ ]+#homebrew/core/&#g' <<<"$packages")
page observed: $newest
page Platform: Linux
page Homebrew prefix: /home/linuxbrew/.linuxbrew
page Distribution: $(. /etc/os-release && echo "$ID")
page Distribution version: $(. /etc/os-release && echo "$VERSION_ID")
page Kernel: $(uname -r)
page Architecture: $(uname -m | sed s/aarch64/arm64/)
page AppArmor: $(apparmor_state)
page Serial number: Not applicable
page Apple security posture: Not applicable
EOF
    if [[ $ubuntu_updates == 1 ]]; then
        same "$(sha256sum /var/lib/dpkg/status)" "$package_status"
        printf 'page Ubuntu observed: %s\npage Ubuntu update: jq %s %s %s Eligible\n' \
            "$(assessed)" "$native_arch" "$installed" "$candidate" >>"$work/expected"
    fi
    cat "$work/shown"
    diff "$work/expected" "$work/shown" >&2 || failures=$((failures + 1))
}
collected() { python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["collectedAt"])' "$observation"; }

# A failed comparison shows what it found, and the script goes on, so that one run shows every difference.
# The end of the script fails if there was one.
failures=0
same() {
    [[ $1 == "$2" ]] || {
        failures=$((failures + 1))
        printf 'line %s\n  expected: %s\n  found:    %s\n' "${BASH_LINENO[0]}" "$2" "$1" >&2
    }
}

here=$(cd -- "$(dirname -- "$0")" && pwd -P)
# Homebrew runs as another account, which must be able to read the current directory.
cd /
work=$(mktemp -d)
host=mdm.example.test
export BREWMDM_PROOF_WORK=$work COMPOSE_PROGRESS=quiet
control() { docker compose --env-file "$work/compose.env" -f "$here/joined/compose.yaml" "$@"; }
trap 'if ((BASH_SUBSHELL == 0)); then
    echo "joined proof failed at line $LINENO" >&2
    journalctl -u brewmdm-signer.service -u brewmdm-agent.service -u brewmdm-report.service -n 60 --no-pager >&2
    control logs --no-color --tail 40 control-plane provider >&2
fi' ERR
console() { control exec -T browser python3 -I /proof/console.py "$@"; }
bash "$here/joined/settings.sh" "$work"
install -m 0644 "$work/certificate.pem" /usr/local/share/ca-certificates/brewmdm-joined-proof.crt
update-ca-certificates >/dev/null
grep -Fq " $host" /etc/hosts || echo "127.0.0.1 $host" >>/etc/hosts
control up --detach --quiet-pull
for _ in $(seq 300); do
    if curl -fs -o /dev/null "https://$host/readyz"; then break; fi
    sleep 1
done
curl -fsS "https://$host/readyz"
echo

echo '== The console has no device before the enrolment'
same "$(console devices)" 'devices: 0'
# From here only this script asks for a report.
systemctl stop brewmdm-report.timer
brew install hello tree
brew list --formula --full-name
if [[ $ubuntu_updates == 1 ]]; then prepare_ubuntu_updates; fi

echo '== A token from the console enrols the packaged agent'
token=$(console token)
printf %s "$token" | brewmdm enrol --server "https://$host" --name 'Build host' >"$work/out"
same "$(cat "$work/out")" 'This device is enrolled.'
before=$(invocation)

echo '== The console shows the first report'
sent "$before" 0
first=$(collected)
shows 'hello tree' "$first"
if [[ $ubuntu_updates == 1 ]]; then first_assessment=$(assessed); fi
# The console names the prefix that a Linux device always has. This is the one that the server stored.
same "$(control exec -T postgres psql -U brewmdm_migration -d brewmdm -Atc \
    'SELECT platform, homebrew_prefix FROM managed_endpoints')" 'linux|/home/linuxbrew/.linuxbrew'

echo '== Offline, a report fails and the device stays enrolled'
control stop proxy
brew uninstall hello
before=$(invocation)
systemctl start brewmdm-report.service
sent "$before" 20
same "$(brewmdm status | head -n 1)" 'This device is enrolled.'
lost=$(collected)
if [[ $ubuntu_updates == 1 ]]; then lost_assessment=$(assessed); fi

echo '== Online again, the same device reports the change once'
control start proxy
systemctl restart "$signer"
before=$(invocation)
systemctl start brewmdm-report.service
sent "$before" 0
second=$(collected)
[[ $second != "$first" && $second != "$lost" ]]
shows tree "$second" "$first"
if [[ $ubuntu_updates == 1 ]]; then
    [[ $first_assessment < $lost_assessment && $lost_assessment < $(assessed) ]]
    rm "$ubuntu_pin"
fi

echo '== Only the allowed formula reaches the catalogue, without an executor'
# Enrol a second fixture with the same multi-use authorisation. Only the enrolment
# process can request a bootstrap. Use the private probe for this step alone.
systemctl stop brewmdm-report.service "$daemon" "$signer"
rm -r /var/lib/brewmdm /var/lib/brewmdm-identity
control exec -T browser python3 -I /proof/actions.py Catalogue
brew install hello
program=/usr/libexec/brewmdm-agent
tar -xOf "$1" bootstrap-probe >"$work/probe"
mv "$program" "$work/packaged"
install -m711 "$work/probe" "$program"
printf %s "$token" | brewmdm enrol --server "https://$host" --name 'Catalogue host' >"$work/out"
before=$(invocation)
sent "$before" 0
systemctl stop "$daemon" "$signer"
mv -f "$work/packaged" "$program"
# The host administrator verifies the bootstrap against the server before provisioning it.
query() { control exec -T postgres psql -U brewmdm_migration -d brewmdm -Atc "$1"; }
expected=$(query "SELECT encode(sha256(bootstrap_transport),'hex') FROM policy_bootstrap_entitlements WHERE issued_at IS NOT NULL")
[[ $expected =~ ^[a-f0-9]{64}$ && $(sha256sum /var/lib/brewmdm/proof-bootstrap | cut -c1-64) == "$expected" ]]
install -m644 /var/lib/brewmdm/proof-bootstrap /etc/brewmdm/policy-bootstrap.json
before=$(invocation)
systemctl start brewmdm-report.service
sent "$before" 0
same "$(python3 -c 'import json, sys; print(*sorted(row["identity"] for row in json.load(open(sys.argv[1]))["content"]["catalogueMetadata"]))' "$observation")" \
    'homebrew/core/hello homebrew/core/tree'
same "$(query "SELECT jsonb_array_length(catalogue_metadata), catalogue_metadata->0->>'identity',
    length(catalogue_metadata->0->>'availableVersion') > 0 FROM device_homebrew_inventory_heads
    JOIN policy_bootstrap_entitlements USING (device_id) WHERE issued_at IS NOT NULL")" '1|homebrew/core/tree|t'
same "$(query 'SELECT bool_and(cardinality(reader_capabilities) = 0) FROM device_sessions')" t
same "$(control exec -T proxy cat /tmp/report-routes)" 'policy 200'
control exec -T browser python3 -I /proof/actions.py Reporting
rm /etc/brewmdm/policy-bootstrap.json
control down --volumes
systemctl stop "$daemon" "$signer"
rm -r /var/lib/brewmdm /var/lib/brewmdm-identity
rm -r "$work" /usr/local/share/ca-certificates/brewmdm-joined-proof.crt
update-ca-certificates >/dev/null
if ((failures > 0)); then
    echo "joined proof failed: $failures differences, shown above" >&2
    exit 1
fi
echo "joined proof passed: $(uname -m)"
