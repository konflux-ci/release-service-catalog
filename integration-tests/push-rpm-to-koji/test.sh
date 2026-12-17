#!/usr/bin/env bash
#
# test.sh - stone-stage-p01 e2e for push-rpm-to-koji.
#
# Releases the signed RPM artifact pinned in test.env. Does not build an RPM.
# See rebuild-pinned-rpm.md.
#

CLEANUP="true"

pre_create_kubernetes_resources() {
    if [[ "${pinned_rpm_image}" != *@sha256:* ]]; then
        log_error "pinned_rpm_image must be pinned by digest (@sha256:...); see rebuild-pinned-rpm.md"
    fi
    echo "Using pinned RPM ${pinned_rpm_image}"
    echo "Expected koji.build-target annotation: ${pinned_koji_build_target}"
}

create_github_repositories() {
    echo "Skipping GitHub repositories. The input is the pinned RPM digest."
}

patch_components_source() {
    echo "Skipping component source patch. The input is the pinned RPM digest."
}

wait_for_components_initialization() {
    echo "Skipping component initialization. The input is the pinned RPM digest."
}

patch_components_source_before_merge() {
    echo "Skipping pre-merge source patch. The input is the pinned RPM digest."
}

merge_github_prs() {
    echo "Skipping pull request merge. The input is the pinned RPM digest."
}

wait_for_plrs_to_appear() {
    echo "Skipping build PipelineRuns. The input is the pinned RPM digest."
}

wait_for_plrs_to_complete() {
    echo "Skipping build PipelineRuns. The input is the pinned RPM digest."
}

wait_for_releases() {
    local release_name="push-rpm-to-koji-release-${uuid}"

    cat <<EOF | kubectl apply -f -
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: ${release_name}
  namespace: ${tenant_namespace}
  labels:
    originating-tool: "${originating_tool}"
    test-run-uuid: "${uuid}"
  annotations:
    test.appstudio.openshift.io/skip-idempotency: "true"
spec:
  snapshot: ${snapshot_name}
  releasePlan: ${release_plan_name}
EOF

    export RELEASE_NAME="${release_name}"
    export RELEASE_NAMESPACE="${tenant_namespace}"
    "${SUITE_DIR}/../scripts/wait-for-release.sh"
    export RELEASE_NAMES="${release_name}"
}

verify_release_contents() {
    local failures=0
    local failed_releases=""
    local -a release_names=()
    local RELEASE_NAME

    read -r -a release_names <<< "${RELEASE_NAMES}"
    for RELEASE_NAME in "${release_names[@]}"; do
        echo "Verifying Release ${RELEASE_NAME} in ${RELEASE_NAMESPACE}"
        local release_json snapshot_json managed_plr_full managed_plr_name task_status
        release_json=$(kubectl get release/"${RELEASE_NAME}" -n "${RELEASE_NAMESPACE}" -ojson)
        jq '.status.conditions' <<< "${release_json}"

        local release_snapshot
        release_snapshot=$(jq -r '.spec.snapshot // ""' <<< "${release_json}")
        if [ "${release_snapshot}" != "${snapshot_name}" ]; then
            echo "Release snapshot ${release_snapshot} is not ${snapshot_name}"
            failures=$((failures + 1))
            failed_releases="${RELEASE_NAME} ${failed_releases}"
            continue
        fi

        snapshot_json=$(kubectl get snapshot/"${snapshot_name}" -n "${RELEASE_NAMESPACE}" -ojson)
        local image url rev
        image=$(jq -r --arg n "${component_name}" \
            '.spec.components[] | select(.name == $n) | .containerImage' <<< "${snapshot_json}")
        url=$(jq -r --arg n "${component_name}" \
            '.spec.components[] | select(.name == $n) | .source.git.url' <<< "${snapshot_json}")
        rev=$(jq -r --arg n "${component_name}" \
            '.spec.components[] | select(.name == $n) | .source.git.revision' <<< "${snapshot_json}")
        if [ "${image}" != "${pinned_rpm_image}" ]; then
            echo "Snapshot image ${image} does not match pinned ${pinned_rpm_image}"
            failures=$((failures + 1))
        fi
        if [ "${url}" != "${pinned_rpm_git_url}" ] || [ "${rev}" != "${pinned_rpm_git_revision}" ]; then
            echo "Snapshot git identity does not match the signed revision"
            failures=$((failures + 1))
        fi

        managed_plr_full=$(jq -r '.status.managedProcessing.pipelineRun // ""' <<< "${release_json}")
        if [ -z "${managed_plr_full}" ]; then
            echo "managedProcessing.pipelineRun is empty"
            failures=$((failures + 1))
            failed_releases="${RELEASE_NAME} ${failed_releases}"
            continue
        fi
        managed_plr_name=$(basename "${managed_plr_full}")
        task_status=$(kubectl get taskrun -n "${managed_namespace}" \
            -l "tekton.dev/pipelineRun=${managed_plr_name},tekton.dev/pipelineTask=push-rpm-to-koji" \
            -o jsonpath='{.items[0].status.conditions[?(@.type=="Succeeded")].status}' 2>/dev/null || echo "")
        if [ "${task_status}" = "True" ]; then
            echo "push-rpm-to-koji TaskRun succeeded"
        else
            echo "push-rpm-to-koji TaskRun did not succeed (status=${task_status:-missing})"
            failures=$((failures + 1))
            failed_releases="${RELEASE_NAME} ${failed_releases}"
        fi
    done

    if [ "${failures}" -gt 0 ]; then
        echo "Releases failed: ${failed_releases}"
        exit 1
    fi
    echo "push-rpm-to-koji release succeeded"
}
