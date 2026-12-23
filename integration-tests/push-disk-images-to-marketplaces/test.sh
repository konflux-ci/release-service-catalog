#!/usr/bin/env bash
#
# test.sh - Multi-component e2e for push-disk-images-to-marketplaces.
#
# Both Snapshot components pin one signed build-vm-image disk.vhd.gz.
# This suite does not build a disk. It creates a Release for that Snapshot so
# marketplacesvm-push-disk-images processes both mappings in one run.
#
# --- Global Script Variables ---
CLEANUP="true"

create_github_repositories() {
    echo "Skipping GitHub repositories. The disk is the pinned build-vm-image digest."
}

patch_components_source() {
    echo "Skipping component source patch. The disk is the pinned build-vm-image digest."
}

wait_for_components_initialization() {
    echo "Skipping component initialization. The disk is the pinned build-vm-image digest."
}

patch_components_source_before_merge() {
    echo "Skipping pre-merge source patch. The disk is the pinned build-vm-image digest."
}

merge_github_prs() {
    echo "Skipping pull request merge. The disk is the pinned build-vm-image digest."
}

wait_for_plrs_to_appear() {
    echo "Skipping build PipelineRuns. The disk is the pinned build-vm-image digest."
}

wait_for_plrs_to_complete() {
    echo "Skipping build PipelineRuns. The disk is the pinned build-vm-image digest."
}

wait_for_releases() {
    local release_name="push-disk-images-marketplaces-multi-${uuid}"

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

# --- Release Verification ---

verify_release_contents() {
    local failures=0

    echo "Verifying Release contents for ${RELEASE_NAME} in namespace ${RELEASE_NAMESPACE}..."
    local release_json
    release_json=$(kubectl get release/"${RELEASE_NAME}" -n "${RELEASE_NAMESPACE}" -ojson)
    if [ -z "${release_json}" ]; then
        log_error "Could not retrieve Release JSON for ${RELEASE_NAME}"
    fi

    jq '.status' <<< "${release_json}"

    local release_snapshot snapshot_json snapshot_count
    release_snapshot=$(jq -r '.spec.snapshot // ""' <<< "${release_json}")
    if [ -z "${release_snapshot}" ]; then
        echo "🔴 Release spec.snapshot is empty"
        failures=$((failures+1))
    elif [ "${release_snapshot}" != "${snapshot_name}" ]; then
        echo "🔴 Release snapshot ${release_snapshot} is not the pinned snapshot ${snapshot_name}"
        failures=$((failures+1))
    else
        snapshot_json=$(kubectl get snapshot/"${release_snapshot}" -n "${RELEASE_NAMESPACE}" -ojson)
        snapshot_count=$(jq '.spec.components | length' <<< "${snapshot_json}")
        echo "Snapshot ${release_snapshot} has ${snapshot_count} component(s)"
        if [ "${snapshot_count}" -ne 2 ]; then
            echo "🔴 Expected 2 snapshot components for multi-batch marketplace push, got ${snapshot_count}"
            failures=$((failures+1))
        else
            local snapshot_names missing_snapshot_component=false
            snapshot_names=$(jq -r '.spec.components[].name' <<< "${snapshot_json}")
            if ! grep -Fxq "${component_name}" <<< "${snapshot_names}"; then
                echo "🔴 Snapshot missing component ${component_name}"
                failures=$((failures+1))
                missing_snapshot_component=true
            fi
            if ! grep -Fxq "${component2_name}" <<< "${snapshot_names}"; then
                echo "🔴 Snapshot missing component ${component2_name}"
                failures=$((failures+1))
                missing_snapshot_component=true
            fi
            if [ "${missing_snapshot_component}" = false ]; then
                echo "✅ Snapshot contains ${component_name} and ${component2_name}"
            fi
            local pinned_images pinned_urls pinned_revisions
            pinned_images=$(jq -r '.spec.components[].containerImage' <<< "${snapshot_json}")
            pinned_urls=$(jq -r '.spec.components[].source.git.url' <<< "${snapshot_json}")
            pinned_revisions=$(jq -r '.spec.components[].source.git.revision' <<< "${snapshot_json}")
            if grep -vxF "${pinned_disk_image}" <<< "${pinned_images}" | grep -q .; then
                echo "🔴 Snapshot component image is not the pinned disk digest"
                failures=$((failures+1))
            fi
            if grep -vxF "${pinned_disk_git_url}" <<< "${pinned_urls}" | grep -q .; then
                echo "🔴 Snapshot git url does not match the disk signature"
                failures=$((failures+1))
            fi
            if grep -vxF "${pinned_disk_git_revision}" <<< "${pinned_revisions}" | grep -q .; then
                echo "🔴 Snapshot git revision does not match the disk signature"
                failures=$((failures+1))
            fi
        fi
    fi

    # Verify the managed PipelineRun ran the marketplacesvm-push-disk-images task
    local managed_plr_full
    managed_plr_full=$(jq -r '.status.managedProcessing.pipelineRun // ""' <<< "${release_json}")
    if [ -z "${managed_plr_full}" ]; then
        echo "🔴 managedProcessing.pipelineRun is empty for ${RELEASE_NAME}"
        failures=$((failures+1))
    else
        local managed_plr_name
        managed_plr_name=$(basename "${managed_plr_full}")
        echo "Checking managed PipelineRun ${managed_plr_name} for marketplacesvm-push-disk-images task execution..."

        local push_tr_count
        push_tr_count=$(kubectl get taskrun -n "${managed_namespace}" \
            -l "tekton.dev/pipelineRun=${managed_plr_name}" -o json \
            | jq -r '[.items[] | select(.metadata.labels."tekton.dev/pipelineTask"=="marketplacesvm-push-disk-images")] | length')

        if [ "${push_tr_count}" -ne 1 ]; then
            echo "🔴 Expected exactly 1 TaskRun for marketplacesvm-push-disk-images, got ${push_tr_count}"
            failures=$((failures+1))
        else
            local push_tr_name push_tr_json push_tr_status
            push_tr_name="$(kubectl get taskrun -n "${managed_namespace}" \
                -l "tekton.dev/pipelineRun=${managed_plr_name}" -o json \
                | jq -r '.items[] | select(.metadata.labels."tekton.dev/pipelineTask"=="marketplacesvm-push-disk-images") | .metadata.name')"
            push_tr_json="$(kubectl get taskrun "${push_tr_name}" -n "${managed_namespace}" -o json)"
            push_tr_status="$(jq -r '.status.conditions[]? | select(.type=="Succeeded") | .status // empty' \
                <<< "${push_tr_json}")"

            if [ "${push_tr_status}" != "True" ]; then
                echo "🔴 marketplacesvm-push-disk-images TaskRun did not succeed: ${push_tr_name} (status=${push_tr_status})"
                failures=$((failures+1))
            else
                echo "✅ marketplacesvm-push-disk-images TaskRun succeeded: ${push_tr_name}"

                local push_logs
                if ! push_logs="$(tkn taskrun logs "${push_tr_name}" -n "${managed_namespace}")"; then
                    echo "🔴 Failed to retrieve logs for TaskRun ${push_tr_name}"
                    failures=$((failures+1))
                elif [ -z "${push_logs}" ]; then
                    echo "🔴 TaskRun ${push_tr_name} logs are empty"
                    failures=$((failures+1))
                else
                    # Component names are printed while the disks are prepared, before the
                    # publisher can drop one with no matching destination. Require the Azure
                    # upload result for each mapped VHD, and the publisher --pre-push flag.
                    if ! grep -F "pubtools-marketplacesvm-marketplace-push" <<< "${push_logs}" \
                        | grep -Fq -- "--pre-push"; then
                        echo "🔴 publisher did not run with --pre-push"
                        failures=$((failures+1))
                    else
                        echo "✅ publisher ran with --pre-push"
                    fi

                    local expected_vhds=(
                        "test-disk-image-1.0-${disk_image_respin}-x86_64.vhd"
                        "test-disk-image-comp2-1.0-${disk_image_respin}-x86_64.vhd"
                    )
                    local vhd upload_result
                    for vhd in "${expected_vhds[@]}"; do
                        upload_result="Upload finished for ${vhd} on AZURE-NA"
                        if ! grep -Fq "${upload_result}" <<< "${push_logs}"; then
                            echo "🔴 Azure upload result missing: ${upload_result}"
                            failures=$((failures+1))
                        else
                            echo "✅ ${upload_result}"
                        fi
                    done

                    # Check for any credential validation errors
                    if grep -q "No credential files found" <<< "${push_logs}"; then
                        echo "🔴 marketplacesvm-push-disk-images TaskRun logged credential error"
                        failures=$((failures+1))
                    fi

                    # Check for any file extraction errors
                    if grep -q "Source file.*was not found" <<< "${push_logs}"; then
                        echo "🔴 marketplacesvm-push-disk-images TaskRun logged file extraction error"
                        failures=$((failures+1))
                    fi
                fi
            fi
        fi
    fi

    if [ "${failures}" -gt 0 ]; then
        log_error "Test FAILED with ${failures} failure(s)!"
    fi
    echo "✅ All checks passed."
}
