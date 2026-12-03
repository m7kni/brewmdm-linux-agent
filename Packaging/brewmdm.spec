%global debug_package %{nil}
%global _build_id_links none
# Do not strip or otherwise rewrite the prebuilt release payload.
%global __os_install_post %{nil}

Name: brewmdm
Version: %{agent_version}
Release: 1
Summary: BrewMDM local Homebrew observer
# Private CI packages only; release packaging must review redistribution notices.
License: LicenseRef-BrewMDM AND Apache-2.0 WITH LLVM-exception
ExclusiveArch: x86_64 aarch64
# The private Swift libraries are not a public library provider. Their OS
# dependencies are listed explicitly for the Fedora target.
AutoReqProv: no
Requires: systemd, glibc >= 2.35, libgcc, libstdc++, libatomic, libcurl.so.4()(64bit), libxml2, ca-certificates, tzdata
Requires(post): systemd

%description
Collects a local Homebrew inventory without enrolling or uploading.

%install
mkdir -p "%{buildroot}"
cp -a "%{agent_payload}/." "%{buildroot}/"

%post
systemd-sysusers brewmdm.conf

%files
/usr/bin/brewmdm
/usr/lib/brewmdm
/usr/lib/systemd/system/brewmdm.service
/usr/lib/sysusers.d/brewmdm.conf
