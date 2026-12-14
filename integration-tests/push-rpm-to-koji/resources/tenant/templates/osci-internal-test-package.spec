Name: osci-internal-test-package
Version: 0.2.0
Release: 1
Summary: Temporary bundle for the push-rpm-to-koji e2e
License: GPL-2.0-or-later
Source0: 0.2.0.tar.gz
BuildArch: noarch

%description
Built on stone-stage-p01 by the temporary push-rpm-to-koji e2e pipeline.
The source tarball is the upstream 0.2.0 tag. No dist-git lookaside.

%prep
%setup -q -n redhat-internal-test-package-0.2.0

%build

%install
mkdir -p %{buildroot}%{_datadir}/%{name}
echo "push-rpm-to-koji e2e" > %{buildroot}%{_datadir}/%{name}/README

%files
%{_datadir}/%{name}/README

%changelog
* Mon Dec 14 2026 Konflux Release e2e <konflux-release-team@redhat.com> - 0.2.0-1
- Temporary stone-stage-p01 bundle for push-rpm-to-koji
