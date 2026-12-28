#!/usr/bin/env bash
# Run inside the target distribution with its native package tools.
set -euo pipefail
if [[ $# != 4 || ! $2 =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo 'usage: build.sh deb|rpm MAJOR.MINOR.PATCH RUNTIME_DIR OUTPUT_DIR' >&2
    exit 2
fi
format=$1
version=$2
runtime=$(realpath "$3")
mkdir -p "$4"
output=$(realpath "$4")
source=$(cd -- "$(dirname -- "$0")" && pwd -P)
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

case "$(uname -m)" in
    x86_64) deb_arch=amd64; rpm_arch=x86_64 ;;
    aarch64) deb_arch=arm64; rpm_arch=aarch64 ;;
    *) echo 'unsupported package architecture' >&2; exit 2 ;;
esac

tree=$work/tree
docs=$tree/usr/share/doc/brewmdm
if [[ ! -s "$runtime/THIRD-PARTY-NOTICES" ]]; then
    echo 'Cannot build a package without third-party notices.' >&2
    exit 1
fi
install -D -m 0644 "$runtime/THIRD-PARTY-NOTICES" "$docs/THIRD-PARTY-NOTICES"
install -D -m 0755 "$runtime/brewmdm" "$tree/usr/lib/brewmdm/brewmdm"
install -m 0755 "$runtime/brewmdm-signer" "$tree/usr/lib/brewmdm/brewmdm-signer"
# Its own account must not be able to read it. The signer checks this mode.
# Fedora labels this executable bin_t in libexec. In the library directory the
# daemon stays in systemd's SELinux domain and cannot connect to its server.
install -D -m 0711 "$runtime/brewmdm-agent" "$tree/usr/libexec/brewmdm-agent"
install -m 0644 "$runtime"/*.so* "$tree/usr/lib/brewmdm/"
install -m 0755 "$source/brewmdm-tar" "$tree/usr/lib/brewmdm/"
commit=$(<"$runtime/source-commit")
if [[ ! $commit =~ ^[0-9a-f]{40}$ ]]; then
    echo 'Expected the source commit of the packaged executables.' >&2
    exit 1
fi
sed -e "s/@VERSION@/$version/g" -e "s/@COMMIT@/$commit/g" "$source/brewmdm-launcher" > "$work/launcher"
install -D -m 0755 "$work/launcher" "$tree/usr/bin/brewmdm"
printf '%s\n' "$version" > "$work/version"
install -m 0644 "$work/version" "$tree/usr/lib/brewmdm/version"
install -m 0644 "$source/updates.py" "$tree/usr/lib/brewmdm/"
install -D -m 0644 "$source/brewmdm.service" "$tree/usr/lib/systemd/system/brewmdm.service"
for unit in brewmdm-formula.service brewmdm-inspect.service brewmdm-agent.service brewmdm-signer.service brewmdm-report.service brewmdm-report.timer \
    'brewmdm-refresh@.service' 'brewmdm-refresh@.timer'; do
    install -m 0644 "$source/$unit" "$tree/usr/lib/systemd/system/$unit"
done
# Always on, because it does nothing before the enrolment.
install -d "$tree/usr/lib/systemd/system/timers.target.wants"
ln -s ../brewmdm-report.timer "$tree/usr/lib/systemd/system/timers.target.wants/brewmdm-report.timer"
install -m 0755 "$source/brewmdm-refresh-cache" "$tree/usr/libexec/"
install -m 0755 "$source/brewmdm-refresh-timer" "$tree/usr/lib/brewmdm/"
install -D -m 0644 "$source/brewmdm.conf" "$tree/usr/lib/sysusers.d/brewmdm.conf"
install -D -m 0644 "$source/brewmdm-tmpfiles.conf" "$tree/usr/lib/tmpfiles.d/brewmdm.conf"

# The lifecycle test builds throwaway packages. It asks for the fastest compression, because the
# default levels take minutes over the private Swift libraries.
deb_compression=()
rpm_compression=()
if [[ -n ${BREWMDM_PACKAGE_FAST:-} ]]; then
    deb_compression=(-Zzstd -z1)
    rpm_compression=(--define '_binary_payload w1.zstdio')
fi

case "$format" in
    deb)
        test "$(dpkg --print-architecture)" = "$deb_arch"
        install -m 0700 "$runtime/brewmdm-ubuntu-updater" "$tree/usr/lib/brewmdm/brewmdm-ubuntu-updater"
        install -m 0700 "$source/ubuntu-apply.py" "$tree/usr/lib/brewmdm/ubuntu-apply.py"
        install -m 0644 "$source/brewmdm-ubuntu-updates.service" "$tree/usr/lib/systemd/system/"
        install -m 0644 "$source/brewmdm-ubuntu-updater.socket" "$tree/usr/lib/systemd/system/"
        install -m 0644 "$source/brewmdm-ubuntu-updater.service" "$tree/usr/lib/systemd/system/"
        install -D -m 0644 "$source/ubuntu-updates.conf" "$tree/usr/lib/systemd/system/brewmdm-report.service.d/ubuntu-updates.conf"
        install -D -m 0644 "$source/ubuntu-updater.conf" "$tree/usr/lib/systemd/system/brewmdm-agent.service.d/ubuntu-updater.conf"
        # Enable only the updater socket. The local enable switch stays absent so updates start off.
        install -d "$tree/usr/lib/systemd/system/sockets.target.wants"
        ln -s ../brewmdm-ubuntu-updater.socket "$tree/usr/lib/systemd/system/sockets.target.wants/brewmdm-ubuntu-updater.socket"
        printf '%s\n' \
            'f+ /run/brewmdm-report/ubuntu-updates.json 0640 root brewmdm -' \
            'd /run/brewmdm-ubuntu-updater 0750 root brewmdm -' >> "$tree/usr/lib/tmpfiles.d/brewmdm.conf"
        install -d "$tree/DEBIAN"
        install -m 0644 "$docs/THIRD-PARTY-NOTICES" "$docs/copyright"
        printf 'Package: brewmdm\nVersion: %s\nArchitecture: %s\n' "$version" "$deb_arch" > "$tree/DEBIAN/control"
        # The observer does not use FoundationXML. Ubuntu 26.04's libxml2-16
        # has a different SONAME from libxml2, so do not list it as an alternative.
        cat >> "$tree/DEBIAN/control" <<'CONTROL'
Maintainer: BrewMDM
Section: admin
Priority: optional
Depends: systemd, libarchive-tools, libc6 (>= 2.35), libgcc-s1, libstdc++6, libatomic1, libcurl4t64, ca-certificates, tzdata, python3-apt, apt, gpgv, ubuntu-keyring
Description: BrewMDM agent
 Enrols this machine with a BrewMDM server and observes its local Homebrew.
CONTROL
        install -m 0755 "$source/deb-postinst" "$tree/DEBIAN/postinst"
        install -m 0755 "$source/deb-prerm" "$tree/DEBIAN/prerm"
        dpkg-deb --root-owner-group "${deb_compression[@]}" --build "$tree" "$output/brewmdm_${version}_${deb_arch}.deb"
        ;;
    rpm)
        test "$(rpm --eval '%{_arch}')" = "$rpm_arch"
        rpmbuild -bb "${rpm_compression[@]}" --define "_topdir $work/rpm" \
            --define "agent_version $version" --define "agent_payload $tree" "$source/brewmdm.spec"
        filename=brewmdm-${version}-1.${rpm_arch}.rpm
        install -m 0644 "$work/rpm/RPMS/$rpm_arch/$filename" "$output/$filename"
        ;;
    *) echo 'unsupported package format' >&2; exit 2 ;;
esac
