#!/usr/bin/env bash
set -Eeuo pipefail
trap 'echo "Package lifecycle failed at line $LINENO" >&2; cat err agent.err >&2 2>/dev/null || true' ERR
cd /work

format=$1
machine=$2
test "$(uname -m)" = "$machine"
unit=/usr/lib/systemd/system/brewmdm.service
signer_unit=/usr/lib/systemd/system/brewmdm-signer.service
agent_unit=/usr/lib/systemd/system/brewmdm-agent.service
report_unit=/usr/lib/systemd/system/brewmdm-report.service
updates_unit=/usr/lib/systemd/system/brewmdm-ubuntu-updates.service
updates_dropin=$report_unit.d/ubuntu-updates.conf
updates_file=/run/brewmdm-report/ubuntu-updates.json
updater_socket=/usr/lib/systemd/system/brewmdm-ubuntu-updater.socket
updater_service=/usr/lib/systemd/system/brewmdm-ubuntu-updater.service
updater_dropin=$agent_unit.d/ubuntu-updater.conf
updater_wanted=/usr/lib/systemd/system/sockets.target.wants/brewmdm-ubuntu-updater.socket
updater_runtime_dir=/run/brewmdm-ubuntu-updater
updater_bin=/usr/lib/brewmdm/brewmdm-ubuntu-updater
updater_applier=/usr/lib/brewmdm/ubuntu-apply.py
worker_unit=/usr/lib/systemd/system/brewmdm-formula.service
inspect_unit=/usr/lib/systemd/system/brewmdm-inspect.service
report_timer=/usr/lib/systemd/system/brewmdm-report.timer
sysusers=/usr/lib/sysusers.d/brewmdm.conf
refresh_unit=/usr/lib/systemd/system/brewmdm-refresh@.service
cli=/usr/bin/brewmdm

# Ordinary CI and the first release have no previous published installer.
version=$3
previous=$4
commit=$5
if [[ -z "$previous" ]]; then
    previous=0.0.1
    BREWMDM_PACKAGE_FAST=1 bash build.sh "$format" "$previous" runtime packages
fi
if [[ $version == 0.0.2 ]]; then export BREWMDM_PACKAGE_FAST=1; fi
if [[ $format != deb || ! -f packages/brewmdm_${version}_$(dpkg --print-architecture).deb ]]; then
    bash build.sh "$format" "$version" runtime packages
fi

install_version() {
    local version=$1 arch installed
    case "$format" in
        deb)
            arch=$(dpkg --print-architecture)
            # Minimal Ubuntu images normally discard everything here except copyright.
            dpkg --path-include='/usr/share/doc/brewmdm/*' --install "packages/brewmdm_${version}_${arch}.deb"
            installed=$(dpkg-query -W -f='${Version}:${Architecture}' brewmdm)
            test "$installed" = "$version:$arch"
            ;;
        rpm)
            arch=$(rpm --eval '%{_arch}')
            rpm -U "packages/brewmdm-${version}-1.${arch}.rpm"
            installed=$(rpm -q --qf '%{VERSION}-%{RELEASE}:%{ARCH}' brewmdm)
            test "$installed" = "$version-1:$arch"
            ;;
    esac
}

# The settings of a service that decide what Homebrew can reach when it is observed.
confinement() { sed -n '/^\[Service\]$/,$p' "$1" | grep -Ev '^(#|ExecStart=|StandardOutput=|$)'; }

check_version() {
    local notices=/usr/share/doc/brewmdm/THIRD-PARTY-NOTICES
    printf 'BrewMDM %s\nCommit: %s\nNotices: %s\n' "$1" "$commit" "$notices" >expected-version
    setpriv --reuid nobody --regid "$(id -g nobody)" --clear-groups "$cli" version | cmp expected-version -
    local status=0
    "$cli" version extra >out 2>err || status=$?
    test "$status" = 2
    test ! -s out
    grep -Fxq 'Usage: brewmdm version' err
}

check_update_service() {
    # Fedora and Debian installers through 0.1.5 have only the local preview.
    if [[ $format != deb || $1 == 0.1.[2345] ]]; then
        test ! -e "$updates_unit"
        test ! -e "$updates_dropin"
        test ! -e "$updates_file"
        return
    fi
    local dependency
    dpkg-query -W -f='${Depends}' brewmdm | tr ',' '\n' | sed 's/^ *//' >installed-dependencies
    for dependency in python3-apt apt gpgv ubuntu-keyring; do
        grep -Fxq "$dependency" installed-dependencies
    done
    systemd-analyze verify "$updates_unit"
    grep -Fxq 'Wants=brewmdm-ubuntu-updates.service' "$updates_dropin"
    grep -Fxq 'After=brewmdm-ubuntu-updates.service' "$updates_dropin"
    grep -Fxq 'User=brewmdm' "$updates_unit"
    grep -Fxq 'Group=brewmdm' "$updates_unit"
    grep -Fxq 'PrivateNetwork=yes' "$updates_unit"
    grep -Fxq 'NoNewPrivileges=yes' "$updates_unit"
    grep -Fxq 'ProtectSystem=strict' "$updates_unit"
    grep -Fxq 'ExecStart=/usr/bin/brewmdm updates --json' "$updates_unit"
    grep -Fxq "StandardOutput=truncate:$updates_file" "$updates_unit"
    test -f "$updates_file"
    test ! -L "$updates_file"
    test "$(stat -c '%U:%G %a %h %s' "$updates_file")" = 'root:brewmdm 640 1 0'
    runuser -u brewmdm -- test -r "$updates_file"
    runuser -u brewmdm -- test ! -w "$updates_file"
    runuser -u brewmdm -- test ! -w /run/brewmdm-report
}

check_updater_service() {
    # RPM packages and historical installers never install the Ubuntu updater.
    if [[ $format != deb || ! -f /work/ubuntu-apply.py ]]; then
        test ! -e "$updater_socket"
        test ! -e "$updater_service"
        test ! -e "$updater_dropin"
        test ! -L "$updater_wanted"
        test ! -e "$updater_runtime_dir"
        test ! -e "$updater_bin"
        test ! -e "$updater_applier"
        return
    fi
    cmp brewmdm-ubuntu-updater "$updater_bin"
    test "$(stat -c '%U:%G %a' "$updater_bin")" = 'root:root 700'
    test "$(stat -c '%U:%G %a' "$updater_applier")" = 'root:root 700'
    LD_LIBRARY_PATH=/usr/lib/brewmdm ldd "$updater_bin" >brewmdm-ubuntu-updater.libraries
    if grep -E 'libFoundationNetworking|libcurl' brewmdm-ubuntu-updater.libraries; then
        echo 'The root Ubuntu updater must not link the network library' >&2
        exit 1
    fi
    systemd-analyze verify "$updater_socket" "$updater_service"
    test "$(readlink -f "$updater_wanted")" = "$updater_socket"
    test -d "$updater_runtime_dir"
    test ! -L "$updater_runtime_dir"
    test "$(stat -c '%U:%G %a' "$updater_runtime_dir")" = 'root:brewmdm 750'
    runuser -u brewmdm -- test -x "$updater_runtime_dir"
    runuser -u brewmdm -- test ! -w "$updater_runtime_dir"
    runuser -u nobody -- test ! -x "$updater_runtime_dir"
    grep -Fxq 'After=systemd-tmpfiles-setup.service' "$updater_socket"
    grep -Fxq 'ListenSequentialPacket=/run/brewmdm-ubuntu-updater/control.sock' "$updater_socket"
    grep -Fxq 'SocketUser=root' "$updater_socket"
    grep -Fxq 'SocketGroup=brewmdm' "$updater_socket"
    grep -Fxq 'SocketMode=0660' "$updater_socket"
    grep -Fxq 'DirectoryMode=0750' "$updater_socket"
    grep -Fxq 'Accept=no' "$updater_socket"
    grep -Fxq 'Wants=brewmdm-ubuntu-updater.socket' "$updater_dropin"
    grep -Fxq 'After=brewmdm-ubuntu-updater.socket' "$updater_dropin"
    grep -Fxq 'User=root' "$updater_service"
    if grep -q '^RuntimeDirectory=' "$updater_service"; then
        echo 'The root updater service must not overwrite /run/brewmdm-ubuntu-updater ownership' >&2
        exit 1
    fi
    grep -Fxq 'ProtectHome=yes' "$updater_service"
    grep -Fxq 'ProtectKernelModules=yes' "$updater_service"
    grep -Fxq 'ProtectKernelLogs=yes' "$updater_service"
    grep -Fxq 'LockPersonality=yes' "$updater_service"
    grep -Fxq 'RestrictRealtime=yes' "$updater_service"
    if grep -Eq 'CAP_SYS_BOOT|CAP_SYS_MODULE|CAP_SYS_TIME|CAP_SYS_ADMIN|CAP_SYS_RAWIO|CAP_NET_ADMIN|CAP_BPF|CAP_PERFMON' "$updater_service"; then
        echo 'The Ubuntu updater service must not allow forbidden capabilities' >&2
        exit 1
    fi
    # The local switch must stay absent (OFF) by default after install and upgrade.
    test ! -e /etc/brewmdm/enable-ubuntu-security-updates
    "$cli" status --ubuntu-updates >ubuntu-status.out
    grep -Fxq 'Local switch: disabled (not granted)' ubuntu-status.out
}

assert_installed() {
    local notices=/usr/share/doc/brewmdm/THIRD-PARTY-NOTICES
    cmp runtime/THIRD-PARTY-NOTICES "$notices"
    grep -Fq 'Copyright 2026 BrewMDM contributors' "$notices"
    grep -Fq 'UNICODE LICENSE V3' "$notices"
    grep -Fq 'GCC RUNTIME LIBRARY EXCEPTION' "$notices"
    if [[ $format == deb ]]; then
        cmp "$notices" /usr/share/doc/brewmdm/copyright
    fi
    test -x "$cli"
    check_version "$1"
    # PID 1 cannot follow a Homebrew symlink in a Fedora home directory.
    # Check the installed unit on both installation and upgrade.
    if grep -Eq '^Condition.*=/home/' "$refresh_unit"; then
        echo 'The service manager would check the Homebrew path before switching users' >&2
        exit 1
    fi
    grep -Fxq 'User=%i' "$refresh_unit"
    refresh_command=$(sed -n 's/^ExecStart=//p' "$refresh_unit")
    test -x "$refresh_command"
    if [[ $format = rpm ]]; then
        # Check Fedora's default file context even in a container without SELinux.
        # A library label leaves the agent in init_t, which cannot connect to HTTPS.
        local daemon
        daemon=$(sed -n 's/^ExecStart=//p' "$agent_unit")
        test -x "$daemon"
        matchpathcon -n "$daemon" | grep -F ':bin_t:'
        matchpathcon -n "$refresh_command" | grep -F ':bin_t:'
    fi
    cmp brewmdm /usr/lib/brewmdm/brewmdm
    test -f "$sysusers"
    if [[ ! -f "$unit" ]]; then
        echo 'Package did not install brewmdm.service' >&2
        exit 1
    fi
    cmp brewmdm-signer /usr/lib/brewmdm/brewmdm-signer
    cmp brewmdm-agent /usr/libexec/brewmdm-agent
    test "$(stat -c '%U:%G %a' /usr/libexec/brewmdm-agent)" = 'root:root 711'
    test "$(stat -c '%U:%G %a %s' /run/brewmdm-enrolment/request.json)" = 'root:root 600 0'
    # Only the daemon talks to a server. Fedora's library makes the loader print a warning in any
    # program that links the network runtime, and observation must print nothing.
    for program in /usr/lib/brewmdm/{brewmdm,brewmdm-signer} /usr/libexec/brewmdm-agent; do
        LD_LIBRARY_PATH=/usr/lib/brewmdm ldd "$program" >"${program##*/}.libraries"
    done
    grep -q libFoundationNetworking brewmdm-agent.libraries
    if grep -E 'libFoundationNetworking|libcurl' brewmdm.libraries brewmdm-signer.libraries; then
        echo 'A program other than the daemon links the network library' >&2
        exit 1
    fi
    systemd-analyze verify "$unit" "$signer_unit" "$agent_unit" "$report_unit" "$report_timer" "$worker_unit" "$inspect_unit"
    check_update_service "$1"
    check_updater_service "$1"
    # A manual retry pairs the current tests with a historical installer.
    if [[ $1 == 0.1.[234] ]]; then
        test "$("$cli" status --formula-operations)" = 'Formula operations are disabled in this build.'
    else
        local settings=/etc/brewmdm
        install -d -m755 "$settings"
        local stopped='New formula operations are disabled locally. Pending results can still be reported.'
        test "$("$cli" status --formula-operations)" = "$stopped"
        install -m644 /dev/null "$settings/enable-formula-operations"
        test "$("$cli" status --formula-operations)" = 'New formula operations are allowed locally. Each report checks the policy and services.'
        touch "$settings/disable-formula-operations"
        test "$("$cli" status --formula-operations)" = "$stopped"
        rm "$settings/enable-formula-operations" "$settings/disable-formula-operations"
    fi
    local wrapper=/usr/lib/brewmdm/brewmdm-tar
    local unavailable="Formula operations are unavailable because $wrapper is missing or cannot run."
    test "$(stat -c '%a' "$wrapper")" = 755
    chmod a-x "$wrapper"
    test "$("$cli" status --formula-operations)" = "$unavailable"
    chmod 755 "$wrapper"
    mv "$wrapper" "$wrapper.saved"
    test "$("$cli" status --formula-operations)" = "$unavailable"
    mv "$wrapper.saved" "$wrapper"
    test "$(stat -c '%U:%G %a' /run/brewmdm-prefix.lock)" = 'root:brewmdm-prefix 440'
    for service in "$worker_unit" "$report_unit" /usr/lib/systemd/system/brewmdm-refresh@.service; do
        grep -Fxq 'SupplementaryGroups=brewmdm-prefix' "$service"
    done
    local archive=BindReadOnlyPaths=/usr/lib/brewmdm/brewmdm-tar:/usr/bin/tar
    grep -Fxq "$archive" "$worker_unit"
    grep -Fxq 'RestrictSUIDSGID=yes' "$worker_unit"
    if grep -Eq 'bsdtar|brewmdm-tar' "$agent_unit" "$inspect_unit" "$report_unit" "$refresh_unit"; then
        echo 'Only the formula worker should use the private archive mount.' >&2
        exit 1
    fi
    case "$format" in
        deb) dpkg-query -W -f='${Depends}' brewmdm | grep -w libarchive-tools >/dev/null ;;
        rpm) rpm -qR brewmdm | grep -Fx bsdtar >/dev/null ;;
    esac
    # Containers do not start systemd. Exercise the same extractor and bottle arguments as the worker.
    local sample
    sample=$(mktemp -d)
    mkdir -p "$sample/input/formula/1.0/bin" "$sample/output"
    printf 'test\n' > "$sample/input/formula/1.0/bin/example"
    printf 'utf8\n' > "$sample/input/formula/1.0/bin/café"
    tar --format=pax -czf "$sample/bottle.tar.gz" -C "$sample/input" formula
    chown -R brewmdm-formula:brewmdm-formula "$sample"
    local extractor=${archive#*=}
    # Homebrew overrides the worker locale when extracting bottles.
    runuser -u brewmdm-formula -- env -i PATH=/usr/bin:/bin LC_ALL=en_US.UTF-8 "${extractor%:*}" --extract --no-same-owner --file "$sample/bottle.tar.gz" --directory "$sample/output"
    cmp "$sample/input/formula/1.0/bin/example" "$sample/output/formula/1.0/bin/example"
    cmp "$sample/input/formula/1.0/bin/café" "$sample/output/formula/1.0/bin/café"
    rm -r "$sample"
    # A service launched without its packaged isolation must fail visibly.
    for verb in formula-service inspection-service; do
        if "$cli" "$verb" 2>service.err; then exit 1; fi
        grep -Fq 'service isolation or socket' service.err
    done
    grep -Fxq 'StandardError=journal' "$worker_unit"
    grep -Fxq 'StandardError=journal' "$inspect_unit"
    grep -Fxq 'ExecStart=/usr/bin/brewmdm formula-service' "$worker_unit"
    grep -Fxq 'ExecStart=/usr/bin/brewmdm inspection-service' "$inspect_unit"
    if grep -q '^ConditionFileIsExecutable=' "$worker_unit" "$inspect_unit"; then
        echo 'Only the service accounts can check the executable in the Homebrew prefix' >&2
        exit 1
    fi
    test -z "$(getent group brewmdm-prefix | cut -d: -f4)"
    if grep -q brewmdm-prefix "$agent_unit" "$inspect_unit"; then
        echo 'The agent and inventory service must not receive the prefix lock group' >&2
        exit 1
    fi
    grep -Fxq 'SystemCallFilter=@system-service landlock_create_ruleset landlock_add_rule landlock_restrict_self' "$worker_unit"
    grep -Fxq 'ProtectHome=tmpfs' /usr/lib/systemd/system/brewmdm-refresh@.service
    grep -Fxq 'BindReadOnlyPaths=-/home/linuxbrew/.linuxbrew' /usr/lib/systemd/system/brewmdm-refresh@.service
    for account in brewmdm-formula brewmdm-inspect; do
        test "$(id -u "$account")" != 0
        test "$(id -u "$account")" != "$(id -u brewmdm)"
        test "$(stat -c '%U:%G %a' "/run/$account")" = "$account:brewmdm 2750"
        grep -Fxq "User=$account" "/usr/lib/systemd/system/$account.service"
    done
    test "$(id -u brewmdm-formula)" != "$(id -u brewmdm-inspect)"
    grep -Fxq 'PrivateNetwork=yes' "$inspect_unit"
    grep -Fxq 'BindReadOnlyPaths=/home/linuxbrew/.linuxbrew' "$inspect_unit"
    confinement "$unit" >observer.settings
    confinement "$report_unit" | grep -vxF SupplementaryGroups=brewmdm-prefix | cmp observer.settings -
    test "$(readlink -f /usr/lib/systemd/system/timers.target.wants/brewmdm-report.timer)" = "$report_timer"
    test "$(stat -c '%U:%G %a %s' /run/brewmdm-report/snapshot.json)" = 'root:brewmdm 640 0'
    test "$(systemctl --root=/ is-enabled brewmdm.service)" = static
    test "$(systemctl --root=/ is-enabled brewmdm-signer.service)" = static
    test "$(systemctl --root=/ is-enabled brewmdm-agent.service)" = static
    # Its private libraries resolve, and it refuses to be used as a command.
    status=0
    LD_LIBRARY_PATH=/usr/lib/brewmdm /usr/lib/brewmdm/brewmdm-signer status 2>signer.err || status=$?
    test "$status" -eq 78
    grep -Fxq 'The signer is not ready: it takes no arguments.' signer.err
    test ! -e /var/lib/brewmdm-identity
    test "$(id -u brewmdm)" -ne 0
    # Its private libraries resolve too, and it refuses to start like this. Several of its rules apply
    # here, so this shows none of them by itself: enrol-proof.sh does that.
    status=0
    LD_LIBRARY_PATH=/usr/lib/brewmdm setpriv --reuid brewmdm --regid brewmdm --clear-groups \
        /usr/libexec/brewmdm-agent </dev/null 2>agent.err || status=$?
    test "$status" -eq 18
    grep -Fxq 'The agent could not start safely, so it did nothing.' agent.err
    status=0
    "$cli" status 2>agent.err || status=$?
    test "$status" -eq 1
    grep -Fxq 'This device is not enrolled.' agent.err
}

install_version "$previous"
# The throwaway older package contains today's binaries. A prior release need not.
if [[ -z $4 ]]; then assert_installed "$previous"; fi
uid=$(id -u brewmdm)
gid=$(id -g brewmdm)
# This is administrator-owned, not package-owned.
settings=/etc/systemd/system/brewmdm.service.d/90-local.conf
install -D -m 0644 local.conf.fixture "$settings"

# The real services refuse containers. Seed the three persistent enrolment
# files with distinct inert bytes and check content, ownership and modes.
binding=/var/lib/brewmdm
identity=/var/lib/brewmdm-identity
seed_enrolment() {
    install -d -m 0700 -o brewmdm -g brewmdm "$binding"
    install -d -m 0700 "$identity"
    for file in "$binding/enrolment-binding.v5" "$identity/device-key.v1" "$identity/device-key.public.v1"; do
        printf 'preserve %s\n' "$file" > "$file"
        chmod 0600 "$file"
    done
    chown brewmdm:brewmdm "$binding/enrolment-binding.v5"
}
enrolment() {
    stat -c '%n %U:%G %a %F' "$binding" "$identity" "$binding/enrolment-binding.v5" "$identity"/device-key*.v1
    sha256sum "$binding/enrolment-binding.v5" "$identity"/device-key*.v1
}
seed_enrolment
enrolment >before-upgrade
# An upgrade must discard the previous assessment even if the service is not running.
if [[ $format == deb && -f $updates_file ]]; then printf 'old\n' >"$updates_file"; fi
install_version "$version"
if [[ $format == deb && $version != 0.1.[2345] ]]; then test "$(stat -c '%s' "$updates_file")" = 0; fi
enrolment >after-upgrade
cmp before-upgrade after-upgrade
echo "Preserved enrolment during $previous to $version upgrade"
# Use two versions from this checkout for the reversal. An older release
# can have a different CLI and cannot be assumed to support this check.
if [[ -z $4 && $version == 0.0.2 ]]; then
    if [[ $format == deb ]]; then
        install_version "$previous"
    else
        rpm -U --oldpackage "packages/brewmdm-$previous-1.$machine.rpm"
    fi
    check_version "$previous"
    enrolment | cmp before-upgrade -
    if [[ $format == deb ]]; then
        dpkg --path-include='/usr/share/doc/brewmdm/*' --unpack "packages/brewmdm_${version}_$(dpkg --print-architecture).deb"
        test "$(dpkg-query -W -f='${db:Status-Status}' brewmdm)" = unpacked
        check_version "$version"
        enrolment | cmp before-upgrade -
        dpkg --configure brewmdm
    else
        install_version "$version"
    fi
    enrolment | cmp before-upgrade -
fi
rm "$binding/enrolment-binding.v5" "$identity/device-key.v1" "$identity/device-key.public.v1"
rmdir "$binding" "$identity"
assert_installed "$version"
test "$(id -u brewmdm)" = "$uid"
test "$(id -g brewmdm)" = "$gid"
cmp local.conf.fixture "$settings"
setpriv --reuid "$uid" --regid "$gid" --clear-groups --no-new-privs \
    timeout --kill-after=5s 180s /usr/bin/python3 -IB /work/updates-test.py
if [[ $format == deb && -f /work/ubuntu-apply-test.py ]]; then
    timeout --kill-after=5s 180s /usr/bin/python3 -IB /work/ubuntu-apply-test.py
fi

# No service manager runs inside this container. Use the installed unit's command
# and account, with the container already network-isolated by the caller.
user=$(awk -F= '$1 == "User" {print $2}' "$unit")
group=$(awk -F= '$1 == "Group" {print $2}' "$unit")
read -r executable verb extra <<< "$(awk -F= '$1 == "ExecStart" {print $2}' "$unit")"
test "$user:$group:$executable:$verb:${extra:-}" = "brewmdm:brewmdm:$cli:observe:"
observe() {
    setpriv --reuid "$user" --regid "$group" --groups brewmdm-prefix --no-new-privs \
        timeout --kill-after=2s 30s "$executable" "$verb" "$@"
}
if observe >out 2>err; then
    echo 'Missing Homebrew must not be reported as an empty inventory' >&2
    exit 1
fi
test ! -s out
grep -Fx 'unavailable: Homebrew is not executable at the default Linux prefix' err

# A timer left behind after Homebrew removal has nothing to refresh.
setpriv --reuid nobody --regid "$(id -g nobody)" --clear-groups --no-new-privs \
    env CACHE_DIRECTORY=/work/test-cache "$refresh_command"
test ! -e /work/test-cache

install -D -m 0555 brew.fixture /home/linuxbrew/.linuxbrew/bin/brew
setpriv --reuid "$user" --regid "$group" --clear-groups --no-new-privs "$executable" observe >personal 2>warning
grep -Fx 'The prefix lock is unavailable. This observation can overlap a package change.' warning
grep -Fq '"contentHash":' personal
observe >out 2>err
test ! -s err
test "$(wc -l <out)" -eq 1
grep -Fq '"formulae":[]' out
grep -Fq '"contentHash":' out

require_unavailable() {
    local status=0
    observe "$@" >out 2>err || status=$?
    if [[ $status != 1 ]]; then
        printf 'Expected unavailable (exit 1), got %s\n' "$status" >&2
        exit 1
    fi
    test ! -s out
    grep -Fxq 'unavailable: Homebrew inventory could not be read or was incomplete' err
}

# A non-owner with no API metadata cannot take the Homebrew download lock.
touch /work/cache-required
require_unavailable

# The administrator stages metadata, not the service. Keep the cache read-only to its account.
cache=/var/cache/brewmdm/homebrew/api
cellar=/home/linuxbrew/.linuxbrew/Cellar
receipt() {
    local keg=$1 tap=$2
    install -d -m 0755 "$cellar/$keg"
    printf '{"source":{"tap":"%s"}}\n' "$tap" >"$cellar/$keg/INSTALL_RECEIPT.json"
}
receipt tree/2.2.1 homebrew/core
install -d -m 0755 "$cache"
printf '%s\n' '{"formulae":[{"name":"tree","tap":"homebrew/core","installed":[{"version":"2.2.1","installed_on_request":true}],"linked_keg":"2.2.1","keg_only":false,"pinned":false,"outdated":true,"license":"GPL-2.0-only"}],"casks":[]}' >"$cache/installed.fixture"
chmod 0444 "$cache/installed.fixture"
install -m 0444 "$cache/installed.fixture" "$cache/catalogue.fixture"
echo 'Observe a non-empty inventory using the staged read-only Homebrew cache'
observe >snapshot-v1.json 2>err || { printf 'Prepared Homebrew cache did not yield inventory\n' >&2; exit 1; }
test ! -s err
test "$(wc -l <snapshot-v1.json)" -eq 1
grep -Fq '"token":"tree"' snapshot-v1.json
grep -Fq '"version":"2.2.1"' snapshot-v1.json

require_unavailable --format=v2
printf '%s\n' '{"formulae":[{"name":"tree","installed_versions":["2.2.1"],"current_version":"2.2.2","pinned":false,"pinned_version":null}],"casks":[]}' >"$cache/outdated.fixture"
chmod 0444 "$cache/outdated.fixture"
observe --format=v2 >snapshot-v2.json 2>err
test ! -s err
test "$(wc -l <snapshot-v2.json)" -eq 1
grep -Fq '"token":"tree"' snapshot-v2.json
grep -Fq '"currentVersion":"2.2.2"' snapshot-v2.json

cli_version=$("$cli" version | awk 'NR == 1 {print $2}')
python3 - "$cli_version" <<'PY'
import json
import sys

expected = sys.argv[1]
mismatch = False
for snapshot_format in ("v1", "v2"):
    with open(f"snapshot-{snapshot_format}.json", encoding="utf-8") as snapshot:
        actual = json.load(snapshot)["agentVersion"]
    if actual != expected:
        print(f"Snapshot version mismatch ({snapshot_format}): expected {expected} from brewmdm version, got {actual}", file=sys.stderr)
        mismatch = True
sys.exit(mismatch)
PY
printf 'Read-only Homebrew cache: missing metadata refused, inventory and outdated evidence observed\n'
printf 'Both installed snapshot formats reported BrewMDM %s\n' "$cli_version"

# Metadata past its age limit is refused. A fresh download time is accepted again.
metadata=$cache/internal/packages.fixture.jws.json
install -d -m 0755 "$cache/internal"
printf 'fixture\n' >"$metadata"
chmod 0444 "$metadata"
touch -d '8 days ago' "$metadata"
# The cache survives removal. A missing installation cannot refresh its metadata.
mv /home/linuxbrew/.linuxbrew/bin/brew /work/paused
for request in 'observe' 'observe --format=v2' 'formulae --outdated'; do
    status=0
    setpriv --reuid "$uid" --regid "$gid" --clear-groups --no-new-privs "$cli" $request >out 2>err || status=$?
    test "$status" = 1
    test ! -s out
    grep -Fx 'unavailable: Homebrew is not executable at the default Linux prefix' err
done
mv /work/paused /home/linuxbrew/.linuxbrew/bin/brew
for format_arg in '' --format=v2; do
    status=0
    observe ${format_arg:+"$format_arg"} >out 2>err || status=$?
    test "$status" -eq 1
    test ! -s out
    grep -Fxq 'unavailable: staged Homebrew metadata is more than seven days old' err
done
touch -d '6 days ago' "$metadata"
observe >out 2>err
test ! -s err
touch "$metadata"
# After the clock moves back, an older valid index must not hide a future one.
future=$cache/internal/packages.future.jws.json
touch -d 'tomorrow' "$future"
status=0
observe --format=v2 >out 2>err || status=$?
test "$status" = 1
test ! -s out
grep -Fxq 'unavailable: staged Homebrew metadata is dated in the future' err
rm "$future"
observe --format=v2 >out 2>err
test -s out
test ! -s err
echo 'Stale and future Homebrew metadata refused, recent metadata accepted'

# Homebrew selects a platform-specific index. A second architecture's copy
# can be newer or older than the one this host actually reads.
case "$machine" in
    aarch64) native=arm64_linux; other=x86_64_linux ;;
    x86_64) native=x86_64_linux; other=arm64_linux ;;
esac
local_index=$cache/internal/packages.$native.jws.json
other_index=$cache/internal/packages.$other.jws.json
cp "$metadata" "$local_index"
cp "$metadata" "$other_index"
touch -d '8 days ago' "$local_index"
status=0
observe --format=v2 >out 2>err || status=$?
test "$status" = 1
test ! -s out
grep -Fx 'unavailable: staged Homebrew metadata is more than seven days old' err
touch "$local_index"
touch -d '8 days ago' "$other_index"
observe --format=v2 >out 2>err
grep -Fq '"currentVersion":"2.2.2"' out
rm "$local_index" "$other_index"

# Homebrew 7 omits untrusted formulae from the observer's installed JSON. The
# owner's personal configuration cannot supply the observer's trust decision.
touch /work/require-trust
receipt tree/2.2.1 sample/tools
sed -i 's@homebrew/core@sample/tools@g' "$cache/installed.fixture" "$cache/catalogue.fixture"
sed -i 's@"name":"tree"@"name":"sample/tools/tree"@' "$cache/outdated.fixture"
trust=/etc/brewmdm/homebrew/trust.json
install -d -m 0755 /etc/brewmdm/homebrew /work/owner/homebrew
echo '{"trustedformulae":["sample/tools/tree"]}' >/work/owner/homebrew/trust.json
XDG_CONFIG_HOME=/work/owner require_unavailable --format=v2
install -m 0644 /work/owner/homebrew/trust.json "$trust"
observe --format=v2 >out 2>err || { echo 'Explicit observer trust was ignored' >&2; exit 1; }
python3 -c 'import json, sys
items = json.load(sys.stdin)["content"]["installed"]["formulae"]
assert [item["identity"]["tap"] for item in items] == ["sample/tools"]' <out
chmod 0666 "$trust"
require_unavailable
rm "$trust"
ln -s /work/owner/homebrew/trust.json "$trust"
require_unavailable
rm "$trust" /work/require-trust
sed -i 's@sample/tools@homebrew/core@g' "$cache/installed.fixture" "$cache/catalogue.fixture"
receipt tree/2.2.1 homebrew/core
echo 'Only administrator-provided observer trust accepted'

# The refresh follows the prefix owner and goes with the package.
chown nobody /home/linuxbrew/.linuxbrew
/usr/lib/brewmdm/brewmdm-refresh-timer enable
owner=nobody
wanted=/etc/systemd/system/timers.target.wants/brewmdm-refresh@$owner.timer
test -L "$wanted"
systemd-analyze verify "brewmdm-refresh@$owner.service" "brewmdm-refresh@$owner.timer"

touch /work/empty-refresh
install -d -o "$owner" /work/test-cache
refresh() {
    setpriv --reuid "$owner" --regid "$(id -g "$owner")" --groups brewmdm-prefix --no-new-privs \
        env CACHE_DIRECTORY=/work/test-cache "$refresh_command"
}
refresh
published=/work/test-cache/homebrew/api
test -s "$published/formula_names.txt"
test -s "$published/internal/executables.txt"
previous=$(readlink "$published")
touch /work/failed-lookup
if refresh; then echo 'Published a cache after a failed lookup' >&2; exit 1; fi
test "$(readlink "$published")" = "$previous"
rm /work/empty-refresh /work/failed-lookup
echo 'Empty Cellar refresh prepared read-only lookups and retained them on failure'

# First prove the installed CLI can resolve both names in one observation.
sed 's/"outdated":true/"outdated":false/' "$cache/installed.fixture" >partial-catalogue.fixture
cat >keg.fixture <<'JSON'
{"formulae":[
  {"name":"tree","tap":"homebrew/core","installed":[{"version":"2.2.1","installed_on_request":true}],"linked_keg":"2.2.1","keg_only":false,"pinned":false,"outdated":false,"license":"GPL-2.0-only"},
  {"name":"hello","tap":"homebrew/core","installed":[{"version":"2.12.2","installed_on_request":true},{"version":"2.12.3","installed_on_request":true}],"linked_keg":"2.12.3","keg_only":false,"pinned":false,"outdated":false}
],"casks":[]}
JSON
install -m 0444 keg.fixture "$cache/installed.fixture"
printf '%s\n' '{"formulae":[],"casks":[]}' >"$cache/outdated.fixture"
install -m 0444 keg.fixture "$cache/catalogue.fixture"
touch /work/two-formulae
receipt hello/2.12.2 homebrew/core
receipt hello/2.12.3 homebrew/core
require_two_formulae() {
    observe "$@" >out 2>err
    test ! -s err
    test "$(wc -l <out)" -eq 1
    grep -Fq '"token":"tree"' out
    grep -Fq '"token":"hello"' out
}
require_two_formulae
require_two_formulae --format=v2
echo 'Two complete qualified formulae match their receipts in both formats'

# The same successful Homebrew responses now describe a namesake for the older keg.
receipt hello/2.12.2 fixture_owner/retired.tap
echo 'Require installed receipt tap despite a complete namesake catalogue'
require_unavailable
require_unavailable --format=v2

rm "$cellar/hello/2.12.2/INSTALL_RECEIPT.json"
echo 'Require installed receipt tap when the receipt is missing'
require_unavailable
require_unavailable --format=v2

# With the original receipt restored, make only the catalogue incomplete.
receipt hello/2.12.2 homebrew/core
install -m 0444 partial-catalogue.fixture "$cache/catalogue.fixture"
echo 'Require catalogue evidence despite a successful keg fallback'
require_unavailable
require_unavailable --format=v2
echo 'Keg fallback with missing catalogue metadata refused in both formats'

# The package owns the programs. Persistent enrolment and a pending
# report belong to this machine, including when an administrator purges.
seed_enrolment
install -d -m 0700 -o brewmdm -g brewmdm /var/lib/brewmdm-report
printf 'pending\n' >/var/lib/brewmdm-report/fixture
preserved() {
    enrolment | cmp before-upgrade -
    grep -Fxq pending /var/lib/brewmdm-report/fixture
    cmp local.conf.fixture "$settings"
    test "$(id -u brewmdm)" = "$uid"
}
case "$format" in
    deb) dpkg --remove brewmdm; preserved; dpkg --purge brewmdm ;;
    rpm) rpm -e brewmdm ;;
esac
preserved
test ! -e /usr/share/doc/brewmdm/THIRD-PARTY-NOTICES
test ! -e /usr/share/doc/brewmdm/copyright
test ! -e "$cli"
test ! -L "$cli"
test ! -e "$unit"
test ! -e "$signer_unit"
test ! -e "$agent_unit"
test ! -e "$worker_unit"
test ! -e "$inspect_unit"
test ! -e "$report_unit"
test ! -e "$updates_unit"
test ! -e "$updates_dropin"
test ! -e "$updates_file"
test ! -e "$updater_socket"
test ! -e "$updater_service"
test ! -e "$updater_dropin"
test ! -L "$updater_wanted"
test ! -e "$updater_runtime_dir"
test ! -e "$updater_bin"
test ! -e "$updater_applier"
test ! -L /usr/lib/systemd/system/timers.target.wants/brewmdm-report.timer
test ! -e "$sysusers"
test ! -e /usr/lib/brewmdm
test ! -e /usr/libexec/brewmdm-agent
test ! -e "$refresh_command"
test ! -e "$refresh_unit"
test ! -L "$wanted"
test ! -e '/usr/lib/systemd/system/brewmdm-refresh@.timer'
cmp local.conf.fixture "$settings"
test "$(id -u brewmdm)" = "$uid"
printf '%s %s: install, upgrade, offline observation and removal passed\n' "$format" "$machine"
