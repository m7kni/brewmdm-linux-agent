#!/usr/bin/env bash
# Only the disposable guest runs this service, once on each boot.
set -Eeuo pipefail
cd /root/proof
exec 3<>/dev/ttyS1
stty raw -echo <&3
# OVMF also writes to this UART, including on reboot. Start a fresh line.
say() { printf '\nBREWMDM %s\n' "$1" >&3; }
trap 'say "failed line $LINENO exit $?"' ERR
wait_for() {
    local next
    # A verdict and the next action can each use 240 seconds in the browser.
    read -r -t 510 next <&3
    test "$next" = "$1"
}
. /etc/os-release
test "$(uname -m)" = x86_64
boot=$(cat /proc/sys/kernel/random/boot_id)
prefix=/home/linuxbrew/.linuxbrew
cache=/var/cache/brewmdm-formula
worker_home=/var/lib/brewmdm-formula
tap=$prefix/Homebrew/Library/Taps/homebrew/homebrew-core
owner() {
    (cd / && runuser -u brewmdm-formula -- env -i PATH=/usr/bin:/bin LC_ALL=C.UTF-8 HOME="$worker_home" \
        HOMEBREW_CACHE="$cache" HOMEBREW_NO_ANALYTICS=1 HOMEBREW_NO_AUTO_UPDATE=1 "$@")
}
audit_check() {
    local fields marker="lifecycle-$boot-$RANDOM"
    if [[ $ID == fedora ]]; then
        test "$(getenforce)" = Enforcing
        systemctl is-active --quiet auditd
        auditctl -s > audit-status
        grep -Eq '^enabled [12]$' audit-status
        grep -qx 'lost 0' audit-status
        # Wait until auditd has recorded a message from this boot and drained earlier events.
        auditctl -m "$marker"
        for _ in $(seq 10); do
            if grep -Fq "$marker" /var/log/audit/audit.log; then break; fi
            sleep 1
        done
        grep -Fq "$marker" /var/log/audit/audit.log
        # Read every segment. A read error, missing log or lost audit event also fails.
        awk '
            /type=(USER_)?AVC / && /denied/ {
                n++
                source = target = class = comm = permission = "?"
                type = /type=USER_AVC / ? "USER_AVC" : "AVC"
                for (i = 1; i <= NF; i++) {
                    if ($i ~ /^scontext=[a-zA-Z0-9_:.,-]+$/) source = substr($i, 10)
                    if ($i ~ /^tcontext=[a-zA-Z0-9_:.,-]+$/) target = substr($i, 10)
                    if ($i ~ /^tclass=[a-z0-9_]+\047?$/) {
                        class = substr($i, 8)
                        sub(/\047$/, "", class)
                    }
                    if ($i ~ /^comm="[a-zA-Z0-9_.()+-]+"$/) comm = substr($i, 7, length($i)-7)
                }
                if (match($0, /denied +[{] +[a-z0-9_ ]+ +[}]/)) {
                    permission = substr($0, RSTART, RLENGTH)
                    sub(/^denied +[{] +/, "", permission)
                    sub(/ +[}]$/, "", permission)
                    gsub(/ +/, ",", permission)
                }
                print "avc", type, source, target, class, permission, comm > "audit-fields"
            }
            END {print n+0}
        ' /var/log/audit/audit.log* > denials
        if [[ $(cat denials) != 0 ]]; then
            while IFS= read -r fields; do say "$fields"; done < audit-fields
        fi
        test "$(cat denials)" = 0
    fi
}
report() {
    local cursor completion actual result unit line
    # systemd can unload a successful oneshot before the first poll. Its start
    # job remains in the journal. Exclude enrolment and every earlier report.
    journalctl --sync
    cursor=$(journalctl -b -n 0 --show-cursor | sed -n 's/^-- cursor: //p')
    test -n "$cursor"
    if systemctl start brewmdm-report; then
        for _ in $(seq 600); do
            completion=$(journalctl -b --after-cursor="$cursor" _PID=1 UNIT=brewmdm-agent.service JOB_TYPE=start \
                -o cat --output-fields=JOB_RESULT --no-pager)
            if [[ -n $completion ]]; then
                journalctl --sync
                journalctl -b -u brewmdm-agent -o cat > journal
                actual=$(systemctl show brewmdm-agent -p ExecMainStatus --value)
                result=$(systemctl show brewmdm-agent -p Result --value)
                if [[ $actual == "${1:-0}" ]]; then
                    if [[ $actual == 0 && $completion == done && $result == success ||
                          $actual != 0 && $completion == failed && $result == exit-code ]]; then
                        return 0
                    fi
                fi
                break
            fi
            sleep 1
        done
    fi

    # The console journal can stop streaming during package installation.
    # Send only fixed fragments from this attempt over the control port.
    journalctl -b --after-cursor="$cursor" -u brewmdm-agent -u brewmdm-report -o cat --no-pager > report-log
    # No matching text is normal. Keep the ERR trap from interrupting the unit results.
    while IFS= read -r line; do
        say "report log $line"
    done < <(grep -oF \
        -e 'This device is enrolled.' -e 'This device is not enrolled.' -e 'stored enrolment is damaged' \
        -e 'device key service did not answer' -e 'could not start safely' -e 'could not confirm delivery' \
        -e 'did not confirm the last report' -e 'no usable observation' -e 'could not prepare its report' \
        -e 'could not prepare device facts' -e 'delivery of device facts is uncertain' \
        -e 'machine ID is missing or changed' -e 'report could not be stored' -e 'Permission denied' \
        -e 'PROOF launch' -e 'Formula operation could not finish' -e 'Homebrew inventory could not be read' \
        report-log | tail -6 || :)
    for unit in brewmdm-report brewmdm-agent; do
        actual=$(systemctl show "$unit" -p ExecMainStatus --value)
        result=$(systemctl show "$unit" -p Result --value)
        say "report unit $unit exit $actual result $result"
    done
    case ${completion:-missing} in
        done|failed|missing|dependency|timeout|canceled) ;;
        *) completion=unexpected ;;
    esac
    say "report failed expected ${1:-0} job ${completion:-missing}"
    return 1
}
launches() {
    local count
    count=$(awk '/^PROOF launch$/ {n++} END {print n+0}' journal)
    test "$((previous + count))" = "$1"
}
inspected() {
    local answer
    answer=$(sed -n "s/^PROOF \\(inspected $1.*\\)/\\1/p" journal)
    test -n "$answer"
    # The inspection hook leaves the separator after an empty version list.
    say "${answer% }"
}
if [[ ! -e previous ]]; then
    previous=0
    case "$ID-$VERSION_ID" in
        ubuntu-26.04)
            say ubuntu
            export DEBIAN_FRONTEND=noninteractive
            apt-get update
            apt-get install -y git curl build-essential procps file ./*.deb
            install -m644 certificate.pem /usr/local/share/ca-certificates/lifecycle.crt
            update-ca-certificates ;;
        fedora-44)
            test "$(getenforce)" = Enforcing
            say 'fedora enforcing'
            # journalctl --sync asks journald to inspect its socket queue.
            # Fedora added the permission in selinux-policy 44.4 (RHBZ 2467668).
            # SELinux rechecks the controlling tty as well as open descriptors
            # when the RPM script enters load_policy_t. Detach from ttyS1.
            setsid --wait dnf upgrade -y selinux-policy selinux-policy-targeted 3>&-
            policy=$(rpm -q selinux-policy-targeted)
            say "$policy"
            dnf install -y audit git-core file procps-ng gcc gcc-c++ make ./*.rpm
            systemctl enable --now auditd
            audit_check
            install -m644 certificate.pem /etc/pki/ca-trust/source/anchors/lifecycle.crt
            update-ca-trust ;;
        *) say "failed line $LINENO"; exit 1 ;;
    esac
    systemctl mask --now brewmdm-report.timer
    # QEMU user networking maps the guest's gateway to the host loopback.
    gateway=$(ip -4 route show default | awk 'NR==1 { print $3 }')
    test -n "$gateway"
    echo "$gateway mdm.example.test" >> /etc/hosts
    curl -fsS -o /dev/null https://mdm.example.test/readyz
    install -d -m755 /home/linuxbrew /etc/brewmdm
    install -o brewmdm-formula -g brewmdm-formula -m755 -d "$prefix" "$prefix/bin"
    install -o brewmdm-formula -g brewmdm-formula -m700 -d "$cache" "$worker_home"
    owner git clone -q --depth=1 --branch 7.0.22 https://github.com/Homebrew/brew.git "$prefix/Homebrew"
    test "$(owner git -C "$prefix/Homebrew" rev-parse HEAD)" = 32a8866f741cf6a8768c5ce368005f2c52a9b1f0
    owner ln -s ../Homebrew/bin/brew "$prefix/bin/brew"
    owner "$prefix/bin/brew" fetch --formula --force-bottle tree
    if [[ $ID == fedora ]]; then restorecon -RF /home/linuxbrew "$cache" "$worker_home"; fi
    prefix_owner=$(stat -c %U "$prefix")
    # Without a staged API cache the inspector uses the same local tap as
    # the worker. A newer catalogue would mark the fresh install outdated.
    owner mkdir -p "$tap/Formula/t" "$worker_home/.homebrew"
    owner git init -q "$tap"
    owner git -C "$tap" remote add origin https://github.com/Homebrew/homebrew-core
    owner curl -fsS https://raw.githubusercontent.com/Homebrew/homebrew-core/b1d59844d34b3f592ea590cc52fe18a3e368d206/Formula/t/tree.rb \
        -o "$tap/Formula/t/tree.rb"
    echo HOMEBREW_NO_INSTALL_FROM_API=1 | owner tee "$worker_home/.homebrew/brew.env" >/dev/null
    owner "$prefix/bin/brew" fetch --formula --force-bottle homebrew/core/tree
    owner "$prefix/bin/brew" info --json=v2 --formula -- homebrew/core/tree > recipe
    python3 -c 'import json, sys; sys.exit(json.load(sys.stdin)["formulae"][0]["versions"]["stable"] != "2.2.1")' < recipe
    install -m644 /dev/null /etc/brewmdm/enable-formula-operations
    brewmdm enrol --server https://mdm.example.test --name Runner < authorisation
    for _ in $(seq 120); do
        jobs=$(systemctl list-jobs --no-legend)
        if [[ ! $jobs =~ brewmdm-(report|agent)\.service ]]; then break; fi
        sleep 1
    done
    [[ ! $jobs =~ brewmdm-(report|agent)\.service ]]
    install -m644 /var/lib/brewmdm/policy-bootstrap.candidate bootstrap
    say "bootstrap $(sha256sum bootstrap | cut -c1-64)"
    wait_for trust
    install -m644 bootstrap /etc/brewmdm/policy-bootstrap.json
    systemctl start brewmdm-{inspect,formula}.service
    brewmdm status --formula-operations | grep -F 'allowed locally'
    report
    audit_check
    say 'reader ready'
    wait_for cancel
    report
    launches 0
    test ! -e "$prefix/Cellar/tree"
    say 'cancelled launches=0'
    wait_for install
    report 20
    launches 1
    test -d "$prefix/Cellar/tree/2.2.1"
    inspected install
    audit_check
    grep -Fx 'PROOF discarded committed result reply' journal
    say 'discarded committed result reply'
    wait_for retry
    report
    grep -Fx 'PROOF identical retry' journal
    launches 1
    mv "$worker_home/.homebrew/brew.env" old.env
    mv "$tap" oldtap
    # Publish current metadata for the first time before reporting the upgrade.
    systemctl start "brewmdm-refresh@$prefix_owner.service"
    report
    audit_check
    say 'identical retry launches=1'
    wait_for upgrade
    report 77
    launches 2
    inspected upgrade
    echo 2 > previous
    audit_check
    say "result pending $boot"
    wait_for reboot
    systemctl reboot --no-block
else
    previous=$(cat previous)
    audit_check
    say "rebooted $boot"
    wait_for recover
    report
    launches 2
    say 'recovered launches=2'
    wait_for remove
    report
    inspected uninstall
    grep -F 'Removal verified.' journal
    test ! -e "$prefix/Cellar/tree"
    report
    launches 3
    say 'removed launches=3'
    wait_for finish
    if [[ $ID == fedora ]]; then
        audit_check
        say "denials=$(cat denials)"
    fi
    systemctl is-active --quiet lifecycle-journal.service
    say 'done'
    systemctl poweroff --no-block
fi
