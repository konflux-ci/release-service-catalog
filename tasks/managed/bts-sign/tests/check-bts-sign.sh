#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT=$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)
TASK="${REPO_ROOT}/tasks/managed/bts-sign/bts-sign.yaml"
PIPELINE="${REPO_ROOT}/pipelines/managed/push-artifacts-to-storage/push-artifacts-to-storage.yaml"
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/bts-sign-check.XXXXXX")
trap 'rm -rf "${WORK_DIR}"' EXIT
export WORK_DIR
EXPECTED_ARTIFACT="quay.io/example/data@sha256:test"
ARTIFACT_JSON=$(jq -cn --arg artifact "${EXPECTED_ARTIFACT}" '$artifact')

# Mock only the external CLI and API; execute the caller's actual script.
internal-request() {
    jq -n --args '$ARGS.positional' -- "$@" > "${WORK_DIR}/request-args.json"
    return "${MOCK_REQUEST_EXIT}"
}
kubectl() {
    jq -n --args '$ARGS.positional' -- "$@" > "${WORK_DIR}/get-args.json"
    [[ -f "${WORK_DIR}/request-args.json" ]] || return 92
    [[ "${MOCK_KUBECTL_EXIT}" == 0 ]] || return "${MOCK_KUBECTL_EXIT}"
    jq '.' "${WORK_DIR}/requests.json"
}
export -f internal-request kubectl

yq -r '.spec.steps[] | select(.name == "request-bts-sign") | .script' "${TASK}" > "${WORK_DIR}/caller.sh"
[[ -s "${WORK_DIR}/caller.sh" ]]
jq -n '{components: [{name: "allowed-rpm"}, {name: "other-rpm"}]}' > "${WORK_DIR}/snapshot.json"
jq -n '{status: {attribution: {author: "test-author"}}}' > "${WORK_DIR}/release.json"
cp "${WORK_DIR}/snapshot.json" "${WORK_DIR}/snapshot-original.json"

write_requests() {
    jq -n --argjson artifact "$1" --argjson count "${2:-1}" --arg status "${3:-True}" '{
      items: [range(0; $count) | {
        metadata: {name: "bts-sign-test"},
        status: {
          pipelineRun: "rhtap-releng-tenant/internalrequest-test",
          conditions: [{type: "Succeeded", status: $status}],
          results: {sourceDataArtifact: $artifact}
        }
      }]
    }' > "${WORK_DIR}/requests.json"
}

run_caller() {
    rm -f "${WORK_DIR}/result" "${WORK_DIR}/request-args.json" "${WORK_DIR}/get-args.json"
    DATA_FILE="${WORK_DIR}/data.json" \
    SNAPSHOT_FILE="${WORK_DIR}/snapshot.json" \
    RELEASE_FILE="${WORK_DIR}/release.json" \
    SNAPSHOT_PATH="run/snapshot.json" \
    DATA_PATH="run/data.json" \
    SOURCE_DATA_ARTIFACT="${EXPECTED_ARTIFACT}" \
    OCI_STORAGE="quay.io/example/worker-output" \
    IMAGE_EXPIRES_AFTER="7d" \
    TA_TASK_GIT_URL="https://github.com/example/catalog.git" \
    TA_TASK_GIT_REVISION="catalog-test" \
    ORAS_OPTIONS="--debug" \
    TRUSTED_ARTIFACTS_DEBUG="1" \
    RESULT_FILE="${WORK_DIR}/result" \
    SIGNING_REPO="https://gitlab.cee.redhat.com/signing/signing.git" \
    SIGNING_REVISION="test-bts" \
    PIPELINERUN_UID="test-run" \
    TASKRUN_UID="test-task-run" \
    REQUEST_NAMESPACE="rhtap-releng-tenant" \
    REQUEST_TIMEOUT="2100" \
    PIPELINE_TIMEOUT="0h30m0s" \
    TASK_TIMEOUT="0h25m0s" \
    MOCK_REQUEST_EXIT="${MOCK_REQUEST_EXIT:-0}" \
    MOCK_KUBECTL_EXIT="${MOCK_KUBECTL_EXIT:-0}" \
    bash "${WORK_DIR}/caller.sh" > "${WORK_DIR}/output" 2>&1
}

check_request_args() {
    jq -e --arg artifact "${EXPECTED_ARTIFACT}" --arg allowed "$1" \
      --arg requester "$2" --arg account "${3:-release-service-account}" \
      --arg principal "$4" --arg keytab "$5" --arg secret "$6" '. == [
        "--pipeline", "bts-sign",
        "-p", ("source_data_artifact=" + $artifact),
        "-p", "snapshot_path=run/snapshot.json",
        "-p", "data_path=run/data.json",
        "-p", ("allowed_components=" + $allowed),
        "-p", ("requester=" + $requester),
        "-p", ("kerberos_principal=" + $principal),
        "-p", ("kerberos_keytab=" + $keytab),
        "-p", ("kerberos_keytab_secret=" + $secret),
        "-p", "oci_storage=quay.io/example/worker-output",
        "-p", "oci_artifact_expires_after=7d",
        "-p", "taTaskGitUrl=https://github.com/example/catalog.git",
        "-p", "taTaskGitRevision=catalog-test",
        "-p", "orasOptions=--debug",
        "-p", "trustedArtifactsDebug=1",
        "-p", "taskGitUrl=https://gitlab.cee.redhat.com/signing/signing.git",
        "-p", "taskGitRevision=test-bts",
        "-l", "internal-services.appstudio.openshift.io/pipelinerun-uid=test-run",
        "-l", "internal-services.appstudio.openshift.io/taskrun-uid=test-task-run",
        "-t", "2100", "--service-account", $account,
        "--pipeline-timeout", "0h30m0s", "--task-timeout", "0h25m0s", "-s", "true"
      ]' "${WORK_DIR}/request-args.json" > /dev/null
}

expect_failure() {
    local status
    if run_caller; then
        printf '%s was accepted\n' "$1" >&2
        exit 1
    else
        status=$?
    fi
    [[ ! -f "${WORK_DIR}/result" ]]
    [[ "$(<"${WORK_DIR}/output")" != *'BTS completed'* ]]
    [[ -z "${2:-}" || "${status}" == "$2" ]]
}

# No recipe leaves non-BTS imports alone and does not request signing credentials.
for data in '{}' '{"signOptions":{"bts":{}}}' '{"signOptions":{"bts":{"manifests":null}}}'; do
    printf '%s\n' "${data}" > "${WORK_DIR}/data.json"
    run_caller
    [[ "$(<"${WORK_DIR}/result")" == "${EXPECTED_ARTIFACT}" ]]
    [[ $(wc -c < "${WORK_DIR}/result") -eq ${#EXPECTED_ARTIFACT} ]]
    [[ ! -f "${WORK_DIR}/request-args.json" && ! -f "${WORK_DIR}/get-args.json" ]]
done

# Submit a recipe and return only the artifact from the completed worker.
jq -n '{signOptions: {
  allowedComponents: ["allowed-rpm", "absent-rpm"],
  bts: {manifests: {"allowed-rpm": [{package: "example", product_versions: ["rhel-10"],
    signing_steps: [{id: "sign-x64", path: "./usr/libexec/example.efi", method: "pesign", key_alias: "alias"}]}]}},
  signKeytab: {principal: "check-principal@IPA.REDHAT.COM", name: "check-keytab", secret: "check-keytab-secret"}
}}' > "${WORK_DIR}/data.json"
cp "${WORK_DIR}/data.json" "${WORK_DIR}/data-original.json"
RETURNED_ARTIFACT='quay.io/example/worker-result@sha256:returned'
RETURNED_JSON=$(jq -cn --arg artifact "${RETURNED_ARTIFACT}" '$artifact')
write_requests "${RETURNED_JSON}"
run_caller
[[ "$(<"${WORK_DIR}/result")" == "${RETURNED_ARTIFACT}" ]]
[[ $(wc -c < "${WORK_DIR}/result") -eq ${#RETURNED_ARTIFACT} ]]
[[ "$(<"${WORK_DIR}/output")" == *'Selected snapshot components: ["allowed-rpm"]'* ]]
[[ "$(<"${WORK_DIR}/output")" == *'BTS PipelineRun: rhtap-releng-tenant/internalrequest-test'* ]]
[[ "$(<"${WORK_DIR}/output")" == *'namespace=rhtap-releng-tenant pipelineRunUid=test-run taskRunUid=test-task-run'* ]]
[[ "$(<"${WORK_DIR}/output")" == *'serviceAccount=release-service-account requester=test-author'* ]]
[[ "$(<"${WORK_DIR}/output")" == *'BTS completed'* ]]
[[ "$(<"${WORK_DIR}/output")" != *'BTS failed:'* ]]
check_request_args '["allowed-rpm","absent-rpm"]' test-author release-service-account \
  check-principal@IPA.REDHAT.COM check-keytab check-keytab-secret
if [[ $# -gt 0 ]]; then
    # Optional contract check against the resolved signing pipeline YAML.
    yq -o=json "$1" | jq -e --slurpfile request "${WORK_DIR}/request-args.json" '
      [.spec.params[].name] as $supported |
      [.spec.params[] | select(has("default") | not) | .name] as $required |
      [$request[0] | to_entries[] | select(.value == "-p") |
        .key as $position | $request[0][$position + 1] | split("=")[0]] as $supplied |
      ($supplied - $supported | length == 0) and
      ($required - $supplied | length == 0) and
      ([.spec.results[].name] == ["sourceDataArtifact"])
    ' > /dev/null
fi
jq -e '. == ["get", "internalrequest", "-n", "rhtap-releng-tenant",
  "-l", "internal-services.appstudio.openshift.io/taskrun-uid=test-task-run", "-o", "json"]' \
  "${WORK_DIR}/get-args.json" > /dev/null
cmp "${WORK_DIR}/snapshot.json" "${WORK_DIR}/snapshot-original.json"
cmp "${WORK_DIR}/data.json" "${WORK_DIR}/data-original.json"

# A configured recipe cannot silently hand off the original bundle.
write_requests "${ARTIFACT_JSON}"
expect_failure 'Worker returned the input for a configured recipe'
[[ "$(<"${WORK_DIR}/output")" == *'BTS signing returned the input artifact'* ]]
write_requests "${RETURNED_JSON}"

# Sign requests require an eligible snapshot component, credentials and attribution.
for field in '.signOptions.allowedComponents' '.signOptions.signKeytab.secret' '.signOptions.signKeytab.principal'; do
    jq "del(${field})" "${WORK_DIR}/data-original.json" > "${WORK_DIR}/data.json"
    expect_failure "Signing without ${field}"
    [[ ! -f "${WORK_DIR}/request-args.json" ]]
done
cp "${WORK_DIR}/data-original.json" "${WORK_DIR}/data.json"
jq -n '{}' > "${WORK_DIR}/release.json"
expect_failure 'Signing without attribution'
rm "${WORK_DIR}/release.json"
expect_failure 'Signing without Release metadata'
[[ ! -f "${WORK_DIR}/request-args.json" ]]
jq -n '{status: {attribution: {author: "test-author"}}}' > "${WORK_DIR}/release.json"
jq '.signOptions.bts.mode = "probe"' "${WORK_DIR}/data-original.json" > "${WORK_DIR}/data.json"
expect_failure 'Retired probe mode'
[[ ! -f "${WORK_DIR}/request-args.json" ]]
jq '.signOptions.bts.manifests = {}' "${WORK_DIR}/data-original.json" > "${WORK_DIR}/data.json"
expect_failure 'Malformed recipe'
[[ ! -f "${WORK_DIR}/request-args.json" ]]
jq 'del(.signOptions.signKeytab.name) | .signOptions.signPipelineServiceAccount = "bts-test-account"' \
  "${WORK_DIR}/data-original.json" > "${WORK_DIR}/data.json"
run_caller
check_request_args '["allowed-rpm","absent-rpm"]' test-author bts-test-account \
  check-principal@IPA.REDHAT.COM keytab check-keytab-secret

# Submission, rejection/execution failure, timeout, and result reads must stop the caller.
for status in 1 21 22 124 137; do
    MOCK_REQUEST_EXIT="${status}" expect_failure "Request exit ${status}" "${status}"
    [[ "$(<"${WORK_DIR}/output")" == *"BTS failed: stage=submit-and-wait exit=${status}"* ]]
    [[ -f "${WORK_DIR}/request-args.json" && ! -f "${WORK_DIR}/get-args.json" ]]
done
MOCK_KUBECTL_EXIT=1 expect_failure 'Failed request status read'
[[ "$(<"${WORK_DIR}/output")" == *'BTS failed: stage=read-request exit=1'* ]]

for artifact in null '""' false '[]' '{}' 12; do
    write_requests "${artifact}"
    expect_failure "Invalid result ${artifact}"
    [[ "$(<"${WORK_DIR}/output")" == *'BTS failed: stage=validate-result exit='* ]]
done
for count in 0 2; do
    write_requests "${ARTIFACT_JSON}" "${count}"
    expect_failure "Request count ${count}"
done
for status in False Unknown; do
    write_requests "${ARTIFACT_JSON}" 1 "${status}"
    expect_failure "Unsuccessful request status ${status}"
done

# Invalid input is distinct from missing signing configuration.
jq '.signOptions.allowedComponents = "allowed-rpm"' "${WORK_DIR}/data-original.json" > "${WORK_DIR}/data.json"
expect_failure 'Invalid allowlist'
[[ "$(<"${WORK_DIR}/output")" == *'BTS failed: stage=validate-input exit='* ]]
[[ ! -f "${WORK_DIR}/request-args.json" ]]
jq '.signOptions.allowedComponents = false' "${WORK_DIR}/data-original.json" > "${WORK_DIR}/data.json"
expect_failure 'Boolean allowlist'
[[ ! -f "${WORK_DIR}/request-args.json" ]]
jq '.signOptions.signPipelineServiceAccount = []' "${WORK_DIR}/data-original.json" > "${WORK_DIR}/data.json"
expect_failure 'Invalid service account'
[[ ! -f "${WORK_DIR}/request-args.json" ]]
cp "${WORK_DIR}/data-original.json" "${WORK_DIR}/data.json"
jq -n '{components: [{name: null}]}' > "${WORK_DIR}/snapshot.json"
expect_failure 'Invalid snapshot'
[[ ! -f "${WORK_DIR}/request-args.json" ]]

# Check caller resources, context, and timeout wiring.
yq -o=json "${TASK}" | jq -e '
  (.spec.steps[] | select(.name == "request-bts-sign")) as $caller |
  (.spec.params | map({key: .name, value: .default}) | from_entries) as $defaults |
  (.spec.steps[] | select(.name == "request-bts-sign") | .env |
    map({key: .name, value: .value}) | from_entries) as $env |
  $caller.computeResources.limits.memory == "512Mi" and $caller.computeResources.requests.memory == "512Mi" and
  $defaults.requestTimeout == "2100" and $defaults.pipelineTimeout == "0h30m0s" and
  $defaults.taskTimeout == "0h25m0s" and ($defaults.signingRevision | test("^[a-f0-9]{40}$")) and
  $defaults.signingRepo == "https://gitlab.cee.redhat.com/signing/signing.git" and
  ([.spec.results[].name] == ["sourceDataArtifact"]) and
  $env.TASKRUN_UID == "$(context.taskRun.uid)" and
  $env.REQUEST_NAMESPACE == "$(context.taskRun.namespace)" and
  $env.OCI_STORAGE == "$(params.ociStorage)" and
  $env.IMAGE_EXPIRES_AFTER == "$(params.ociArtifactExpiresAfter)" and
  $env.TA_TASK_GIT_URL == "$(params.taskGitUrl)" and
  $env.TA_TASK_GIT_REVISION == "$(params.taskGitRevision)" and
  $env.REQUEST_TIMEOUT == "$(params.requestTimeout)" and
  $env.PIPELINE_TIMEOUT == "$(params.pipelineTimeout)" and $env.TASK_TIMEOUT == "$(params.taskTimeout)"
' > /dev/null

# Check the actual DAG and result handoff, including promotion isolation.
yq -o=json "${PIPELINE}" | jq -e \
  --arg signingRepo "$(yq -r '.spec.params[] | select(.name == "signingRepo").default' "${TASK}")" \
  --arg signingRevision "$(yq -r '.spec.params[] | select(.name == "signingRevision").default' "${TASK}")" '
  (.spec.params | map({key: .name, value: .default}) | from_entries) as $defaults |
  .spec.tasks as $tasks |
  ($tasks[] | select(.name == "bts-sign")) as $bts |
  ($tasks[] | select(.name == "push-rpm-to-koji")) as $koji |
  $bts.runAfter == ["verify-conforma"] and
  $koji.runAfter == ["bts-sign"] and
  $defaults.signingRepo == $signingRepo and $defaults.signingRevision == $signingRevision and
  ([$bts.params[] | select(.name == "signingRepo") | .value] == ["$(params.signingRepo)"]) and
  ([$bts.params[] | select(.name == "signingRevision") | .value] == ["$(params.signingRevision)"]) and
  $bts.when == [{input: "$(tasks.collect-task-params.results.extractedValues[3])",
                 operator: "notin", values: ["promote"]}] and
  $koji.when == [{input: "$(tasks.collect-task-params.results.extractedValues[3])",
                  operator: "notin", values: ["promote"]}] and
  ([$bts.params[] | select(.name == "sourceDataArtifact") | .value] ==
    ["$(tasks.reduce-snapshot.results.sourceDataArtifact)"]) and
  ([$bts.params[] | select(.name == "ociStorage") | .value] == ["$(params.ociStorage)"]) and
  ([$bts.params[] | select(.name == "ociArtifactExpiresAfter") | .value] ==
    ["$(params.ociArtifactExpiresAfter)"]) and
  ([$koji.params[] | select(.name == "sourceDataArtifact") | .value] ==
    ["$(tasks.bts-sign.results.sourceDataArtifact)"]) and
  all($tasks[] | select(.name == "push-artifacts-to-storage" or .name == "promote-koji-draft-build");
      ([.params[] | select(.name == "sourceDataArtifact") | .value] ==
        ["$(tasks.reduce-snapshot.results.sourceDataArtifact)"]) and
      ([.runAfter[] | select(. == "bts-sign")] | length) == 0 and
      .when == [{input: "$(tasks.collect-task-params.results.extractedValues[3])",
                 operator: "in", values: ["promote"]}])
' > /dev/null

printf 'BTS submission, result handoff, failure paths, and import/promotion wiring passed.\n'
