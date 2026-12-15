#!/usr/bin/env bash
# Print PINNED_RPM_* exports from a succeeded component build PipelineRun.
set -euo pipefail
NS="${1:-dev-release-team-tenant}"
PR="${2:?PipelineRun name}"
results=$(kubectl get pipelinerun/"${PR}" -n "${NS}" -o jsonpath='{range .status.results[*]}{.name}={.value}{"\n"}{end}')
image_url=$(echo "${results}" | sed -n 's/^IMAGE_URL=//p' | head -1)
image_digest=$(echo "${results}" | sed -n 's/^IMAGE_DIGEST=//p' | head -1)
chains_url=$(echo "${results}" | sed -n 's/^CHAINS-GIT_URL=//p' | head -1)
chains_rev=$(echo "${results}" | sed -n 's/^CHAINS-GIT_COMMIT=//p' | head -1)
if [ -z "${image_url}" ] || [ -z "${image_digest}" ]; then
    echo "Missing IMAGE_URL/IMAGE_DIGEST on ${PR}" >&2
    exit 1
fi
cat <<EOF
export PINNED_RPM_IMAGE="${image_url}@${image_digest}"
export PINNED_RPM_GIT_URL="${chains_url}"
export PINNED_RPM_GIT_REVISION="${chains_rev}"
# Verify annotation:
# oras manifest fetch "\${PINNED_RPM_IMAGE}" | jq -r '.annotations."koji.build-target"'
EOF