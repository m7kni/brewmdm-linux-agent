%global debug_package %{nil}
%global _build_id_links none
# Do not strip or otherwise rewrite the prebuilt release payload.
%global __os_install_post %{nil}

Name: brewmdm
Version: %{agent_version}
Release: 1
Summary: BrewMDM agent
# The package carries the full notices for Swift, its runtime and the linked dependencies.
License: Apache-2.0 AND (Apache-2.0 WITH Swift-exception) AND BSD-3-Clause AND BSD-2-Clause AND MIT AND CC0-1.0 AND Unicode-3.0 AND Unicode-DFS-2015 AND (GPL-3.0-or-later WITH GCC-exception-3.1) AND LGPL-2.1-or-later
ExclusiveArch: x86_64 aarch64
# The private Swift libraries are not a public library provider. Their OS
# dependencies are listed explicitly for the Fedora target.
AutoReqProv: no
Requires: systemd, bsdtar, glibc >= 2.35, libgcc, libstdc++, libatomic, libcurl.so.4()(64bit), libxml2, ca-certificates, tzdata, python3
Requires(post): systemd

%description
Enrols this machine with a BrewMDM server and observes its local Homebrew.

%install
mkdir -p "%{buildroot}"
cp -a "%{agent_payload}/." "%{buildroot}/"

%post
set -eu
systemd-sysusers brewmdm.conf
systemd-tmpfiles --create brewmdm.conf
if [ -d /run/systemd/system ]; then
    systemctl daemon-reload || echo 'brewmdm: systemctl daemon-reload failed. Check the journal and retry this command.' >&2
    # A signer that cannot become ready says why in the journal, and must not stop the installation.
    systemctl try-restart brewmdm-signer.service || echo 'brewmdm: systemctl try-restart brewmdm-signer.service failed. Check the journal and retry this command.' >&2
    systemctl start brewmdm-report.timer || echo 'brewmdm: systemctl start brewmdm-report.timer failed. Check the journal and retry this command.' >&2
fi
# First installation only, so that an upgrade keeps an administrator's choice.
if [ "$1" -eq 1 ]; then /usr/lib/brewmdm/brewmdm-refresh-timer enable; fi

%preun
set -eu
if [ "$1" -eq 0 ]; then
    /usr/lib/brewmdm/brewmdm-refresh-timer disable
    # The device key stays in /var/lib/brewmdm-identity.
    if [ -d /run/systemd/system ]; then systemctl stop brewmdm-report.timer brewmdm-report.service brewmdm-agent.service brewmdm-formula.service brewmdm-inspect.service brewmdm-signer.service; fi
fi

%files
%license /usr/share/doc/brewmdm/THIRD-PARTY-NOTICES
/usr/bin/brewmdm
/usr/libexec/brewmdm-agent
/usr/libexec/brewmdm-refresh-cache
/usr/lib/brewmdm
/usr/lib/systemd/system/brewmdm.service
/usr/lib/systemd/system/brewmdm-agent.service
/usr/lib/systemd/system/brewmdm-formula.service
/usr/lib/systemd/system/brewmdm-inspect.service
/usr/lib/systemd/system/brewmdm-signer.service
/usr/lib/systemd/system/brewmdm-report.service
/usr/lib/systemd/system/brewmdm-report.timer
/usr/lib/systemd/system/timers.target.wants/brewmdm-report.timer
/usr/lib/systemd/system/brewmdm-refresh@.service
/usr/lib/systemd/system/brewmdm-refresh@.timer
/usr/lib/sysusers.d/brewmdm.conf
/usr/lib/tmpfiles.d/brewmdm.conf
