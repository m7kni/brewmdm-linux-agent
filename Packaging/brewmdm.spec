%global debug_package %{nil}
%global _build_id_links none
# Do not strip or otherwise rewrite the prebuilt release payload.
%global __os_install_post %{nil}

Name: brewmdm
Version: %{agent_version}
Release: 1
Summary: BrewMDM agent
# Private CI packages only; release packaging must review redistribution notices.
License: LicenseRef-BrewMDM AND Apache-2.0 WITH LLVM-exception
ExclusiveArch: x86_64 aarch64
# The private Swift libraries are not a public library provider. Their OS
# dependencies are listed explicitly for the Fedora target.
AutoReqProv: no
Requires: systemd, glibc >= 2.35, libgcc, libstdc++, libatomic, libcurl.so.4()(64bit), libxml2, ca-certificates, tzdata, python3
Requires(post): systemd

%description
Enrols this machine with a BrewMDM server and observes its local Homebrew.

%install
mkdir -p "%{buildroot}"
cp -a "%{agent_payload}/." "%{buildroot}/"

%post
systemd-sysusers brewmdm.conf
systemd-tmpfiles --create brewmdm.conf
if [ -d /run/systemd/system ]; then
    systemctl daemon-reload
    # A signer that cannot become ready says why in the journal, and must not stop the installation.
    systemctl try-restart brewmdm-signer.service || :
    systemctl start brewmdm-report.timer || :
fi
# First installation only, so that an upgrade keeps an administrator's choice.
if [ "$1" -eq 1 ]; then /usr/lib/brewmdm/brewmdm-refresh-timer enable; fi

%preun
if [ "$1" -eq 0 ]; then
    /usr/lib/brewmdm/brewmdm-refresh-timer disable
    # The device key stays in /var/lib/brewmdm-identity.
    if [ -d /run/systemd/system ]; then systemctl stop brewmdm-report.timer brewmdm-report.service brewmdm-agent.service brewmdm-formula.service brewmdm-inspect.service brewmdm-signer.service; fi
fi

%files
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
