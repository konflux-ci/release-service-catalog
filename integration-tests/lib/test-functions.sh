#!/usr/bin/env bash

# --- Function Definitions ---

# Helper function to log errors
log_error() {
    echo "❌ error: $1"
    exit "${2:-1}" # Exit with provided code or 1 by default
}

# Helper function to log errors
log_warning() {
    echo "⚠️ Warning: $1"
}

apply_ptsv_overrides() {
    local overrides="${PIPELINE_TEST_SUITE_VARS:-}"
    local override_count index key value_type value

    if [ -z "${overrides}" ]; then
        return 0
    fi

    if ! jq -e 'type == "object"' >/dev/null 2>&1 <<< "${overrides}"; then
        log_error "PIPELINE_TEST_SUITE_VARS must be a JSON object"
    fi

    override_count="$(jq 'length' <<< "${overrides}")"
    for ((index = 0; index < override_count; index++)); do
        key="$(jq -r ". | to_entries[${index}].key" <<< "${overrides}")"
        if [[ ! "${key}" =~ ^PTSV_[A-Za-z0-9_]+$ ]]; then
            log_error \
                "Invalid PIPELINE_TEST_SUITE_VARS key '${key}': expected a PTSV_* shell variable"
        fi

        value_type="$(jq -r ". | to_entries[${index}].value | type" <<< "${overrides}")"
        case "${value_type}" in
            string|number|boolean)
                ;;
            *)
                log_error \
                    "Invalid PIPELINE_TEST_SUITE_VARS value for ${key}: expected string, number, or boolean"
                ;;
        esac

        value="$(jq -r ". | to_entries[${index}].value | tostring" <<< "${overrides}")"
        export "${key}=${value}"
    done
}

validate_ptsv_intention() {
    case "${PTSV_INTENTION:-}" in
        ""|staging|e2e)
            ;;
        *)
            log_error "Invalid PTSV_INTENTION '${PTSV_INTENTION}': expected staging or e2e"
            ;;
    esac
}

# Function to check for required environment variables
# depends on global variables: PTSV_COMPONENTS
check_env_vars() {
    echo "Checking required environment variables..."
    local missing_vars=0
    declare -A required_vars=(
        ["GITHUB_TOKEN"]="Missing GITHUB_TOKEN"
        ["VAULT_PASSWORD_FILE"]="Missing VAULT_PASSWORD_FILE"
        ["RELEASE_CATALOG_GIT_URL"]="Missing RELEASE_CATALOG_GIT_URL"
        ["RELEASE_CATALOG_GIT_REVISION"]="Missing RELEASE_CATALOG_GIT_REVISION"
    )

    # Check core required variables
    for var_name in "${!required_vars[@]}"; do
        if [ -z "${!var_name}" ]; then
            echo "❌ error: ${required_vars[$var_name]}"
            missing_vars=$((missing_vars + 1))
        fi
    done

    # Check variables from test.env files (static list of all variables found in test.env files)
    echo "Checking test environment variables..."
    local -a test_env_vars=(
        "application_name"
        "appstudio_component_branch"
        "managed_namespace"
        "managed_sa_name"
        "originating_tool"
        "tenant_namespace"
    )
    for component in ${PTSV_COMPONENTS}; do
        test_env_vars+=("${component}_base_repo_name")
        test_env_vars+=("${component}_base_branch")
        test_env_vars+=("${component}_branch")
        test_env_vars+=("${component}_github_org")
        test_env_vars+=("${component}_git_url")
        test_env_vars+=("${component}_name")
        test_env_vars+=("${component}_repo_name")
        test_env_vars+=("${component}_type")
    done
    for var_name in "${test_env_vars[@]}"; do
        # Check if variable is set
        if [ -z "${!var_name}" ]; then
            echo "❌ error: Missing test environment variable: $var_name"
            missing_vars=$((missing_vars + 1))
        else
            echo "✅ $var_name is set"
        fi
    done

    # Special file validation
    if [ -n "$VAULT_PASSWORD_FILE" ] && [ ! -f "$VAULT_PASSWORD_FILE" ]; then
        echo "❌ error: env var VAULT_PASSWORD_FILE points to a non-existent file: $VAULT_PASSWORD_FILE"
        missing_vars=$((missing_vars + 1))
    fi

    if [ "$missing_vars" -gt 0 ]; then
        log_error "One or more required environment variables are missing or invalid."
    fi

    if [ -n "$KUBECONFIG" ] ; then
      echo "Using provided KUBECONFIG"
    else
      log_warning "KUBECONFIG is not set. Assuming kubectl is configured correctly."
    fi
    echo "Environment variable check complete."
}

# Function to parse script options
# Modifies global variables: CLEANUP, NO_CVE, INTERACTIVE_MODE
parse_options() {
    echo "Parsing script options..."
    local opts # Use local for getopt result storage
    # Note: Using long option names with -a flag to allow single-dash prefix
    # Short option aliases: sc=skip-cleanup, nocve=no-cve, i=interactive
    opts=$(getopt -l "skip-cleanup,no-cve,interactive,sc,nocve,i" -o "" -a -- "$@")
    if [ $? -ne 0 ]; then
        log_error "Failed to parse options."
    fi

    eval set -- "$opts"
    while true; do
        case "$1" in
            --sc|--skip-cleanup)
                CLEANUP="false"
                shift
                ;;
            --nocve|--no-cve)
                NO_CVE="true"
                shift
                ;;
            --i|--interactive)
                INTERACTIVE_MODE="true"
                shift
                ;;
            --)
                shift
                break
                ;;
            *)
                log_error "Internal error in option parsing."
                ;;
        esac
    done
    echo "Options parsed: CLEANUP=${CLEANUP}, NO_CVE=${NO_CVE}, INTERACTIVE_MODE=${INTERACTIVE_MODE:-false}"
}

# Function to get Build PipelineRun URL
# Relies on global variables: kubectl (command), jq (command)
get_build_pipeline_run_url() { # args are ns, app, name
  local ns=$1
  local app=$2
  local name=$3
  local console_url

  # Get the Konflux UI url from the pipelines-as-code configmap. Unlike deriving it from
  # the kubeconfig api server url, this works under in-cluster auth too, where there is no
  # kubeconfig current-context to read.
  console_url="$(kubectl get cm/pipelines-as-code -n openshift-pipelines -ojson 2>/dev/null \
    | jq -r '.data."custom-console-url" // empty')"
  # get rid of trailing slash
  console_url=${console_url%/}

  if [ -z "$console_url" ]; then
      log_warning "Could not retrieve custom-console-url. URL might be incomplete."
      echo "kubectl get cm/pipelines-as-code -n openshift-pipelines -ojson" # Add command for easier debugging
      echo "${ns}/applications/${app}/pipelineruns/${name}" # Fallback or partial URL
  else
      echo "${console_url}/ns/${ns}/applications/${app}/pipelineruns/${name}"
  fi
}

# Delete Releases after removing the test's ReleasePlan to stop new automated releases.
cleanup_test_releases() {
    if [ -z "${uuid:-}" ] || [ -z "${tenant_namespace:-}" ] || [ -z "${originating_tool:-}" ]; then
        echo "Skipping Release CR cleanup: test identity or namespace not set"
        return 0
    fi

    # Automated Releases may exist before the harness gets to patch their cleanup labels.
    # Each suite's ReleasePlan name includes its run UUID, so parallel runs stay isolated.
    if [ -n "${release_plan_name:-}" ]; then
        kubectl delete release -n "${tenant_namespace}" \
            -l "release.appstudio.openshift.io/releasePlan=${release_plan_name}" \
            --ignore-not-found || echo "Warning: Failed to delete Releases for ${release_plan_name}"
    fi

    kubectl delete release -n "${tenant_namespace}" \
        -l "test-run-uuid=${uuid},originating-tool=${originating_tool}" \
        --ignore-not-found || echo "Warning: Failed to delete labeled test Releases"
}

# True unless test.env sets CREATE_GITHUB_REPOSITORIES=false. Suites that never
# create a GitHub repository must set that so cleanup does not delete one.
suite_creates_github_repositories() {
  [ "${CREATE_GITHUB_REPOSITORIES:-true}" = "true" ]
}

# Function for cleaning up resources
# Relies on global variables: CLEANUP, SUITE_DIR, component_repo_name, component_branch, tmpDir, advisory_yaml_dir
# Optional variables: component2_repo_name (for multi-component tests), uuid (from test.env), tenant_namespace,
# CREATE_GITHUB_REPOSITORIES (false skips repository and webhook cleanup)
# Optional suite hook: suite_exit_cleanup() in <suite>/test.sh (runs before resource cleanup; always invoked).
# Suites that patch decrypt_secrets output in place should delete those files here so the next run decrypts fresh.
cleanup_resources() {
  local err=${1:-0} # Default to 0 if no error code passed
  local line=${2:-"N/A"}
  local command=${3:-"N/A"}
  local cleanup_log_file=""
  local cleanup_status=0
  local pkill_output_file="/dev/null"

  if [ "$err" -ne 0 ] ; then
    echo "$0: ERROR: Command '$command' failed at line $line - exited with status $err"
  fi

  if type suite_exit_cleanup &>/dev/null; then
    if ! ( set +eo pipefail; suite_exit_cleanup ); then
      echo "Warning: suite_exit_cleanup failed (temporary credential files may remain on disk; continuing with resource cleanup)" >&2
    fi
  fi

  if [ "${CLEANUP}" == "true" ]; then
    echo "Performing cleanup..."
    # cleanup...so we can ignore errors
    set +eo pipefail

    cleanup_log_file=$(mktemp)
    echo "Cleanup log file: ${cleanup_log_file}"
    echo -e "\n--- Cleanup Log ---" > "${cleanup_log_file}"

    # Clean up the component GitHub repositories. Iterate PTSV_COMPONENTS so any
    # component a suite adds is covered automatically (matches how they are
    # created). Deduplicate, since some components share one repo (e.g.
    # component2 reuses the component repo, multi_happy_component_2 reuses
    # multi_happy_component_1's) so each repo is deleted only once.
    # Skip when the suite did not create a repository. The name in test.env can
    # match an existing repo when a uuid is reused.
    if suite_creates_github_repositories; then
      local _deleted_repos=" "
      for component in ${PTSV_COMPONENTS}; do
        local _rv="${component}_repo_name"
        local _repo="${!_rv}"
        if [ -n "${_repo}" ] && [[ "${_deleted_repos}" != *" ${_repo} "* ]]; then
          echo "Deleting Github repository ${_repo} ..." >> "${cleanup_log_file}"
          "${SUITE_DIR}/../scripts/delete-repository.sh" "${_repo}"
          _deleted_repos="${_deleted_repos}${_repo} "
        fi
      done
    else
      echo "Skipping GitHub repository cleanup; this suite did not create one" | tee -a "${cleanup_log_file}"
    fi

    if [ -n "$tmpDir" ] && [ -d "$tmpDir" ]; then
        echo "Deleting test resources..." | tee -a "${cleanup_log_file}"
        if [ -f "$tmpDir/tenant-resources.yaml" ]; then
            kubectl delete -f "$tmpDir/tenant-resources.yaml" -n "${tenant_namespace}" \
              >> "${cleanup_log_file}" 2>&1
        fi
        if [ -f "$tmpDir/managed-resources.yaml" ]; then
            kubectl delete -f "$tmpDir/managed-resources.yaml" -n "${managed_namespace}" \
              >> "${cleanup_log_file}" 2>&1
        fi
        rm -rf "${tmpDir}"
    else
        echo "tmpDir not set or not a directory, skipping k8s resource cleanup." | tee -a "${cleanup_log_file}"
    fi

    cleanup_test_releases >> "${cleanup_log_file}" 2>&1

    # Clean up ImageRepository objects created by the image controller for test components.
    # These may have no ownerReferences, so they may not be cascade-deleted with the Component.
    # Relies on PTSV_COMPONENTS so any component a suite adds is covered automatically.
    if [ -n "$tenant_namespace" ]; then
        for component in ${PTSV_COMPONENTS}; do
            local _v="${component}_name"
            local comp="${!_v}"
            if [ -n "$comp" ]; then
                echo "Deleting ImageRepository for component ${comp}..." | tee -a "${cleanup_log_file}"
                kubectl delete imagerepository -n "${tenant_namespace}" \
                    -l "appstudio.redhat.com/component=${comp}" \
                    --ignore-not-found >> "${cleanup_log_file}" 2>&1 || \
                    echo "Warning: Failed to delete ImageRepository for component ${comp}" | tee -a "${cleanup_log_file}"
            fi
        done
    fi

    # Remove the test webhook entries so pipelines-as-code-webhooks-secret doesn't grow to
    # its limit and cause "etcdserver: request is too large".
    # Only remove an entry when this run created the repository.
    if suite_creates_github_repositories && [ -n "$tenant_namespace" ]; then
        for component in ${PTSV_COMPONENTS}; do
            local _v="${component}_git_url"
            local _git_url="${!_v}"
            if [ -n "$_git_url" ]; then
                echo "Removing webhook secret entry for ${_git_url}..." | tee -a "${cleanup_log_file}"
                "${SUITE_DIR}/../scripts/remove-webhook-secret-entry.sh" "${tenant_namespace}" "${_git_url}" \
                    >> "${cleanup_log_file}" 2>&1 || \
                    echo "Warning: Failed to remove webhook secret entry for ${_git_url}" | tee -a "${cleanup_log_file}"
            fi
        done
    fi

    if [ -n "$advisory_yaml_dir" ] && [ -d "$advisory_yaml_dir" ]; then
        echo "Removing advisory YAML directory..." | tee -a "${cleanup_log_file}"
        rm -rf "${advisory_yaml_dir}" >> "${cleanup_log_file}" 2>&1
    fi
  else
    echo "Skipping cleanup as per --skip-cleanup flag."
  fi

  if [ -n "${cleanup_log_file}" ]; then
    pkill_output_file="${cleanup_log_file}"
  fi

  echo "Killing any child processes..." | tee -a "${pkill_output_file}" >/dev/null
  pkill -e -P $$ >> "${pkill_output_file}" 2>&1 || {
    local pkill_status=$?
    if [ "${pkill_status}" -ne 1 ]; then
      cleanup_status="${pkill_status}"
    fi
  }

  return "${cleanup_status}"
}

# Function to decrypt secrets if they don't exist
# Relies on global variable: VAULT_PASSWORD_FILE
# Arguments:
#   $1: location of test suite directory
decrypt_secrets() {
    local suite_dir=$1
    echo "Checking and decrypting secrets..."
    mkdir -p "${suite_dir}/resources/tenant/secrets"
    mkdir -p "${suite_dir}/resources/managed/secrets"

    local tenant_secrets_file="${suite_dir}/resources/tenant/secrets/tenant-secrets.yaml"
    local managed_secrets_file="${suite_dir}/resources/managed/secrets/managed-secrets.yaml"

    if [ ! -f "${tenant_secrets_file}" ]; then
      echo "Tenant secrets missing...decrypting ${suite_dir}/vault/tenant-secrets.yaml"
      ansible-vault decrypt "${suite_dir}/vault/tenant-secrets.yaml" --output "${tenant_secrets_file}" --vault-password-file "$VAULT_PASSWORD_FILE"
    else
      echo "Tenant secrets already exist."
    fi

    if [ ! -f "${managed_secrets_file}" ]; then
      echo "Managed secrets missing...decrypting ${suite_dir}/vault/managed-secrets.yaml"
      ansible-vault decrypt "${suite_dir}/vault/managed-secrets.yaml" --output "${managed_secrets_file}" --vault-password-file "$VAULT_PASSWORD_FILE"
    else
      echo "Managed secrets already exist."
    fi
    echo "Secret decryption check complete."
}
create_github_repositories() {
    echo "🔨 Creating repositories (always dual for reliability)..."
    for component in ${PTSV_COMPONENTS}; do
        local _v="${component}_repo_name"
        local _component_repo_name="${!_v}"
        _v="${component}_branch"
        local _component_branch="${!_v}"
        _v="${component}_base_repo_name"
        local _component_base_repo_name="${!_v}"
        _v="${component}_base_branch"
        local _component_base_branch="${!_v}"
        local create_repo_output_file
        local create_repo_status
        local create_repo_message

        echo "Creating component repository ${_component_repo_name} branch ${_component_branch} from ${_component_base_repo_name} branch ${_component_base_branch}"
        create_repo_output_file=$(mktemp)
        if ! "${SUITE_DIR}/../scripts/copy-branch-to-repo-git.sh" \
          "${_component_base_repo_name}" "${_component_base_branch}" \
          "${_component_repo_name}" "${_component_branch}" 2>&1 | tee "${create_repo_output_file}"; then
            create_repo_status=${PIPESTATUS[0]}
            create_repo_message=$(sed -n \
                -e 's/^Error message: //p' \
                -e 's/^🔴 error: //p' \
                "${create_repo_output_file}" | tail -1)
            if [ -n "${create_repo_message}" ]; then
                export RUN_TEST_FAILURE_MESSAGE="${create_repo_message}"
            fi
            rm -f "${create_repo_output_file}"
            return "${create_repo_status}"
        fi

        rm -f "${create_repo_output_file}"
    done
}


# Function to set up Kubernetes namespaces
# Relies on global variables: managed_namespace, tenant_namespace
setup_namespaces() {
    echo "Setting up namespaces..."
    set +eo pipefail # Temporarily disable exit on error for checks
    echo "Checking managed namespace: ${managed_namespace}"
    kubectl get ns "${managed_namespace}" > /dev/null 2>&1
    if [ $? -ne 0 ]; then
      log_error "Managed namespace ${managed_namespace} does not exist." 2
    fi

    echo "Checking tenant namespace: ${tenant_namespace}"
    kubectl get ns "${tenant_namespace}" > /dev/null 2>&1
    if [ $? -ne 0 ]; then
      log_error "Tenant namespace ${tenant_namespace} does not exist." 2
    fi
    set -eo pipefail # Re-enable exit on error
    # In-cluster auth has no kubeconfig current-context. Later kubectl calls pass -n.
    if [ -n "${KUBECONFIG:-}" ]; then
      kubectl config set-context --current --namespace="${tenant_namespace}"
      echo "Namespaces setup complete. Current namespace set to ${tenant_namespace}."
    else
      echo "Namespaces setup complete. No KUBECONFIG; kubectl will use -n flags."
    fi
}

# Function to resolve symlinks in a directory for kustomize compatibility
# Kustomize has security restrictions that prevent loading symlinked files
# from outside the kustomization root. This function creates a temporary
# copy with symlinks resolved.
# Arguments:
#   $1: source directory containing potential symlinks
#   $2: destination directory to copy resolved files to
resolve_symlinks_for_kustomize() {
    local src_dir="$1"
    local dest_dir="$2"

    # cp -rL follows symlinks and copies the actual files
    cp -rL "$src_dir" "$dest_dir"
}

# Function to create Kubernetes resources
# Modifies global variable: tmpDir
# Relies on global variables: SUITE_DIR
create_kubernetes_resources() {
    echo "Creating Kubernetes resources..."
    # tmpDir is made global by not declaring it local
    tmpDir=$(mktemp -d)
    echo "Temporary directory for resources: ${tmpDir}"

    # Resolve symlinks in resources directories for kustomize compatibility
    # This allows tests to use symlinks to share resources while maintaining
    # compatibility with kustomize's security restrictions
    echo "Resolving symlinks in resources directories..."
    resolve_symlinks_for_kustomize "${SUITE_DIR}/resources/tenant" "$tmpDir/tenant"
    resolve_symlinks_for_kustomize "${SUITE_DIR}/resources/managed" "$tmpDir/managed"

    # Optional suite hook: adjust the copied tenant kustomization before building
    # (e.g. drop Component files for scenarios not enabled this run). Operates on
    # the tmpDir copy, so the source resources are untouched. No-op if undefined.
    if type filter_tenant_kustomization &>/dev/null; then
        filter_tenant_kustomization "$tmpDir/tenant"
    fi

    # Apply infrastructure secrets first (if they exist) - these persist across test runs
    local managed_infra_secrets_file="$tmpDir/managed/secrets/managed-infra-secrets.yaml"
    if [ -f "${managed_infra_secrets_file}" ]; then
        echo "Applying infrastructure secrets (these persist across test runs)..."
        envsubst < "${managed_infra_secrets_file}" > "$tmpDir/managed-infra-resources.yaml"
        kubectl apply -f "$tmpDir/managed-infra-resources.yaml" -n "${managed_namespace}"
    fi

    echo "Building and applying tenant resources..."
    kustomize build "$tmpDir/tenant" | envsubst > "$tmpDir/tenant-resources.yaml"
    # Omit an unset pipeline override so Build Service selects its default.
    # kubectl 1.27 apply drops all annotations when any value is null.
    yq -i 'del(select(.kind == "Component") |
        .metadata.annotations."build.appstudio.openshift.io/pipeline" |
        select(. == null or . == ""))' "$tmpDir/tenant-resources.yaml"
    local max_retries=5
    local attempt
    for attempt in $(seq 1 "${max_retries}"); do
        if kubectl apply -f "$tmpDir/tenant-resources.yaml" -n "${tenant_namespace}"; then
            break
        fi
        if [ "${attempt}" -eq "${max_retries}" ]; then
            log_error "kubectl apply tenant resources failed after ${max_retries} attempts"
        fi
        echo "Retrying kubectl apply tenant resources (attempt ${attempt}/${max_retries})..."
        sleep "$((1 + RANDOM % 3))"
    done

    echo "Building and applying managed resources..."
    kustomize build "$tmpDir/managed" | envsubst > "$tmpDir/managed-resources.yaml"
    for attempt in $(seq 1 "${max_retries}"); do
        if kubectl apply -f "$tmpDir/managed-resources.yaml" -n "${managed_namespace}"; then
            break
        fi
        if [ "${attempt}" -eq "${max_retries}" ]; then
            log_error "kubectl apply managed resources failed after ${max_retries} attempts"
        fi
        echo "Retrying kubectl apply managed resources (attempt ${attempt}/${max_retries})..."
        sleep "$((1 + RANDOM % 3))"
    done

    echo "Kubernetes resources applied."
}

# Fetch build.appstudio.openshift.io/status from a Component (stdout). Returns 1 if kubectl fails.
# Relies on global variable: tenant_namespace
fetch_component_build_status_annotation() {
    local comp_name="$1"
    local component_json=""
    local kubectl_status=0

    set +e
    component_json=$(kubectl get component/"${comp_name}" -n "${tenant_namespace}" -ojson 2>/dev/null)
    kubectl_status=$?
    set -e

    if [ "${kubectl_status}" -ne 0 ] || [ -z "${component_json}" ]; then
        return 1
    fi

    jq -r --arg k "build.appstudio.openshift.io/status" '.metadata.annotations[$k] // ""' <<< "${component_json}"
}

# Function to wait for component initialization and get PR details
# Modifies global variables: component_pr, pr_number
# Relies on local scope variables: _component_name
# Relies on global variables: tenant_namespace
_wait_for_component_initialization() {
    echo "Waiting for component ${_component_name} in namespace ${tenant_namespace} to be initialized..."

    local max_attempts=60  # 20 minutes with 20-second intervals
    local attempt=1
    local component_annotations=""
    local initialization_success=false

    while [ $attempt -le $max_attempts ]; do
      echo "Initialization check attempt ${attempt}/${max_attempts}..."

      if ! component_annotations=$(fetch_component_build_status_annotation "${_component_name}"); then
        log_warning "Could not reach component ${_component_name} (kubectl get failed); retrying..."
        if [ $attempt -lt $max_attempts ]; then
          echo "Waiting 20 seconds before retry..."
          sleep 20
        fi
        attempt=$((attempt + 1))
        continue
      fi

      if [ -n "${component_annotations}" ]; then
        # component_pr is made global by not declaring it local
        local component_pr=$(jq -r '.pac."merge-url" // ""' <<< "${component_annotations}")

        if [ -n "${component_pr}" ]; then
            echo "✅ Component initialized successfully"
            initialization_success=true
            local _v="${component}_component_pr"
            echo "Setting $_v=$component_pr"
            declare -g "$_v=$component_pr"
            break
        else
            log_warning "Could not get component PR from annotations: ${component_annotations}"
            echo "Waiting 20 seconds before retry..."
            sleep 20
        fi


      else
        log_warning "Component not yet initialized (attempt ${attempt}/${max_attempts})"

        # Wait before retrying (except on the last attempt)
        if [ $attempt -lt $max_attempts ]; then
          echo "Waiting 20 seconds before retry..."
          sleep 20
        fi
      fi

      attempt=$((attempt + 1))
    done

    # Check if initialization ultimately succeeded
    if [ "$initialization_success" = false ]; then
      echo "🔴 error: component ${_component_name} failed to initialize after ${max_attempts} attempts ($(($max_attempts * 10 / 60)) minutes)"
      echo "   - Component may not exist in namespace ${tenant_namespace}"
      echo "   - Component creation may have failed"
      exit 1
    fi

    # pr_number is made global by not declaring it local
    local pr_number=$(cut -f7 -d/ <<< "${component_pr}")
    local _v="${component}_pr_number"
    echo "Setting $_v=$pr_number"
    declare -g "$_v=$pr_number"
    if [ -z "${pr_number}" ]; then
        log_error "Could not extract PR number from ${component_pr}"
    fi
    echo "Found PR: ${component_pr} (Number: ${pr_number})"
}

wait_for_components_initialization() {
    for component in $PTSV_COMPONENTS; do
        local _v="${component}_name"
        local _component_name="${!_v}"
        _wait_for_component_initialization # This sets the global variables :
         # ${component}_component_pr and ${component}_pr_number used for merging the PR
    done
}


# Function to merge the GitHub PR
# Modifies global variable: SHA
# Relies on local scope variables: component, _pr_number, _component_repo_name
# Relies on global scope variables: NO_CVE, GITHUB_TOKEN
_merge_github_pr() {
    echo "Merging PR ${_pr_number} in repo ${_component_repo_name}..."
    local commit_message="This fixes CVE-2024-8260"
    if [ "${NO_CVE}" == "true" ]; then
        echo "(Note: NOT Adding a CVE to the commit message)"
      commit_message="e2e test"
    else
      echo "(Note: Adding CVE-2024-8260 to the commit message)"
    fi
    echo "Commit message: \"${commit_message}\""

    local merge_result
    local attempt=1
    local max_attempts=3
    local success=false

    # Retry loop for PR merge
    while [ $attempt -le $max_attempts ] && [ "$success" = false ]; do
        echo "Merge attempt ${attempt}/${max_attempts}..."

        set +e
        merge_result=$(curl -L \
          -X PUT \
          -H "Accept: application/vnd.github+json" \
          -H "Authorization: Bearer $GITHUB_TOKEN" \
          -H "X-GitHub-Api-Version: 2022-11-28" \
          "https://api.github.com/repos/${_component_repo_name}/pulls/${_pr_number}/merge" \
          -d "{\"commit_title\":\"e2e test\",\"commit_message\":\"${commit_message}\"}" --silent --show-error --fail-with-body)

        if [ $? -eq 0 ]; then
            success=true
            echo "✅ PR merge succeeded on attempt ${attempt}"
        else
            echo "❌ PR merge failed on attempt ${attempt}. Response: ${merge_result}"
            if [ $attempt -lt $max_attempts ]; then
                echo "Waiting 5 seconds before retry..."
                sleep 5
            fi
        fi
        set -e

        attempt=$((attempt + 1))
    done

    # Check if all attempts failed
    if [ "$success" = false ]; then
        log_error "Failed to merge PR after ${max_attempts} attempts. Last response: ${merge_result}"
    fi

    local SHA=$(jq -r '.sha' <<< "${merge_result}")
    local _v="${component}_SHA"
    echo "Setting $_v=$SHA"
    declare -g "$_v=$SHA"

    if [ -z "$SHA" ] || [ "$SHA" == "null" ]; then
        log_error "Could not get SHA from merge result: ${merge_result}"
    fi
    echo "PR merged. Commit SHA: ${SHA}"
}

merge_github_prs() {
    for component in $PTSV_COMPONENTS; do
        local _v="${component}_repo_name"
        local _component_repo_name="${!_v}"
        _v="${component}_branch"
        local _component_branch="${!_v}"
        _v="${component}_base_repo_name"
        local _component_base_repo="${!_v}"
        _v="${component}_base_branch"
        local _component_base_branch="${!_v}"
        _v="${component}_pr_number"
        local _pr_number="${!_v}"

        _merge_github_pr # This sets the global variable SHA used for waiting for the PipelineRun
    done
}


_get_plr()
{
    local component=$1
    local SHA_VAR="${component}_SHA"
    local SHA="${!SHA_VAR}"
    local _component_push_plr_name=$(kubectl get pr -l "pipelinesascode.tekton.dev/sha=$SHA" -n "${tenant_namespace}" --no-headers 2>/dev/null | { grep "Running" || true; } | awk '{print $1}')
    if [ -z "$_component_push_plr_name" ]; then
        return 0
    fi
    echo "$_component_push_plr_name"
}

# Function to wait for a PipelineRun to appear
wait_for_plrs_to_appear() {
    local timeout=300  # 5 minutes timeout
    local start_time=$(date +%s)
    local current_time
    local elapsed_time
    # Only declare appeared_plrs if it doesn't exist (preserve existing entries during retry)
    if [ -z "${appeared_plrs+x}" ]; then
        declare -gA appeared_plrs=()
    fi
    local count=$(echo "$PTSV_COMPONENTS" | wc -w)

    echo -n "Waiting for PipelineRun to appear"
    while [ $(echo ${appeared_plrs[@]} | wc -w) -lt $count ]; do
        current_time=$(date +%s)
        elapsed_time=$((current_time - start_time))

        if [ $elapsed_time -ge $timeout ]; then
            echo
            echo "🔴 Timeout waiting for PipelineRun to appear after ${timeout} seconds"
            exit 1
        fi

        sleep 5
        echo -n "."
        # get only running pipelines
        for component in $PTSV_COMPONENTS; do
            # Only update if we found a PLR and haven't already recorded this component
            if [ -z "${appeared_plrs["$component"]}" ]; then
                local _plr=$(_get_plr "$component")
                appeared_plrs["$component"]="$_plr"
                local _v="${component}_push_plr_name"
                >&2 echo "Setting $_v=$_plr"
                declare -g "$_v=$_plr"
            fi
        done
    done
    echo
    for appeared in "${appeared_plrs[@]}"; do
        echo "✅ Found PipelineRun for component: ${appeared}"
        echo "   PipelineRun URL: $(get_build_pipeline_run_url "${tenant_namespace}" "${application_name}" "${appeared}")"
    done
}

# Function to wait for PipelineRuns to complete
# Relies on global variables: ${component}_push_plr_name, tenant_namespace, PTSV_COMPONENTS, appeared_plrs
wait_for_plrs_to_complete() {
    local timeout=1800  # 30 minutes timeout
    local start_time=$(date +%s)
    local current_time
    local elapsed_time
    declare -A retry_attempted=() # Track retry attempts for each component
    declare -A completed_plrs=() # Track completion status for each component
    local taskStatus="" # taskrun status from last output
    local previousTaskStatus="" # to avoid duplicate output
    local count=$(echo "$PTSV_COMPONENTS" | wc -w)

    for component in $PTSV_COMPONENTS; do
        #local _v="${component}_push_plr_name"
        #local _component_push_plr_name="${!_v}"
        #echo "Waiting for PipelineRun ${_component_push_plr_name} to complete"
        retry_attempted["$component"]="false"
        completed_plrs["$component"]="false"
    done

    while [ ${#completed_plrs[@]} -lt $count ] || [[ " ${completed_plrs[@]} " =~ " false " ]]; do
        current_time=$(date +%s)
        elapsed_time=$((current_time - start_time))

        if [ $elapsed_time -ge $timeout ]; then
            echo
            echo "🔴 Timeout waiting for PipelineRun to complete after ${timeout} seconds"
            exit 1
        fi

        sleep 5

        for component in $PTSV_COMPONENTS; do
            # Skip if already completed
            if [ "${completed_plrs["$component"]}" == "true" ]; then
                continue
            fi
            local _v="${component}_push_plr_name"
            local _component_push_plr_name="${!_v}"
            _v="${component}_repo_name"
            local _component_repo_name="${!_v}"
            _v="${component}_name"
            local _component_name="${!_v}"
            _v="${component}_pr_number"
            local _pr_number="${!_v}"
            echo "Component ${component} waiting for PipelineRun ${_component_push_plr_name} to complete"

            # Check if the pipeline run is completed
            local completed=$(kubectl get pipelinerun "${_component_push_plr_name}" -n "${tenant_namespace}" -o jsonpath='{.status.conditions[?(@.type=="Succeeded")].status}' 2>/dev/null)

            # If completed, check the status
            if [ -n "$completed" ]; then
              taskStatus=$("${SUITE_DIR}/../scripts/print-taskrun-status.sh" "${_component_push_plr_name}" "${tenant_namespace}" compact)
              if [ "${taskStatus}" != "${previousTaskStatus}" ]; then
                echo -e "${taskStatus}"
                previousTaskStatus="${taskStatus}"
              fi
              if [ "$completed" == "True" ]; then
                echo ""
                echo "✅ PipelineRun for component ${_component_name} completed successfully"
                completed_plrs["$component"]="true"
              elif [ "$completed" == "False" ]; then
                echo ""
                echo "❌ PipelineRun for component ${_component_name} failed"
                if [ "${retry_attempted["$component"]}" == "false" ]; then
                    echo "Attempting retry for PR ${_pr_number} in repo ${_component_repo_name}..."
                    kubectl annotate components/${_component_name} build.appstudio.openshift.io/request=trigger-pac-build -n "${tenant_namespace}"
                    appeared_plrs["$component"]="" # Reset to wait for new PLR
                    wait_for_plrs_to_appear
                    retry_attempted["$component"]="true"
                else
                    echo "Retry already attempted. Exiting."
                    exit 1
                fi
              fi
            fi
        done
    done
    for component in $PTSV_COMPONENTS; do
        local _v="${component}_push_plr_name"
        local _component_push_plr_name="${!_v}"
        echo "PipelineRun ${_component_push_plr_name}"
        echo "PipelineRun URL: $(get_build_pipeline_run_url "${tenant_namespace}" "${application_name}" "${_component_push_plr_name}")"
    done
}

# Function to diagnose a failed PipelineRun by printing conditions, TaskRun summaries,
# and logs from failed TaskRuns.
# Arguments:
#   $1: PipelineRun name
#   $2: namespace
diagnose_failed_pipelinerun() {
    local plr_name="$1"
    local namespace="$2"

    echo ""
    echo "=== Diagnosing failed PipelineRun: ${plr_name} ==="

    echo "  PipelineRun conditions:"
    kubectl get pipelinerun "${plr_name}" -n "${namespace}" \
        -o jsonpath='{range .status.conditions[*]}    Type={.type}  Status={.status}  Reason={.reason}{"\n"}    Message={.message}{"\n"}{end}' \
        2>/dev/null || true

    echo ""
    echo "  TaskRun summary:"
    kubectl get taskruns -n "${namespace}" \
        -l "tekton.dev/pipelineRun=${plr_name}" \
        -o custom-columns='TASK:.metadata.labels.tekton\.dev/pipelineTask,STATUS:.status.conditions[0].reason,MESSAGE:.status.conditions[0].message' \
        2>/dev/null || true

    echo ""
    local failed_taskruns
    failed_taskruns=$(kubectl get taskruns -n "${namespace}" \
        -l "tekton.dev/pipelineRun=${plr_name}" \
        -o jsonpath='{.items[?(@.status.conditions[0].status=="False")].metadata.name}' \
        2>/dev/null || true)

    if [ -z "${failed_taskruns}" ]; then
        echo "  No individually failed TaskRuns found. Check PipelineRun conditions above."
        return
    fi

    for tr_name in ${failed_taskruns}; do
        local task_label
        task_label=$(kubectl get taskrun "${tr_name}" -n "${namespace}" \
            -o jsonpath='{.metadata.labels.tekton\.dev/pipelineTask}' 2>/dev/null || echo "unknown")

        echo "  --- Failed task: ${task_label} (TaskRun: ${tr_name}) ---"

        local error_msg
        error_msg=$(kubectl get taskrun "${tr_name}" -n "${namespace}" \
            -o jsonpath='{.status.conditions[0].message}' 2>/dev/null || true)
        echo "  Error: ${error_msg}"

        echo "  Logs (last 50 lines):"
        if command -v tkn &>/dev/null; then
            tkn taskrun logs "${tr_name}" -n "${namespace}" 2>/dev/null | tail -50 | sed 's/^/    /' || true
        else
            local pod_name
            pod_name=$(kubectl get taskrun "${tr_name}" -n "${namespace}" \
                -o jsonpath='{.status.podName}' 2>/dev/null || true)
            if [ -n "${pod_name}" ]; then
                kubectl logs "${pod_name}" -n "${namespace}" --all-containers --tail=50 \
                    2>/dev/null | sed 's/^/    /' || true
            fi
        fi
        echo ""
    done
}

# Function to wait for Releases to complete
# Relies on global variables: tenant_namespace, SUITE_DIR
wait_for_releases() {
    local timeout=300  # 5 minutes timeout
    local start_time=$(date +%s)
    local current_time
    local elapsed_time
    local release_names=""
    local all_release_names=""

    for component in $PTSV_COMPONENTS; do
        local _v="${component}_push_plr_name"
        local _component_push_plr_name="${!_v}"
        local _v_rns="${component}_release_names"
        echo -n "Waiting for Releases associated with PLR ${_component_push_plr_name} in namespace ${tenant_namespace}: "
        while [ -z "${!_v_rns}" ]; do
            current_time=$(date +%s)
            elapsed_time=$((current_time - start_time))

            if [ $elapsed_time -ge $timeout ]; then
                echo
                echo "🔴 Timeout waiting for Release to appear after ${timeout} seconds"
                exit 1
            fi

            sleep 5
            echo -n "."
            declare -g "$_v_rns=$(kubectl get release \
                -l "appstudio.openshift.io/build-pipelinerun=${_component_push_plr_name}"  \
                -n "${tenant_namespace}" -ojson 2>/dev/null | \
                jq -r '.items[].metadata.name // ""' | xargs)"
        done
    done

    echo ""
    echo "✅ Found: $release_names"

    export RELEASE_NAMESPACE=${tenant_namespace}
    export RELEASE_NAMES="$release_names"

    _wait_for_releases_internal
}

# Internal function to wait for releases with interactive retry support
_wait_for_releases_internal() {
    local release_failed=false
    local failed_release=""

    RUNNING_JOBS="\j" # Bash parameter for number of jobs currently running

    export RELEASE_NAMESPACE=${tenant_namespace}
    for component in $PTSV_COMPONENTS; do
        local _v_rns="${component}_release_names"
        release_names="${!_v_rns}"
        for release in ${release_names};
        do
          # Add labels to the release CR for cleanup tracking
          # - originating-tool: identifies which test suite created it (for periodic cleanup)
          # - test-run-uuid: unique ID from test.env (supports concurrent test runs)
          kubectl patch release "${release}" -n "${tenant_namespace}" \
            --type merge \
            -p "{\"metadata\":{\"labels\":{\"originating-tool\":\"${originating_tool}\",\"test-run-uuid\":\"${uuid}\"}}}"

          all_release_names="${all_release_names} ${release}"
          export RELEASE_NAME=${release}
          "${SUITE_DIR}/../scripts/wait-for-release.sh" &
        done
    done

    # Wait for remaining processes to finish, tracking failures
    set +e
    while (( ${RUNNING_JOBS@P} > 0 )); do
        if ! wait -n; then
            release_failed=true
            # Find which release failed by checking status
            for rel in ${RELEASE_NAMES}; do
                local status
                status=$(kubectl get release "${rel}" -n "${RELEASE_NAMESPACE}" \
                    -o jsonpath='{.status.conditions[?(@.type=="Released")].status}' 2>/dev/null || echo "")
                if [ "$status" == "False" ]; then
                    failed_release="${rel}"
                    break
                fi
            done
        fi
    done
    set -e

    export RELEASE_NAMES="$all_release_names"

    if [ "$release_failed" == "true" ]; then
        echo ""
        echo "🔴 Release pipeline failed: ${failed_release:-unknown}"

        if [ "${INTERACTIVE_MODE:-false}" == "true" ]; then
            export RELEASE_NAME="${failed_release:-$(echo $RELEASE_NAMES | awk '{print $1}')}"
            show_release_context "${RELEASE_NAME}" "${RELEASE_NAMESPACE}"

            while true; do
                local prompt_result
                interactive_prompt "${RELEASE_NAME}" "${RELEASE_NAMESPACE}"
                prompt_result=$?

                if [ $prompt_result -eq 0 ]; then
                    # Retry succeeded - update RELEASE_NAMES and re-verify
                    echo "✅ Retry release completed"
                    RELEASE_NAMES="${RETRY_RELEASE_NAME}"
                    return 0
                elif [ $prompt_result -eq 2 ]; then
                    # User chose cleanup
                    return 1
                fi
                # Otherwise user chose quit without cleanup (handled in interactive_prompt)
            done
        else
            return 1
        fi
    fi
}

# Function to clean up old resources based on originating tool label
# Arguments:
#   $1: originating_tool label value
#   $2: age in minutes (optional, defaults to 1440 or 24 hours)
cleanup_old_resources() {
    local originating_tool="$1"
    local age_minutes="${2:-1440}"

    if [ -z "$originating_tool" ]; then
        echo "🔴 Error: originating_tool parameter is required"
        return 1
    fi

    # disable exit on error to allow for cleanup of old resources
    set +e
    # Create temporary file and ensure it's cleaned up on exit
    local temp_dir
    temp_dir=$(mktemp -d)
    local old_resources_file="${temp_dir}/old-resources.txt"
    trap 'rm -rf "${temp_dir}"' RETURN

    echo "🔍 Searching for resources with originating-tool=${originating_tool}"

    local kinds="enterprisecontractpolicy rp rpa rolebinding sa clusterrole secret application component imagerepository release"
    for kind in $kinds; do
        local namespaces="dev-release-team-tenant managed-release-team-tenant"
        for namespace in $namespaces; do
            echo "Checking for old resources of kind: $kind in namespace: $namespace"
            kubectl get "$kind" -n "${namespace}" -l originating-tool="${originating_tool}" -o go-template='{{range .items}}{{.metadata.namespace}}{{"\t"}}{{.metadata.name}}{{"\t"}}{{.metadata.creationTimestamp}}{{"\n"}}{{end}}' | \
            awk -v cutoff_time="$(date -d "${age_minutes} minutes ago" +%s)" -v kind=$kind '
            {
                cmd = "date -d " $3 " +%s"
                cmd | getline created_at
                close(cmd)
                if (created_at < cutoff_time) {
                    print "kubectl delete " kind "/" $2 " -n " $1
                    # Releases can lack cleanup labels if their test exited before discovery.
                    if (kind == "rp") {
                        print "kubectl delete release -n " $1 \
                            " -l release.appstudio.openshift.io/releasePlan=" $2 " --ignore-not-found"
                    }
                }
            }
            ' | tee -a "${old_resources_file}"
        done
    done

    if [ -s "${old_resources_file}" ]; then
        echo "Executing cleanup commands from ${old_resources_file}"
        sh "${old_resources_file}"
    else
        echo "No old resources found to clean up"
    fi
    # re-enable exit on error
    set -e
}

# --- Release / PipelineRun Query Helpers ---
# These helpers are available to all test suites via this shared library.

# Return the short PipelineRun name (no namespace prefix) for the managed
# pipeline associated with a Release CR.
get_pipelinerun_name_from_release() {
    local release_name=$1

    local pipelinerun_full
    pipelinerun_full=$(kubectl get release "${release_name}" -n "${tenant_namespace}" \
        -o jsonpath='{.status.managedProcessing.pipelineRun}')

    if [ -z "${pipelinerun_full}" ]; then
        return 1
    fi

    basename "${pipelinerun_full}"
}

# Return the full Release CR as JSON.
get_release_json() {
    local release_name=$1
    kubectl get release "${release_name}" -n "${tenant_namespace}" -o json
}

# Return 0 (true) if the named task appears in the PipelineRun's skippedTasks
# list, 1 (false) otherwise.
is_task_skipped() {
    local release_name=$1
    local task_name=$2

    local pipelinerun_name
    pipelinerun_name="$(get_pipelinerun_name_from_release "${release_name}")" || return 1

    local skipped_task
    skipped_task="$(kubectl get pipelinerun "${pipelinerun_name}" -n "${managed_namespace}" \
        -o jsonpath="{.status.skippedTasks[?(@.name=='${task_name}')].name}")"

    [[ -n "${skipped_task}" ]]
}

# Return 0 (true) if the named task appears in the PipelineRun's childReferences
# (i.e., it actually executed), 1 (false) otherwise.
did_task_run() {
    local release_name="${1}"
    local task_name="${2}"

    local pipelinerun_name
    pipelinerun_name="$(get_pipelinerun_name_from_release "${release_name}")" || return 1

    local task_ref
    task_ref="$(kubectl get pipelinerun "${pipelinerun_name}" -n "${managed_namespace}" -o json \
        | jq -r --arg task_name "${task_name}" \
            '.status.childReferences[]? | select(.pipelineTaskName == $task_name) | .name // empty')"

    [[ -n "${task_ref}" ]]
}

# Return the value of a named pipeline-level result from the managed PipelineRun
# associated with a Release CR.
get_pipelinerun_result() {
    local release_name=$1
    local result_name=$2

    local pipelinerun_name
    pipelinerun_name=$(get_pipelinerun_name_from_release "${release_name}") || return 1

    kubectl get pipelinerun "${pipelinerun_name}" -n "${managed_namespace}" \
        -o jsonpath="{.status.results[?(@.name=='${result_name}')].value}"
}

# --- SBOM Verification Helpers ---
# These helpers validate Atlas SBOM URLs in Release status.artifacts.sboms

# Verify a single Atlas/Trustify SBOM URL has the required path and a valid UUID.
# The hostname is not fixed: the release may upload to staging Atlas or a
# cluster-configured Trustify endpoint.
# Arguments: $1=url
# Returns: 0 if valid, 1 otherwise
verify_atlas_url() {
    local url="${1}"
    # Ignore query/fragment so /sboms/urn:uuid:<UUID> is only accepted in the path
    local url_path="${url%%#*}"
    url_path="${url_path%%\?*}"
    local host_re='^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$'
    local ipv4_re='^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$'
    local uuid_re='[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    local path_re="^(/[^[:space:]/?#]+)*/sboms/urn:uuid:${uuid_re}$"
    local invalid_url="🔴 Atlas URL '${url}' is not an https URL with a valid host and path /sboms/urn:uuid:<UUID>"

    if [[ ! "${url_path}" =~ ^https://([^/?#]+)(/.*)$ ]]; then
        echo "${invalid_url}"
        return 1
    fi

    local authority="${BASH_REMATCH[1]}"
    local path="${BASH_REMATCH[2]}"
    local host="${authority}"
    local port=""

    # Atlas and Trustify links are https://host[:port]/... with no userinfo
    if [[ "${authority}" == *@* || -z "${authority}" ]]; then
        echo "${invalid_url}"
        return 1
    fi

    if [[ "${authority}" == *:* ]]; then
        host="${authority%%:*}"
        port="${authority#*:}"
        # A second colon is not a numeric port (for example host:80:443)
        if [[ -z "${host}" || -z "${port}" || "${port}" == *:* ]]; then
            echo "${invalid_url}"
            return 1
        fi
        if [[ ! "${port}" =~ ^[0-9]+$ ]] || (( ${#port} > 5 )) || (( 10#${port} < 1 || 10#${port} > 65535 )); then
            echo "🔴 Atlas URL '${url}' has a nonnumeric or out-of-range port"
            return 1
        fi
    fi

    if [[ "${host}" =~ ${ipv4_re} ]]; then
        local octet
        for octet in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
            if (( 10#${octet} > 255 )); then
                echo "${invalid_url}"
                return 1
            fi
        done
    elif [[ ! "${host}" =~ ${host_re} ]]; then
        echo "${invalid_url}"
        return 1
    fi

    if [[ ! "${path}" =~ ${path_re} ]]; then
        echo "${invalid_url}"
        return 1
    fi

    return 0
}

# Verify SBOM structure in Release status.artifacts.sboms
# Arguments:
#   $1: sboms_json - the JSON object from .status.artifacts.sboms
#   $2: expected_product_count - expected number of product SBOMs (default: 1)
#   $3: expected_component_count - expected number of component SBOMs (default: 1)
# Increments global $failures variable on errors
# Sets RUN_TEST_FAILURE_MESSAGE when unset so e2e results capture the SBOM failure
verify_sboms() {
    local sboms_json="${1}"
    local expected_product_count="${2:-1}"
    local expected_component_count="${3:-1}"
    local any_failures=0
    local sbom_failure_messages=()
    local failure_message=""

    # Verify product SBOMs - require array with valid string URLs
    if ! jq -e '.product | type == "array"' <<< "${sboms_json}" >/dev/null 2>&1; then
        failure_message="sboms.product is not an array or is missing"
        echo "🔴 ${failure_message}"
        sbom_failure_messages+=("${failure_message}")
        any_failures=1
    else
        local product_count
        product_count="$(jq -r '.product | length' <<< "${sboms_json}")"

        if [ "${product_count}" -eq "${expected_product_count}" ]; then
            echo "✅️ Found expected number of product SBOMs: ${product_count}"
            local idx
            for ((idx=0; idx<product_count; idx++)); do
                local atlas_url
                atlas_url="$(jq -r --argjson i "${idx}" '.product[$i] // empty' <<< "${sboms_json}")"
                if [ -z "${atlas_url}" ] || [ "${atlas_url}" = "null" ]; then
                    failure_message="Product SBOM entry ${idx} is null or empty"
                    echo "🔴 ${failure_message}"
                    sbom_failure_messages+=("${failure_message}")
                    any_failures=1
                elif verify_atlas_url "${atlas_url}"; then
                    echo "✅️ Valid product SBOM Atlas URL: ${atlas_url}"
                else
                    failure_message="Invalid product SBOM Atlas URL: ${atlas_url}"
                    sbom_failure_messages+=("${failure_message}")
                    any_failures=1
                fi
            done
        else
            failure_message="Incorrect number of product SBOMs. Expected ${expected_product_count}, found: ${product_count}"
            echo "🔴 ${failure_message}"
            sbom_failure_messages+=("${failure_message}")
            any_failures=1
        fi
    fi

    # Verify component SBOMs - require array with valid string URLs
    if ! jq -e '.component | type == "array"' <<< "${sboms_json}" >/dev/null 2>&1; then
        failure_message="sboms.component is not an array or is missing"
        echo "🔴 ${failure_message}"
        sbom_failure_messages+=("${failure_message}")
        any_failures=1
    else
        local component_count
        component_count="$(jq -r '.component | length' <<< "${sboms_json}")"

        if [ "${component_count}" -eq "${expected_component_count}" ]; then
            echo "✅️ Found expected number of component SBOMs: ${component_count}"
            local idx
            for ((idx=0; idx<component_count; idx++)); do
                local atlas_url
                atlas_url="$(jq -r --argjson i "${idx}" '.component[$i] // empty' <<< "${sboms_json}")"
                if [ -z "${atlas_url}" ] || [ "${atlas_url}" = "null" ]; then
                    failure_message="Component SBOM entry ${idx} is null or empty"
                    echo "🔴 ${failure_message}"
                    sbom_failure_messages+=("${failure_message}")
                    any_failures=1
                elif verify_atlas_url "${atlas_url}"; then
                    echo "✅️ Valid component SBOM Atlas URL: ${atlas_url}"
                else
                    failure_message="Invalid component SBOM Atlas URL: ${atlas_url}"
                    sbom_failure_messages+=("${failure_message}")
                    any_failures=1
                fi
            done
        else
            failure_message="Incorrect number of component SBOMs. Expected ${expected_component_count}, found: ${component_count}"
            echo "🔴 ${failure_message}"
            sbom_failure_messages+=("${failure_message}")
            any_failures=1
        fi
    fi

    if [ "${any_failures}" -eq 1 ]; then
        if [ -z "${RUN_TEST_FAILURE_MESSAGE:-}" ] && [ "${#sbom_failure_messages[@]}" -gt 0 ]; then
            RUN_TEST_FAILURE_MESSAGE=$(printf '%s; ' "${sbom_failure_messages[@]}")
            RUN_TEST_FAILURE_MESSAGE=${RUN_TEST_FAILURE_MESSAGE%; }
        fi
        failures=$((failures+1))
    fi
}

# Function to verify Release contents
verify_release_contents() {
    echo "📝 Note: Test Suite may implement ${FUNCNAME[0]}" \
     "to verify Release contents in their test.sh file"
}

# Function to patch the component source BEFORE Component creation
patch_component_source() {
    echo "📝 Note: Test Suite may implement ${FUNCNAME[0]}" \
     "to patch the component source BEFORE Component creation in their test.sh file"
}

patch_components_source() {
    for component in $PTSV_COMPONENTS; do
        local _v="${component}_name"
        local component_name="${!_v}"
        _v="${component}_repo_name"
        local component_repo_name="${!_v}"
        _v="${component}_pr_number"
        local pr_number="${!_v}"

        echo "Patching component source:"
        echo "  Component: ${component_name}"
        echo "  Repository: ${component_repo_name}"

        patch_component_source
    done
}

# Function to patch the component source BEFORE MERGE
patch_component_source_before_merge() {
    echo "📝 Note: Test Suite may implement ${FUNCNAME[0]}" \
     "to patch the component source BEFORE MERGE in their test.sh file"
}

patch_components_source_before_merge() {
    for component in $PTSV_COMPONENTS; do
        local _v="${component}_name"
        local component_name="${!_v}"
        _v="${component}_repo_name"
        local component_repo_name="${!_v}"
        _v="${component}_pr_number"
        local pr_number="${!_v}"
        echo "Patching component source BEFORE MERGE:"
        echo "  Component: ${component_name}"
        echo "  Repository: ${component_repo_name}"
        echo "  PR Number: ${pr_number}"

        patch_component_source_before_merge
    done
}

# Simple snapshot discovery (no race conditions in controlled test environment)
wait_for_single_component_snapshot() {
    # replace global with local values
    [ -n "$1" ] && application_name=$1

    echo "📸 Looking for single-component snapshot..." >&2
    echo "🔍 DEBUG: Search context - namespace: ${tenant_namespace}, application: ${application_name}" >&2

    local snapshot_name
    snapshot_name=$(kubectl get snapshots -n "$tenant_namespace" \
        -l "appstudio.openshift.io/application=${application_name}" \
        --sort-by=.metadata.creationTimestamp \
        -o json 2>/dev/null | jq -r '.items[] | select(.spec.components | length == 1) | .metadata.name' | tail -1)

    if [ -n "$snapshot_name" ]; then
        echo "🔍 DEBUG: Found single-component snapshot: $snapshot_name" >&2
    else
        echo "🔍 DEBUG: No single-component snapshot found" >&2

        # Show what snapshots are available for debugging
        local all_snapshots
        all_snapshots=$(kubectl get snapshots -n "$tenant_namespace" \
            -l "appstudio.openshift.io/application=${application_name}" \
            --sort-by=.metadata.creationTimestamp \
            -o json 2>/dev/null)

        if [ -n "$all_snapshots" ]; then
            echo "🔍 DEBUG: Available snapshots:" >&2
            echo "$all_snapshots" | jq -r '.items[] | "  - Name: \(.metadata.name), Created: \(.metadata.creationTimestamp), Components: \(.spec.components | length) (\(.spec.components | map(.name // "unknown") | join(", ")))"' >&2
        fi
    fi

    echo "$snapshot_name"
}

# --- Interactive Mode Functions ---
# These functions support iterative development by pausing on failure
# and allowing retries with the same snapshot.

# Get Konflux UI URL for pipelineruns
# Arguments: $1=namespace, $2=pipelinerun_name
get_pipelinerun_console_url() {
    local namespace="$1"
    local pipelinerun_name="$2"
    local default_application_name="${application_name:-}"
    local application_name

    # Get application name from pipelinerun labels
    application_name=$(kubectl get pipelinerun/"${pipelinerun_name}" -n "${namespace}" \
        -ojsonpath='{.metadata.labels.appstudio\.openshift\.io/application}' 2>/dev/null || true)

    if [ -n "${application_name}" ]; then
        get_build_pipeline_run_url "${namespace}" "${application_name}" "${pipelinerun_name}"
    elif [ -n "${default_application_name}" ]; then
        get_build_pipeline_run_url "${namespace}" "${default_application_name}" "${pipelinerun_name}"
    else
        echo "N/A (no application label found)"
    fi
}

# Show context information for debugging
# Arguments: $1=release_name, $2=release_namespace
show_release_context() {
    local release_name="${1:-$RELEASE_NAME}"
    local release_namespace="${2:-$RELEASE_NAMESPACE}"

    echo ""
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "📋 Release Context"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

    if [ -z "$release_name" ] || [ -z "$release_namespace" ]; then
        echo "  ⚠️  Release name or namespace not available"
        echo ""
        return
    fi

    local release_json
    release_json=$(kubectl get release/"${release_name}" -n "${release_namespace}" -ojson 2>/dev/null || echo "{}")

    local snapshot_name release_plan_name managed_plr author
    snapshot_name=$(jq -r '.spec.snapshot // "N/A"' <<< "$release_json")
    release_plan_name=$(jq -r '.spec.releasePlan // "N/A"' <<< "$release_json")
    managed_plr=$(jq -r '.status.managedProcessing.pipelineRun // "N/A"' <<< "$release_json")
    author=$(jq -r '.metadata.labels["release.appstudio.openshift.io/author"] // .status.attribution.author // "N/A"' <<< "$release_json")

    echo "  Release:        ${release_namespace}/${release_name}"
    echo "  Snapshot:       ${snapshot_name}"
    echo "  ReleasePlan:    ${release_plan_name}"
    echo "  Author:         ${author}"
    echo ""

    if [ "$managed_plr" != "N/A" ] && [ "$managed_plr" != "null" ]; then
        local managed_plr_name managed_plr_ns
        managed_plr_name=$(basename "$managed_plr")
        managed_plr_ns=$(echo "$managed_plr" | cut -d'/' -f1)
        echo "  Managed PLR:    ${managed_plr_name}"
        echo "  PLR URL:        $(get_pipelinerun_console_url "${managed_plr_ns}" "${managed_plr_name}")"
    fi

    echo ""
    echo "  Tenant NS:      ${tenant_namespace:-N/A}"
    echo "  Managed NS:     ${managed_namespace:-N/A}"
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo ""
}

# Create a new Release with the same snapshot
# Arguments: $1=original_release_name, $2=release_namespace
# Returns: new release name via RETRY_RELEASE_NAME global variable
retry_release() {
    local original_release_name="${1:-$RELEASE_NAME}"
    local release_namespace="${2:-$RELEASE_NAMESPACE}"

    if [ -z "$original_release_name" ] || [ -z "$release_namespace" ]; then
        echo "🔴 Cannot retry: release name or namespace not set"
        return 1
    fi

    local release_json
    release_json=$(kubectl get release/"${original_release_name}" -n "${release_namespace}" -ojson 2>/dev/null)

    if [ -z "$release_json" ]; then
        echo "🔴 Cannot retry: could not fetch original release ${original_release_name}"
        return 1
    fi

    local snapshot_name release_plan_name author
    snapshot_name=$(jq -r '.spec.snapshot // ""' <<< "$release_json")
    release_plan_name=$(jq -r '.spec.releasePlan // ""' <<< "$release_json")
    author=$(jq -r '.metadata.labels["release.appstudio.openshift.io/author"] // .status.attribution.author // ""' <<< "$release_json")

    if [ -z "$snapshot_name" ] || [ -z "$release_plan_name" ]; then
        echo "🔴 Cannot retry: missing snapshot or releasePlan in original release"
        return 1
    fi

    # Generate unique retry name
    local retry_suffix retry_name
    retry_suffix=$(date +%s%N | sha256sum | head -c 8)
    retry_name="retry-${retry_suffix}"

    echo "🔄 Creating retry release: ${retry_name}"
    echo "   Snapshot:    ${snapshot_name}"
    echo "   ReleasePlan: ${release_plan_name}"

    # Delete if exists (from previous retry attempt)
    kubectl delete release "${retry_name}" -n "${release_namespace}" --ignore-not-found >/dev/null 2>&1 || true

    local retry_yaml
    retry_yaml="$(cat <<EOF
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: ${retry_name}
  namespace: ${release_namespace}
  labels:
    release.appstudio.openshift.io/automated: "false"
    release.appstudio.openshift.io/author: "${author}"
    originating-tool: "${originating_tool}"
    test-run-uuid: "${uuid}"
spec:
  releasePlan: ${release_plan_name}
  snapshot: ${snapshot_name}
EOF
)"

    echo "${retry_yaml}" | kubectl create -f - >/dev/null

    if [ $? -ne 0 ]; then
        echo "🔴 Failed to create retry release"
        return 1
    fi

    echo "✅ Retry release created: ${retry_name}"

    # Export for use by caller
    export RETRY_RELEASE_NAME="${retry_name}"

    # Wait for the release
    echo ""
    echo "⏳ Waiting for retry release to complete..."
    RELEASE_NAME="${retry_name}" RELEASE_NAMESPACE="${release_namespace}" \
        "${SUITE_DIR}/../scripts/wait-for-release.sh"

    return $?
}

# Interactive prompt for failure handling
# Arguments: $1=release_name, $2=release_namespace
# Returns: 0 if retry succeeded, 1 otherwise
interactive_prompt() {
    local release_name="${1:-$RELEASE_NAME}"
    local release_namespace="${2:-$RELEASE_NAMESPACE}"

    while true; do
        echo ""
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo "🛑 Interactive Mode - Test paused"
        echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
        echo ""
        echo "  [r] Retry    - Create new Release with same snapshot"
        echo "  [i] Info     - Show release context again"
        echo "  [s] Shell    - Drop into bash shell (exit to return)"
        echo "  [c] Cleanup  - Run cleanup and exit"
        echo "  [q] Quit     - Exit without cleanup (keep resources)"
        echo ""
        read -r -p "Select option: " choice

        case "${choice}" in
            r|R)
                echo ""
                if retry_release "${release_name}" "${release_namespace}"; then
                    echo ""
                    echo "✅ Retry release completed successfully!"
                    # Update RELEASE_NAME for verification
                    export RELEASE_NAME="${RETRY_RELEASE_NAME}"
                    return 0
                else
                    echo ""
                    echo "🔴 Retry release failed"
                    show_release_context "${RETRY_RELEASE_NAME:-$release_name}" "${release_namespace}"
                fi
                ;;
            i|I)
                show_release_context "${release_name}" "${release_namespace}"
                ;;
            s|S)
                echo ""
                echo "Dropping into shell. Type 'exit' to return to menu."
                echo "Useful variables: RELEASE_NAME, RELEASE_NAMESPACE, tenant_namespace, managed_namespace"
                echo ""
                bash --norc -i
                ;;
            c|C)
                echo ""
                echo "Running cleanup..."
                return 2  # Signal to run cleanup
                ;;
            q|Q)
                echo ""
                echo "Exiting without cleanup. Resources preserved for debugging."
                echo ""
                echo "To manually cleanup later:"
                echo "  kubectl delete release -l test-run-uuid=${uuid:-unknown} -n ${release_namespace}"
                export CLEANUP="false"
                exit 0
                ;;
            *)
                echo "Invalid option. Please choose r, i, s, c, or q."
                ;;
        esac
    done
}

# Handle test failure with optional interactive mode
# Arguments: $1=failure_message, $2=release_name (optional), $3=release_namespace (optional)
# Environment: INTERACTIVE_MODE=true to enable interactive prompts
handle_test_failure() {
    local failure_message="$1"
    local release_name="${2:-$RELEASE_NAME}"
    local release_namespace="${3:-$RELEASE_NAMESPACE}"

    echo ""
    echo "🔴 ${failure_message}"

    if [ "${INTERACTIVE_MODE:-false}" == "true" ]; then
        show_release_context "${release_name}" "${release_namespace}"

        local prompt_result
        interactive_prompt "${release_name}" "${release_namespace}"
        prompt_result=$?

        if [ $prompt_result -eq 0 ]; then
            # Retry succeeded, caller should re-run verification
            return 0
        elif [ $prompt_result -eq 2 ]; then
            # User requested cleanup
            return 1
        fi
    fi

    return 1
}

wait_for_components_snapshot() {
    local application_name="${1:-${application_name}}"
    local expected_count="${2:-2}"

    echo "📸 Looking for a push triggered snapshot with at least ${expected_count} component(s)..." >&2
    echo "🔍 DEBUG: Search context - namespace: ${tenant_namespace}, application: ${application_name}" >&2

    local max_attempts=24
    local attempt=1
    local snapshot_name=""

    while [ $attempt -le $max_attempts ] && [ -z "$snapshot_name" ]; do
        echo "🔍 DEBUG: Snapshot search attempt ${attempt}/${max_attempts}" >&2

        local all_snapshots=""
        if ! all_snapshots=$(kubectl get snapshots -n "$tenant_namespace" \
            -l "appstudio.openshift.io/application=${application_name}, pac.test.appstudio.openshift.io/event-type=push" \
            --sort-by=.metadata.creationTimestamp \
            -o json 2>/dev/null) || [ -z "$all_snapshots" ]; then
            echo "🔍 DEBUG: Failed to retrieve snapshots or no snapshots found" >&2
            if [ $attempt -lt $max_attempts ]; then
                echo "🔍 DEBUG: Waiting 30 seconds before retry..." >&2
                sleep 30
            fi
            attempt=$((attempt + 1))
            continue
        fi

        echo "🔍 DEBUG: Available snapshots:" >&2
        echo "$all_snapshots" | jq -r \
            '.items[] | "  - \(.metadata.name): \(.spec.components | length) components (\(.spec.components | map(.name // "unknown") | join(", ")))"' >&2

        snapshot_name=$(echo "$all_snapshots" | jq -r --argjson expected "${expected_count}" \
            '.items[] | select((.spec.components | length) >= $expected) | .metadata.name' | tail -1)

        if [ -n "$snapshot_name" ]; then
            echo "🔍 DEBUG: Found matching snapshot: $snapshot_name" >&2
            local snapshot_details
            snapshot_details=$(echo "$all_snapshots" | jq -r --arg name "$snapshot_name" '.items[] | select(.metadata.name == $name)')
            echo "$snapshot_details" | jq -r '"  - Created: \(.metadata.creationTimestamp)"' >&2
            echo "$snapshot_details" | jq -r '"  - Components: \(.spec.components | map(.name) | join(", "))"' >&2
            break
        else
            echo "🔍 DEBUG: No matching push triggered snapshot found yet (need >= ${expected_count} component(s))" >&2
            if [ $attempt -lt $max_attempts ]; then
                echo "🔍 DEBUG: Waiting 30 seconds before retry..." >&2
                sleep 30
            fi
        fi

        attempt=$((attempt + 1))
    done

    if [ -z "$snapshot_name" ]; then
        echo "🔴 DEBUG: Failed to find a matching snapshot after ${max_attempts} attempts (~$(( max_attempts * 30 / 60 )) minutes)" >&2
        echo "🔴 DEBUG: This may indicate:" >&2
        echo "    - The expected snapshot is not being created" >&2
        echo "    - Snapshot creation is slower than expected" >&2
        echo "    - Component builds may have failed or not completed properly" >&2
    fi

    echo "$snapshot_name"
}

# Validate URL, shasum, and arches on each image entry in release status JSON.
# Arguments: $1=release JSON, $2=optional context label for messages
# Returns 0 when all image entries are valid (or there are no images), 1 otherwise.
# Uses PTSV_EXPECTED_ARCHES (defaults to amd64).
validate_release_image_artifact_fields() {
    local release_json="${1}"
    local context_label="${2:-Release}"
    local image_count failure_count=0 i
    local expected_arches="${PTSV_EXPECTED_ARCHES:-amd64}"

    image_count="$(jq -r '(.status.artifacts.images // []) | length' <<< "${release_json}")"
    if [ "${image_count}" -eq 0 ]; then
        return 0
    fi

    echo "Validating ${image_count} image artifact(s) for ${context_label}..."
    for ((i = 0; i < image_count; i++)); do
        local image_url image_shasum str_image_arches
        image_url="$(jq -r --argjson idx "${i}" '.status.artifacts.images[$idx]?.urls[0] // ""' <<< "${release_json}")"
        image_shasum="$(jq -r --argjson idx "${i}" '.status.artifacts.images[$idx]?.shasum // ""' <<< "${release_json}")"
        str_image_arches="$(jq -r --argjson idx "${i}" \
            '[.status.artifacts.images[$idx].arches[]?] | sort | unique | join(" ")' <<< "${release_json}")"

        if [ -z "${image_url}" ]; then
            echo "🔴 ${context_label} image[${i}]: image_url was empty"
            failure_count=$((failure_count + 1))
        fi
        if [ -z "${image_shasum}" ]; then
            echo "🔴 ${context_label} image[${i}]: image_shasum was empty"
            failure_count=$((failure_count + 1))
        fi
        if [ "${str_image_arches}" != "${expected_arches}" ]; then
            echo "🔴 ${context_label} image[${i}]: expected arches '${expected_arches}', found '${str_image_arches}'"
            failure_count=$((failure_count + 1))
        fi
    done

    if [ "${failure_count}" -eq 0 ]; then
        echo "✅ ${context_label}: all image artifacts have valid URL, shasum, and arches"
    fi
    return $((failure_count > 0 ? 1 : 0))
}

check_container_images() {
    local expected_count image_count

    image_count=$(jq -r '.status.artifacts.images | length' <<< "${release_json}")
    expected_count=$(echo "${PTSV_COMPONENTS}" | wc -w)

    echo "Checking image count (expected ${expected_count} components)..."
    if [ "${image_count}" -ge "${expected_count}" ]; then
        echo "✅️ Found ${image_count} image entries (expected at least ${expected_count})"
    else
        echo "🔴 Found only ${image_count} image entries, expected at least ${expected_count}"
        failures=$((failures+1))
    fi

    if ! validate_release_image_artifact_fields "${release_json}" "Release"; then
        failures=$((failures + 1))
    fi

    echo "Verifying each image artifact (pullability and signatures)..."

    local rpa_json
    rpa_json=$(kubectl get releaseplanadmission "${release_plan_admission_name}" \
        -n "${managed_namespace}" -o json)
    local cosign_secret_name
    cosign_secret_name=$(jq -r '.spec.data.sign.cosignSecretName // ""' <<< "${rpa_json}")

    local rekor_url rekor_public_key_file public_key_file
    if [ -n "${cosign_secret_name}" ] && [ "${cosign_secret_name}" != "null" ]; then
        echo "Fetching cosign secret for signature verification..."
        local sign_secret_json
        sign_secret_json=$(kubectl get secret "${cosign_secret_name}" -n "${managed_namespace}" -o json)

        rekor_url=$(jq -r '.data.REKOR_URL' <<< "${sign_secret_json}" | base64 -d)

        rekor_public_key_file=$(mktemp)
        jq -r '.data.REKOR_PUBLIC_KEY' <<< "${sign_secret_json}" | base64 -d > "${rekor_public_key_file}"

        public_key_file=$(mktemp)
        jq -r '.data.PUBLIC_KEY' <<< "${sign_secret_json}" | base64 -d > "${public_key_file}"

        trap 'rm -f "${rekor_public_key_file}" "${public_key_file}"' RETURN
    else
        echo "No cosign secret configured, skipping signature verification"
    fi

    for ((i = 0; i < image_count; i++)); do
        local failures=0
        local image_url image_shasum
        image_url="$(jq -r --argjson idx "${i}" '.status.artifacts.images[$idx]?.urls[0] // ""' <<< "${release_json}")"
        image_shasum="$(jq -r --argjson idx "${i}" '.status.artifacts.images[$idx]?.shasum // ""' <<< "${release_json}")"

        if [ -z "${image_url}" ] || [ -z "${image_shasum}" ]; then
            echo "Skipping skopeo/cosign checks for image[${i}] (missing URL or shasum)"
            continue
        fi

        # Use digest instead of tag, tag can be overwritten by concurrent tests
        local image_pullspec="${image_url%:*}@${image_shasum}"

        echo "Verifying multi-arch image pullability with skopeo (${image_pullspec})..."
        AUTH_FILE="$(mktemp -d)/config.json"
        yq '. | select(.metadata.name | contains("push-")) | .data.".dockerconfigjson"' \
            "${SUITE_DIR}/resources/managed/secrets/managed-secrets.yaml" | base64 -d > "${AUTH_FILE}"

        for arch in $PTSV_EXPECTED_ARCHES; do
            if skopeo inspect --authfile "${AUTH_FILE}" --override-arch "${arch}" --tls-verify=true --retry-times 3 \
                    --no-tags \
                    "docker://${image_pullspec}" > /dev/null 2>&1; then
                echo "✅️ skopeo inspect --override-arch ${arch} succeeded for ${image_pullspec}"
            else
                echo "🔴 skopeo inspect --override-arch ${arch} failed for ${image_pullspec}"
                failures=$((failures+1))
            fi
        done

        if [ -n "${cosign_secret_name}" ] && [ "${cosign_secret_name}" != "null" ]; then
            echo "Signatures verification for ${image_pullspec}..."

            # Save tracing state and disable it to prevent password leaking
            case $- in
                *x*) xtrace_active=1; set +x ;;
                *) xtrace_active=0 ;;
            esac

            local registry_username registry_password auth_token auth_decoded
            registry_username=$(jq -r '.auths | to_entries[0].value.username // ""' "${AUTH_FILE}")
            registry_password=$(jq -r '.auths | to_entries[0].value.password // ""' "${AUTH_FILE}")

            if [ -z "${registry_username}" ] || [ "${registry_username}" = "null" ]; then
                auth_token=$(jq -r '.auths | to_entries[0].value.auth // ""' "${AUTH_FILE}")
                if [ -n "${auth_token}" ] && [ "${auth_token}" != "null" ]; then
                    auth_decoded=$(echo "${auth_token}" | base64 -d)
                    registry_username="${auth_decoded%%:*}"
                    registry_password="${auth_decoded#*:}"
                fi
            fi

            local cosign_verify_opts=()
            if [ -n "${registry_username}" ] && [ "${registry_username}" != "null" ]; then
                cosign_verify_opts+=(--registry-username "${registry_username}")
            fi
            if [ -n "${registry_password}" ] && [ "${registry_password}" != "null" ]; then
                cosign_verify_opts+=(--registry-password "${registry_password}")
            fi

            if SIGSTORE_REKOR_PUBLIC_KEY="${rekor_public_key_file}" cosign verify \
                    --key "${public_key_file}" --rekor-url "${rekor_url}" \
                    "${cosign_verify_opts[@]}" "${image_pullspec}"; then
                # Restore tracing state
                if [ "${xtrace_active}" -eq 1 ]; then set -x; fi
                echo "✅️ cosign verify succeeded for ${image_pullspec}"
            else
                # Restore tracing state
                if [ "${xtrace_active}" -eq 1 ]; then set -x; fi
                echo "🔴 cosign verify failed for ${image_pullspec}"
                failures=$((failures+1))
            fi
        fi

        if [ "${failures}" -gt 0 ]; then
          echo "🔴 Test has FAILED with ${failures} failure(s)!"
          failed_releases="${RELEASE_NAME} ${failed_releases}"
        else
          echo "✅️ All release checks passed. Success!"
        fi

    done
    if [ -f "${AUTH_FILE}" ]; then
	    rm -rf "$(dirname ${AUTH_FILE})"
    fi
}
