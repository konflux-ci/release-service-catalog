#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "${ROOT}/build.env"
: "${GIT_URL:?Set GIT_URL to the GitHub repo containing rpm-sources/}"
: "${GIT_REVISION:?Set GIT_REVISION to the commit to build}"
export GIT_URL GIT_REVISION
envsubst < "${ROOT}/konflux/pipelinerun-manual.yaml"