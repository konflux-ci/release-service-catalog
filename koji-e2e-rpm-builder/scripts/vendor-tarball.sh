#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="${ROOT}/rpm-sources/0.2.0.tar.gz"
URL="https://github.com/packit/redhat-internal-test-package/archive/refs/tags/0.2.0.tar.gz"
curl -fsSL -o "${DEST}" "${URL}"
sha512sum "${DEST}"
echo "Wrote ${DEST}"