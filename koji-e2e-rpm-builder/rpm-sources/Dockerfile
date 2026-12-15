# Konflux Component dockerfileUrl only; the RPM is built by build-rpm-package, not this image.
FROM registry.access.redhat.com/ubi9/ubi-minimal:latest
LABEL org.opencontainers.image.title="koji-e2e-rpm-2953 sources"
COPY osci-internal-test-package.spec sources mock.cfg 0001-Change-hacker-to-haxxor.patch ./
COPY 0.2.0.tar.gz ./