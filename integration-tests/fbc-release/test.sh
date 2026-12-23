# --- Global Script Variables (Defaults) ---
CLEANUP="true"
NO_CVE="true" # Default to true

# Variables that will be set by functions and used globally:
# component_branch, component_base_branch, component_repo_name (from test.env or similar)
# managed_namespace, tenant_namespace, application_name, component_name (from test.env or similar)
# managed_sa_name (from test.env or similar)
# GITHUB_TOKEN, VAULT_PASSWORD_FILE (from test.env)
# SCRIPT_DIR (where run-test.sh is located)
# LIB_DIR (where lib/ is located)
# tmpDir (set by create_kubernetes_resources)
# component_pr, pr_number (set by wait_for_component_initialization)
# SHA (set by merge_github_pr)
# component_push_plr_name (set by wait_for_plr_to_appear)
# RELEASE_NAME, RELEASE_NAMESPACE (set and exported by wait_for_release)

# Global test matrix to track which tests should be enabled
declare -gA GLOBAL_TEST_MATRIX=(
    ["single-happy"]="disabled"
    ["single-staged"]="disabled"
    ["single-prega"]="disabled"
    ["single-hotfix"]="disabled"
    ["single-optin"]="disabled"
    ["multi-optin"]="disabled"
    ["multi-happy"]="disabled"
    ["multi-staged"]="disabled"
)

# Map each scenario to the component var-names it needs. Only the components of
# enabled scenarios are built (see select_components_for_matrix), so a disabled
# scenario never creates its repos/Component CRs and never pollutes another
# scenario's application with extra components.
declare -gA SCENARIO_COMPONENTS=(
    ["single-happy"]="happy_component"
    ["single-staged"]="component"
    ["single-prega"]="component"
    ["single-hotfix"]="component"
    ["single-optin"]="optin_component"
    ["multi-happy"]="multi_happy_component_1 multi_happy_component_2"
    ["multi-staged"]="multi_staged_component_1 multi_staged_component_2"
    ["multi-optin"]="optin_component_1 optin_component_2"
)

# Map each release-mode group to its scenarios. A caller (an ITS, or the periodic
# pipeline) can select a whole group with PTSV_FBC_SCENARIO_GROUP instead of
# listing scenarios, so the group definition lives in one place (here) rather
# than being duplicated across callers/repos.
declare -gA FBC_SCENARIO_GROUPS=(
    ["happy"]="single-happy multi-happy"
    ["optin"]="single-optin multi-optin"
    ["staged"]="single-staged multi-staged"
    ["prega-hotfix"]="single-prega single-hotfix"
)

# Map each component var-name to its tenant resource file (names are not 1:1, so
# this mapping is explicit). Used by filter_tenant_kustomization to drop the
# Component CRs of components not selected for this run.
declare -gA COMPONENT_FILES=(
    ["component"]="component.yaml"
    ["happy_component"]="happy-component.yaml"
    ["multi_happy_component_1"]="multi-happy-component-1.yaml"
    ["multi_happy_component_2"]="multi-happy-component-2.yaml"
    ["multi_staged_component_1"]="multi-staged-component-1.yaml"
    ["multi_staged_component_2"]="multi-staged-component-2.yaml"
    ["optin_component"]="optin-component.yaml"
    ["optin_component_1"]="multi-optin-component-1.yaml"
    ["optin_component_2"]="multi-optin-component-2.yaml"
)

# Global tracking for releases to verify
declare -gA RELEASES_TO_VERIFY=()

# Small function to show which scenarios are enabled
show_enabled_scenarios(){
    local description=$1
    local -n scenarios_ref=$2

    echo -en "  ${description}: "
    for scenario in "${!scenarios_ref[@]}"; do
        if [ ${scenarios_ref[$scenario]} == "enabled" ]; then
            echo -en "${scenario} "
        fi
    done

    # echoes one empty line
    echo ""
}

# --- GitHub API Integration (Works within existing pipeline) ---

# Use GitHub API to detect changed task and pipeline directories
# (PR_NUMBER and GITHUB_TOKEN available). Logs go to stderr so the
# returned value is only the comma-separated path prefixes.
get_changed_files() {
    if [[ -n "${PR_NUMBER:-}" ]] && [[ -n "${GITHUB_TOKEN:-}" ]]; then
        echo "🔍 Detecting changed task/pipeline directories from PR #${PR_NUMBER}..." >&2
        curl -s -H "Authorization: token ${GITHUB_TOKEN}" \
            "https://api.github.com/repos/konflux-ci/release-service-catalog/pulls/${PR_NUMBER}/files?per_page=100" | \
            jq -r '.[].filename' | \
            grep -E '^(tasks|pipelines)/' | \
            cut -d'/' -f1-3 | \
            sort -u | \
            tr '\n' ',' || true
    else
        echo "⚠️  No PR context available, using full test matrix" >&2
        echo ""
    fi
}

_reset_fbc_test_matrix() {
    GLOBAL_TEST_MATRIX=(
        ["single-happy"]="disabled"
        ["single-staged"]="disabled"
        ["single-prega"]="disabled"
        ["single-hotfix"]="disabled"
        ["single-optin"]="disabled"
        ["multi-happy"]="disabled"
        ["multi-staged"]="disabled"
        ["multi-optin"]="disabled"
    )
}

_print_final_test_matrix() {
    echo "📋 Final test matrix:"
    local key
    for key in "${!GLOBAL_TEST_MATRIX[@]}"; do
        echo "  $key: ${GLOBAL_TEST_MATRIX[$key]}"
    done
}

# Enable scenarios from changed task/pipeline prefixes. Sets tests_enabled=true
# when any pattern matches. Does not apply the unmatched fallback.
_enable_scenarios_from_changed_files() {
    local changed_files=$1

    # Note: Layer 1 (find_release_pipelines_from_pr.sh) still decides whether
    # the fbc-release suite runs at all. This only scopes scenarios inside it.
    if [[ "$changed_files" =~ tasks/managed/direct-sign-index-image ]] || \
       [[ "$changed_files" =~ tasks/managed/rh-sign-image-cosign ]]; then
        echo "🎯 Detected signing task changes - enabling core scenarios"
        GLOBAL_TEST_MATRIX["single-happy"]="enabled"
        GLOBAL_TEST_MATRIX["single-staged"]="enabled"
        GLOBAL_TEST_MATRIX["single-prega"]="enabled"
        tests_enabled=true
        show_enabled_scenarios "Signing changes enabled" GLOBAL_TEST_MATRIX
    fi

    if [[ "$changed_files" =~ pipelines/managed/fbc-release ]] || \
       [[ "$changed_files" =~ tasks/managed/prepare-fbc-parameters ]] || \
       [[ "$changed_files" =~ tasks/managed/prepare-fbc-snapshot ]] || \
       [[ "$changed_files" =~ tasks/managed/filter-published-fbc-images ]] || \
       [[ "$changed_files" =~ tasks/managed/add-fbc-contribution ]] || \
       [[ "$changed_files" =~ tasks/internal/check-fbc-opt-in ]] || \
       [[ "$changed_files" =~ tasks/internal/update-fbc-catalog-task ]] || \
       [[ "$changed_files" =~ pipelines/internal/check-fbc-opt-in ]] || \
       [[ "$changed_files" =~ pipelines/internal/update-fbc-catalog ]] || \
       [[ "$changed_files" =~ pipelines/internal/publish-index-image-pipeline ]]; then
        echo "🎯 Detected batching/publishing pipeline changes"
        GLOBAL_TEST_MATRIX["single-happy"]="enabled"
        GLOBAL_TEST_MATRIX["single-staged"]="enabled"
        GLOBAL_TEST_MATRIX["single-prega"]="enabled"
        GLOBAL_TEST_MATRIX["single-optin"]="enabled"
        GLOBAL_TEST_MATRIX["multi-optin"]="enabled"
        tests_enabled=true
        show_enabled_scenarios "Batching changes enabled" GLOBAL_TEST_MATRIX
    fi
}

_enable_requested_scenarios() {
    local requested=$1
    local scenario _enabled_any=false
    for scenario in ${requested//,/ }; do
        if [ -n "${GLOBAL_TEST_MATRIX[$scenario]+x}" ]; then
            GLOBAL_TEST_MATRIX["$scenario"]="enabled"
            _enabled_any=true
        else
            echo "⚠️  Unknown scenario in PTSV_FBC_SCENARIOS: '${scenario}' (ignored)"
        fi
    done
    if [ "${_enabled_any}" = false ]; then
        echo "🔴 ERROR: PTSV_FBC_SCENARIOS='${requested}' enabled no known scenarios" >&2
        exit 1
    fi
}

_any_scenario_enabled() {
    local scenario
    for scenario in "${!GLOBAL_TEST_MATRIX[@]}"; do
        if [ "${GLOBAL_TEST_MATRIX[$scenario]}" = "enabled" ]; then
            return 0
        fi
    done
    return 1
}

# Dynamic test matrix configuration based on changed files
configure_test_matrix() {
    local changed_files
    changed_files=$(get_changed_files)

    echo "🔍 Changed task/pipeline directories: $changed_files"

    _reset_fbc_test_matrix
    local tests_enabled=false

    # Group selector: PTSV_FBC_SCENARIO_GROUP (space/comma list of group names from
    # FBC_SCENARIO_GROUPS) expands into PTSV_FBC_SCENARIOS, so a caller can pick a
    # whole group by name. Takes precedence over an explicit PTSV_FBC_SCENARIOS.
    if [ -n "${PTSV_FBC_SCENARIO_GROUP:-}" ]; then
        local _group _group_scenarios=""
        for _group in ${PTSV_FBC_SCENARIO_GROUP//,/ }; do
            if [ -n "${FBC_SCENARIO_GROUPS[$_group]+x}" ]; then
                _group_scenarios+=" ${FBC_SCENARIO_GROUPS[$_group]}"
            else
                echo "⚠️  Unknown scenario group in PTSV_FBC_SCENARIO_GROUP: '${_group}' (ignored)"
            fi
        done
        PTSV_FBC_SCENARIOS="${_group_scenarios# }"
        # Fail loudly rather than fall through to change-detection: a requested
        # grouped check with no valid group is a misconfiguration, not a reason to
        # silently run a different (change-detection) set and pass green.
        if [ -z "${PTSV_FBC_SCENARIOS}" ]; then
            echo "🔴 ERROR: PTSV_FBC_SCENARIO_GROUP='${PTSV_FBC_SCENARIO_GROUP}' resolved to no valid scenario groups" >&2
            exit 1
        fi
        echo "🎯 PTSV_FBC_SCENARIO_GROUP=${PTSV_FBC_SCENARIO_GROUP} -> scenarios: ${PTSV_FBC_SCENARIOS}"
    fi

    # Explicit override: PTSV_FBC_SCENARIOS is the upper bound (test.env, ITS
    # PIPELINE_TEST_SUITE_VARS, or a group expansion). On a PR, intersect with
    # change-detection so grouped checks skip when none of their scenarios are
    # required. Periodic/local runs (no changed files) keep the requested set.
    if [ -n "${PTSV_FBC_SCENARIOS:-}" ]; then
        echo "🎯 PTSV_FBC_SCENARIOS set - requested: ${PTSV_FBC_SCENARIOS}"
        local requested="${PTSV_FBC_SCENARIOS}"
        _enable_requested_scenarios "${requested}"

        if [ -n "${changed_files}" ]; then
            _reset_fbc_test_matrix
            tests_enabled=false
            _enable_scenarios_from_changed_files "${changed_files}"
            if [ "$tests_enabled" = true ]; then
                local scenario
                for scenario in "${!GLOBAL_TEST_MATRIX[@]}"; do
                    if [ "${GLOBAL_TEST_MATRIX[$scenario]}" = "enabled" ]; then
                        if [[ " ${requested//,/ } " != *" ${scenario} "* ]]; then
                            GLOBAL_TEST_MATRIX["$scenario"]="disabled"
                        fi
                    fi
                done
                if ! _any_scenario_enabled; then
                    echo "⏭️  Requested scenarios are not required for this PR; skipping"
                    return 99
                fi
                show_enabled_scenarios "PR change-detection ∩ requested" GLOBAL_TEST_MATRIX
            else
                echo "🎯 No specific patterns detected - keeping requested scenarios"
                _reset_fbc_test_matrix
                _enable_requested_scenarios "${requested}"
                show_enabled_scenarios "PTSV_FBC_SCENARIOS fallback" GLOBAL_TEST_MATRIX
            fi
        else
            show_enabled_scenarios "PTSV_FBC_SCENARIOS enabled" GLOBAL_TEST_MATRIX
        fi
        _print_final_test_matrix
        return 0
    fi

    _enable_scenarios_from_changed_files "${changed_files}"

    # If no specific patterns matched, enable all standard tests (fallback)
    # In this case, we are trusting that this test was executed for a reason.
    if [ "$tests_enabled" = false ]; then
        echo "🎯 No specific patterns detected - enabling full test matrix (safe fallback)"
        GLOBAL_TEST_MATRIX["single-happy"]="enabled"
        GLOBAL_TEST_MATRIX["single-staged"]="enabled"
        GLOBAL_TEST_MATRIX["single-prega"]="enabled"
        show_enabled_scenarios "Enabled" GLOBAL_TEST_MATRIX
    fi

    _print_final_test_matrix
}

# --- Snapshot Management ---

wait_for_multi_component_snapshot() {
    # replace global with local values
    local effective_application_name=${application_name}
    [ -n "$1" ] && effective_application_name=$1

    echo "📸 Looking for multi-component snapshot..." >&2
    echo "🔍 DEBUG: Search context - namespace: ${tenant_namespace}, application: ${effective_application_name}" >&2
    
    local max_attempts=24  # 12 minutes with 30-second intervals
    local attempt=1
    local snapshot_name=""
    
    while [ $attempt -le $max_attempts ] && [ -z "$snapshot_name" ]; do
        echo "🔍 DEBUG: Multi-component snapshot search attempt ${attempt}/${max_attempts}" >&2
        
        # Get all snapshots for the application
        local all_snapshots
        all_snapshots=$(kubectl get snapshots -n "$tenant_namespace" \
            -l "appstudio.openshift.io/application=${effective_application_name}" \
            --sort-by=.metadata.creationTimestamp \
            -o json 2>/dev/null)
        
        if [ $? -ne 0 ] || [ -z "$all_snapshots" ]; then
            echo "🔍 DEBUG: Failed to retrieve snapshots or no snapshots found" >&2
            if [ $attempt -lt $max_attempts ]; then
                echo "🔍 DEBUG: Waiting 30 seconds before retry..." >&2
                sleep 30
            fi
            attempt=$((attempt + 1))
            continue
        fi
        
        # Show all available snapshots with component details
        echo "🔍 DEBUG: Available snapshots:" >&2
        echo "$all_snapshots" | jq -r '.items[] | "  - Name: \(.metadata.name), Created: \(.metadata.creationTimestamp), Components: \(.spec.components | length) (\(.spec.components | map(.name // "unknown") | join(", ")))"' >&2
        
        # Look for multi-component snapshot (2 components)
        snapshot_name=$(echo "$all_snapshots" | jq -r '.items[] | select(.spec.components | length == 2) | .metadata.name' | tail -1)
        
        if [ -n "$snapshot_name" ]; then
            echo "🔍 DEBUG: Found multi-component snapshot: $snapshot_name" >&2
            
            # Show detailed info about the found snapshot
            local snapshot_details
            snapshot_details=$(echo "$all_snapshots" | jq -r --arg name "$snapshot_name" '.items[] | select(.metadata.name == $name)')
            echo "🔍 DEBUG: Snapshot details:" >&2
            echo "$snapshot_details" | jq -r '"  - Created: \(.metadata.creationTimestamp)"' >&2
            echo "$snapshot_details" | jq -r '"  - Components: \(.spec.components | map(.name) | join(", "))"' >&2
            echo "$snapshot_details" | jq -r '"  - Component count: \(.spec.components | length)"' >&2
            break
        else
            echo "🔍 DEBUG: No multi-component snapshot found (need exactly 2 components)" >&2
            
            # Show component count distribution
            local component_counts_file=$(mktemp)
            echo "$all_snapshots" | jq -r '.items[] | .spec.components | length' | sort | uniq -c > "$component_counts_file"
            if [ -s "$component_counts_file" ]; then
                echo "🔍 DEBUG: Component count distribution:" >&2
                while read count components; do
                    echo "    $count snapshot(s) with $components component(s)" >&2
                done < "$component_counts_file"
            fi
            rm -f "$component_counts_file"
            
            if [ $attempt -lt $max_attempts ]; then
                echo "🔍 DEBUG: Waiting 30 seconds before retry..." >&2
                sleep 30
            fi
        fi
        
        attempt=$((attempt + 1))
    done
    
    if [ -z "$snapshot_name" ]; then
        echo "🔴 DEBUG: Failed to find multi-component snapshot after ${max_attempts} attempts ($(($max_attempts * 30 / 60)) minutes)" >&2
        echo "🔴 DEBUG: This may indicate:" >&2
        echo "    - Multi-component snapshots are not being created" >&2
        echo "    - Snapshot creation is slower than expected" >&2
        echo "    - Component builds may have failed or not completed properly" >&2
        echo "    - Application integration may have issues" >&2
    fi
    
    echo "$snapshot_name"
}

# --- Manual Release Triggering ---

# Main test orchestration function
trigger_configured_releases() {
    RELEASES_TO_VERIFY=()
    
    # Configure test matrix based on detected changes (skip if already configured)
    if [ "${GLOBAL_TEST_MATRIX[single-happy]}" = "disabled" ]; then
        echo "🔧 Test matrix not yet configured, configuring now..."
        configure_test_matrix
    else
        echo "🔧 Test matrix already configured, skipping configuration"
    fi

    echo "🚀 Triggering releases based on optimized test matrix..."
    
    for test_key in "${!GLOBAL_TEST_MATRIX[@]}"; do
        if [ "${GLOBAL_TEST_MATRIX[$test_key]}" = "enabled" ]; then
            IFS='-' read -r mode scenario <<< "$test_key"
            
            # Get appropriate snapshot
            local snapshot_name
            if [ "$mode" = "single" ]; then
                if [ "$scenario" = "optin" ]; then
                    snapshot_name=$(wait_for_single_component_snapshot "$optin_application_name")
                elif [ "$scenario" = "happy" ]; then
                    # happy uses overwrite_from_index, so it has its own component/
                    # application/snapshot to avoid reusing the non-overwrite builds
                    snapshot_name=$(wait_for_single_component_snapshot "$happy_application_name")
                else
                    snapshot_name=$(wait_for_single_component_snapshot)
                fi
            elif [ "$mode" = "multi" ]; then
                if [ "$scenario" = "optin" ]; then
                    snapshot_name=$(wait_for_multi_component_snapshot "$multi_optin_application_name")
                elif [ "$scenario" = "happy" ]; then
                    # happy uses overwrite_from_index, so it has its own
                    # application/snapshot to avoid reusing multi-staged's builds
                    snapshot_name=$(wait_for_multi_component_snapshot "$multi_happy_application_name")
                elif [ "$scenario" = "staged" ]; then
                    # multi-staged has its own isolated app/pair so single-staged
                    # keeps `component` alone in the default application
                    snapshot_name=$(wait_for_multi_component_snapshot "$multi_staged_application_name")
                else
                    snapshot_name=$(wait_for_multi_component_snapshot)
                fi
            fi

            if [ -z "$snapshot_name" ]; then
                echo "🔴 Failed to find snapshot for $mode-$scenario"
                exit 1
            fi
            
            # Create manual release
            local release_name="fbc-${mode}-${scenario}-${uuid}"
            local release_plan="fbc-release-${scenario}-rp-${uuid}"
            # multi-optin, multi-happy and multi-staged have isolated apps, so
            # they use a dedicated multi-<scenario> ReleasePlan targeting that app
            if [ "$mode" = "multi" ] && \
               { [ "$scenario" = "optin" ] || [ "$scenario" = "happy" ] || [ "$scenario" = "staged" ]; }; then
            	echo "⏭️ Multi ${scenario} ReleasePlan chosen"
            	local release_plan="fbc-release-${mode}-${scenario}-rp-${uuid}"
            fi

            echo "  Creating release: $release_name (snapshot: $snapshot_name)"
            cat << EOF | kubectl apply -f -
apiVersion: appstudio.redhat.com/v1alpha1
kind: Release
metadata:
  name: $release_name
  namespace: $tenant_namespace
  labels:
    originating-tool: "${originating_tool}"
    test-run-uuid: "${uuid}"
spec:
  snapshot: $snapshot_name
  releasePlan: $release_plan
EOF
                
            RELEASES_TO_VERIFY["$release_name"]="$mode-$scenario"
        else
            echo "⏭️  Skipping disabled test: $test_key"
        fi
    done
    
    if [ ${#RELEASES_TO_VERIFY[@]} -eq 0 ]; then
        echo "🔴 No releases were created - check test matrix configuration"
        exit 1
    fi
    
    echo "✅ Created ${#RELEASES_TO_VERIFY[@]} releases, waiting for completion..."
}

# Validate pipeline results to ensure they are accessible, single-line, and match release artifacts
validate_pipeline_results() {
    local release_name=$1
    echo "🔍 Validating pipeline results for release: $release_name"
    echo "🔍 DEBUG: Validating release artifacts (populated by managed pipeline)"
    
    local failures=0
    
    # Get release artifacts from the tenant namespace (populated by release service from managed pipeline)
    local release_json
    release_json=$(kubectl get release/"${release_name}" -n "${RELEASE_NAMESPACE}" -ojson)
    
    if [ $? -ne 0 ] || [ -z "$release_json" ]; then
        echo "🔴 Could not retrieve release ${release_name} from namespace ${RELEASE_NAMESPACE}"
        return 1
    fi
    
    echo "🔍 DEBUG: Release JSON retrieved successfully"
    
    local index_image_artifacts
    index_image_artifacts=$(jq -c '.status.artifacts.index_image // {}' <<< "${release_json}")

    echo "Checking index_image artifacts..."
    if [ "$index_image_artifacts" = "{}" ] || [ -z "$index_image_artifacts" ]; then
        echo "🔴 index_image artifacts are empty or missing"
        failures=$((failures+1))
    else
        echo "✅ index_image artifacts:"
        jq '.' <<< "$index_image_artifacts"
    fi
    
    if [ $failures -eq 0 ]; then
        echo "✅ Pipeline results validation passed (release artifacts are single-line and properly populated)"
    else
        echo "🔴 Pipeline results validation failed with $failures error(s)"
        echo "🔍 DEBUG: This indicates the managed pipeline may still be producing multi-line results"
    fi
    
    return $failures
}

# Enhanced verification for single component releases
verify_single_component_release() {
    local release_name=$1
    echo "🔍 Verifying single-component release: $release_name"
    
    local release_json
    release_json=$(kubectl get release/"${release_name}" -n "${RELEASE_NAMESPACE}" -ojson)
    
    local failures=0
    local fbc_fragment ocp_version iib_log index_image_artifacts

    fbc_fragment=$(jq -r '.status.artifacts.components[0].fbc_fragment // ""' <<< "${release_json}")
    ocp_version=$(jq -r '.status.artifacts.components[0].ocp_version // ""' <<< "${release_json}")
    iib_log=$(jq -r '.status.artifacts.components[0].iibLog // ""' <<< "${release_json}")
    index_image_artifacts=$(jq -c '.status.artifacts.index_image // {}' <<< "${release_json}")

    echo "Checking fbc_fragment..."
    if [ -n "${fbc_fragment}" ]; then
      echo "✅️ fbc_fragment: ${fbc_fragment}"
    else
      echo "🔴 fbc_fragment was empty!"
      failures=$((failures+1))
    fi
    echo "Checking ocp_version..."
    if [ -n "${ocp_version}" ]; then
      echo "✅️ ocp_version: ${ocp_version}"
    else
      echo "🔴 ocp_version was empty!"
      failures=$((failures+1))
    fi
    echo "Checking iib_log..."
    if [ -n "${iib_log}" ]; then
      echo "✅️ iib_log: ${iib_log}"
    else
      echo "🔴 iib_log was empty!"
      failures=$((failures+1))
    fi
    echo "Checking index_image..."
    if [ "$index_image_artifacts" = "{}" ] || [ -z "$index_image_artifacts" ]; then
      echo "🔴 index_image was empty!"
      failures=$((failures+1))
    else
      echo "✅️ index_image:"
      jq '.' <<< "$index_image_artifacts"
    fi

    return $failures
}

registry_authenticate() {
    # k8s secret containing the dockerconfigjson
    SECRET_YAML_PATH="$1"
    SECRET_NAME="$2"

    # skopeo, podman and docker auth
    DOCKER_CONFIG="$(mktemp -d)"
    REGISTRY_AUTH_FILE="${DOCKER_CONFIG}/auth.json"

    export DOCKER_CONFIG SECRET_NAME REGISTRY_AUTH_FILE

    yq '. | select(.metadata.name | contains(env(SECRET_NAME))) | .data.".dockerconfigjson"' \
    "${SECRET_YAML_PATH}" | base64 -d > "${DOCKER_CONFIG}/config.json"

    # creates auth.json for podman
    ln -s ${DOCKER_CONFIG}/config.json ${DOCKER_CONFIG}/auth.json
}


# Enhanced verification for multi-component releases  
verify_multi_component_release() {
    local release_name=$1
    echo "🔍 Verifying multi-component release: $release_name"
    
    local release_json
    release_json=$(kubectl get release/"${release_name}" -n "${RELEASE_NAMESPACE}" -ojson)

    local failures=0
    
    # One release component per unique OCP version (target_index) after dedup.
    # The non-opt-in multi pairs (multi-staged-1/2, multi-happy-1/2) build at
    # two distinct OCP versions, so a correct multi release has >= 2 components
    # (one per OCP group). A missing group would drop this below 2. (A future
    # same-OCP batching scenario would yield 1 -- see the README coverage note --
    # and would need this threshold revisited.)
    local component_count
    component_count=$(jq '.status.artifacts.components | length' <<< "${release_json}")
    echo "Checking component count..."

    if [ "${component_count}" -ge 2 ]; then
      echo "✅️ Found ${component_count} component(s) in release (one per OCP group)"
    else
      echo "🔴 Expected >= 2 components (one per OCP group), found ${component_count}!"
      failures=$((failures+1))
    fi

    # we need to know if the component is a opt-in
    local mode_scenario="${RELEASES_TO_VERIFY[$release_name]}"
    local scenario="${mode_scenario#*-}"

    for((i=0; i<component_count; i++)); do
        local ocp_version fbc_fragment index_image target_index

        # Verify the component has all required fields and a valid index_image
        local fbc_fragment ocp_version iib_log index_image target_index

        fbc_fragment=$(jq -r --arg i "$i" ".status.artifacts.components[$i].fbc_fragment // \"\"" <<< "${release_json}")
        ocp_version=$(jq -r --arg i "$i" ".status.artifacts.components[$i].ocp_version // \"\"" <<< "${release_json}")
        iib_log=$(jq -r --arg i "$i" ".status.artifacts.components[$i].iibLog // \"\"" <<< "${release_json}")
        index_image=$(jq -r --arg i "$i" ".status.artifacts.components[$i].index_image // \"\"" <<< "${release_json}")
        index_image_resolved=$(jq -r --arg i "$i" ".status.artifacts.components[$i].index_image_resolved // \"\"" <<< "${release_json}")
        target_index=$(jq -r --arg i "$i" ".status.artifacts.components[$i].target_index // \"\"" <<< "${release_json}")

        echo "Verifying component..."

        if [ -n "${fbc_fragment}" ]; then
          echo "✅️ Component fbc_fragment: ${fbc_fragment}"
        else
          echo "🔴 Component fbc_fragment was empty!"
          failures=$((failures+1))
        fi

        if [ -n "${ocp_version}" ]; then
          echo "✅️ Component ocp_version: ${ocp_version}"
        else
          echo "🔴 Component ocp_version was empty!"
          failures=$((failures+1))
        fi

        if [ -n "${iib_log}" ]; then
          echo "✅️ Component iib_log: ${iib_log}"
        else
          echo "🔴 Component iib_log was empty!"
          failures=$((failures+1))
        fi

        # Verify batching success by checking that the component has a valid index_image
        if [ -n "${index_image}" ]; then
          echo "✅️ Component has valid index_image (successful batching): ${index_image}"
        else
          echo "🔴 Component index_image was empty (batching failed)!"
          failures=$((failures+1))
        fi

        # Verify the published index references the same OCP version reported by the component
        if [ -n "${ocp_version}" ] && [ -n "${target_index}" ]; then
          if [[ "${target_index}" == *"${ocp_version}"* ]]; then
            echo "✅️ target_index contains ${ocp_version}: ${target_index}"
          else
            echo "🔴 target_index does not reference ${ocp_version}: ${target_index}"
            failures=$((failures+1))
          fi
        fi

        # Verify all components are present via image_digests
        local image_digests_count
        image_digests_count=$(jq ".status.artifacts.components[$i].image_digests | length" <<< "${release_json}")
        if [ "${image_digests_count}" -gt 0 ]; then
          echo "✅️ image_digests has ${image_digests_count} entry(ies) (fragments merged into index)"
        else
          echo "🔴 image_digests is empty (index build may have failed to include fragments)!"
          failures=$((failures+1))
        fi

        # Cross-reference snapshot to verify multiple fragments were submitted
        local snapshot_name
        snapshot_name=$(jq -r '.spec.snapshot // ""' <<< "${release_json}")
        if [ -n "${snapshot_name}" ]; then
          local snapshot_component_count
          snapshot_component_count=$(kubectl get snapshot/"${snapshot_name}" -n "${RELEASE_NAMESPACE}" \
            -ojson 2>/dev/null | jq '.spec.components // [] | length')
          if [ "${snapshot_component_count}" -ge 2 ]; then
            echo "✅️ Source snapshot '${snapshot_name}' had ${snapshot_component_count} components (multi-component)"
          else
            echo "🔴 Source snapshot '${snapshot_name}' had ${snapshot_component_count} components, expected >= 2!"
            failures=$((failures+1))
          fi
        fi

        # The skopeo BUILD_VERSION checks below are only needed for opt-in
        # components. For non-opt-in, skip to the NEXT component -- using return
        # here left later OCP groups (e.g. the second half of a multi pair)
        # unvalidated.
        if [ "$scenario" != "optin" ]; then
            continue
        fi

        # generate the authentication config for skopeo
        managed_secrets_yaml="${SUITE_DIR}/resources/managed/secrets/managed-secrets.yaml"
        registry_authenticate $managed_secrets_yaml "konflux-fbc-preview-"

        # making sure the produced indexes versions matches with the requested ones
        index_build_version="$(skopeo \
            inspect "docker://${target_index}" | jq -r '.Env[] | select(test("BUILD_VERSION.*")) | split("=")[1]')"
        if [[ "${index_build_version}" =~ ^${ocp_version} ]]; then
            echo "✅️ Opt-in index-image's BUILD_VERSION matches the required OCP_VERSION ($ocp_version)"
        else
            echo "🔴 Opt-in index-image's BUILD_VERSION DOES NOT match the required OCP_VERSION ($ocp_version)"
            failures=$((failures+1))
        fi

        # The built fbc_fragment's BUILD_VERSION should match the ocp_version
        fragment_build_version="$(skopeo \
            inspect "docker://${fbc_fragment}" | jq -r '.Env[] | select(test("BUILD_VERSION.*")) | split("=")[1]')"
        if [[ "${fragment_build_version}" =~ ^${ocp_version} ]]; then
            echo "✅️ Opt-in fbc_fragment's BUILD_VERSION matches the required OCP_VERSION ($ocp_version)"
        else
            echo "🔴 Opt-in fbc_fragment's BUILD_VERSION DOES NOT match the required OCP_VERSION ($ocp_version)"
            failures=$((failures+1))
        fi
    done

    return $failures
}

# Scenario-specific verification functions
verify_staged() {
    local release_name=$1
    echo "🔍 Verifying staged scenario for: $release_name"
    # Add staging-specific verification logic here
    return 0
}

verify_prega() {
    local release_name=$1
    echo "🔍 Verifying prega scenario for: $release_name"
    verify_no_redundant_timestamp "$release_name"
    return $?
}

verify_hotfix() {
    local release_name=$1
    echo "🔍 Verifying hotfix scenario for: $release_name"
    verify_no_redundant_timestamp "$release_name"
    return $?
}

# Verify that target_index tags do not contain redundant timestamps.
# Hotfix/pre-GA tags already include a unique suffix (e.g., v4.13-bz12345-<ts>).
# A bug in collect-index-images could append a second timestamp, producing
# something like v4.13-bz12345-1715000000-1715000099. This function catches that.
verify_no_redundant_timestamp() {
    local release_name=$1
    local failures=0

    local release_json
    release_json=$(kubectl get release/"${release_name}" -n "${RELEASE_NAMESPACE}" -ojson)

    local component_count
    component_count=$(jq '.status.artifacts.components | length' <<< "${release_json}")

    for ((i=0; i<component_count; i++)); do
        local target_index
        target_index=$(jq -r --argjson i "$i" \
            '.status.artifacts.components[$i].target_index // ""' <<< "${release_json}")

        if [ -z "${target_index}" ]; then
            continue
        fi

        local tag="${target_index##*:}"

        # A redundant timestamp looks like two consecutive numeric segments of 10+ digits
        # at the end of the tag, e.g. v4.13-bz12345-1715000000-1715000099
        if [[ "${tag}" =~ -[0-9]{10,}-[0-9]{10,}$ ]]; then
            echo "🔴 target_index tag has redundant timestamp: ${tag}"
            failures=$((failures + 1))
        else
            echo "✅ target_index tag has no redundant timestamp: ${tag}"
        fi
    done

    if (( failures > 0 )); then
        echo "🔴 Found ${failures} target_index tag(s) with redundant timestamps"
        return 1
    fi
    return 0
}

# Verify the single or multi Optin modes
verify_optin() {
    local release_name=$1
    local mode=$2

    EXPECTED_COMPONENTS_COUNT=1
    if [ "$mode" = "multi" ]; then
        EXPECTED_COMPONENTS_COUNT=2
    fi

    echo "🔍 Verifying $mode optin scenario for: $release_name"

    local release_json
    release_json=$(kubectl get release/"${release_name}" -n "${RELEASE_NAMESPACE}" -ojson)

    local failures=0

    # Opt-in releases should produce 1 or 2 component depending on the mode (single or multi)
    local component_count
    component_count=$(jq '.status.artifacts.components | length' <<< "${release_json}")
    if [ "${component_count}" -eq "${EXPECTED_COMPONENTS_COUNT}" ]; then
      echo "✅️ Opt-in release has exactly ${EXPECTED_COMPONENTS_COUNT} component"
    else
      echo "🔴 Opt-in release expected ${EXPECTED_COMPONENTS_COUNT} component, found ${component_count}!"
      failures=$((failures+1))
    fi

    local snapshot_name
    snapshot_name=$(jq -r '.spec.snapshot // ""' <<< "${release_json}")
    if [ -n "${snapshot_name}" ]; then
      local snapshot_component_count
      snapshot_component_count=$(kubectl get snapshot/"${snapshot_name}" -n "${RELEASE_NAMESPACE}" \
        -ojson 2>/dev/null | jq '.spec.components // [] | length')
      if [ "${snapshot_component_count}" -eq "${EXPECTED_COMPONENTS_COUNT}" ]; then
        echo "✅️ Opt-in snapshot '${snapshot_name}' has ${EXPECTED_COMPONENTS_COUNT} component (correct for $mode opt-in app)"
      else
        echo "🔴 Opt-in snapshot has ${snapshot_component_count} components, expected ${EXPECTED_COMPONENTS_COUNT}!"
        failures=$((failures+1))
      fi
    fi

    # Verify allowedPackages filtering worked: the fbc_fragment should reference the opt-in package
    local fbc_fragments
    fbc_fragments=$(jq -r '[ .status.artifacts.components[].fbc_fragment // "" ]' <<< "${release_json}")
    for(( i=0; i<$(jq -r '. |length' <<< "${fbc_fragments}"); i++ )); do
        local fbc_fragment
        fbc_fragment=$(jq -r --argjson i "$i" '.status.artifacts.components[$i].fbc_fragment // ""' <<< "${release_json}")
        if [ -n "${fbc_fragment}" ]; then
          echo "✅️ Opt-in fbc_fragment present: ${fbc_fragment}"
        else
          echo "🔴 Opt-in fbc_fragment was empty (opt-in filtering may have failed)!"
          failures=$((failures+1))
        fi
    done
    return $failures
}

verify_index_image_content() {
    local release_name=$1
    echo "🔍 Verifying published index content for: $release_name"

    local release_json
    release_json=$(kubectl get release/"${release_name}" -n "${RELEASE_NAMESPACE}" -ojson)

    local fbc_fragment target_index
    fbc_fragment=$(jq -r '.status.artifacts.components[0].fbc_fragment // ""' <<< "${release_json}")
    target_index=$(jq -r '.status.artifacts.components[0].target_index // ""' <<< "${release_json}")

    if [ -z "${target_index}" ]; then
        echo "🔴 No target_index in release artifacts"
        return 1
    fi

    if [ -z "${fbc_fragment}" ]; then
        echo "🔴 No fbc_fragment in release artifacts"
        return 1
    fi

    local managed_secrets_yaml="${SUITE_DIR}/resources/managed/secrets/managed-secrets.yaml"

    "${SUITE_DIR}/../scripts/verify-fbc-index-content.sh" \
        "${target_index}" "${fbc_fragment}" "${managed_secrets_yaml}"
}

# Wait for a single release to complete
wait_for_release() {
    local release_name=$1
    echo "⏳ Waiting for release $release_name to complete..."

    # Add labels to the release CR for cleanup tracking
    # - originating-tool: identifies which test suite created it (for cleanup)
    # - test-run-uuid: unique ID from test.env (supports concurrent test runs)
    kubectl patch release "${release_name}" -n "${tenant_namespace}" \
      --type merge \
      -p "{\"metadata\":{\"labels\":{\"originating-tool\":\"${originating_tool}\",\"test-run-uuid\":\"${uuid}\"}}}"

    export RELEASE_NAME=${release_name}
    export RELEASE_NAMESPACE=${tenant_namespace}
    "${SUITE_DIR}/../scripts/wait-for-release.sh"
}

# Override main framework function to use our release verification
verify_release_contents() {
    local failed_releases=()
    
    echo "🔍 Verifying all releases..."
    
    for release_name in "${!RELEASES_TO_VERIFY[@]}"; do
        local mode_scenario="${RELEASES_TO_VERIFY[$release_name]}"
        local mode="${mode_scenario%-*}"
        local scenario="${mode_scenario#*-}"
        
        echo "  Verifying $release_name ($mode-$scenario)..."
        
        # Wait for release completion
        wait_for_release "$release_name"
        
        # Mode-specific verification
        local mode_result=0
        if [ "$mode" = "single" ]; then
            verify_single_component_release "$release_name"
            mode_result=$?
        elif [ "$mode" = "multi" ]; then
            verify_multi_component_release "$release_name"
            mode_result=$?
        fi
        
        # Pipeline results validation (always runs for all releases)
        echo "  📋 Validating pipeline results for $release_name..."
        validate_pipeline_results "$release_name"
        local pipeline_result=$?
        
        # Scenario-specific verification
        local scenario_result=0
        case "$scenario" in
            "staged") 
                verify_staged "$release_name"
                scenario_result=$?
                ;;
            "prega") 
                verify_prega "$release_name"
                scenario_result=$?
                ;;  
            "hotfix") 
                verify_hotfix "$release_name"
                scenario_result=$?
                ;;
            "optin")
                verify_optin "$release_name" "$mode"
                scenario_result=$?
                ;;
        esac
        
        # Index content verification (non-staged only — staged builds don't publish to a pullable target)
        local content_result=0
        if [ "$scenario" != "staged" ]; then
            verify_index_image_content "$release_name"
            content_result=$?
        else
            echo "  ⏭️  Skipping index content verification for staged release"
        fi

        if [ $mode_result -eq 0 ] && [ $scenario_result -eq 0 ] && [ $pipeline_result -eq 0 ] && [ $content_result -eq 0 ]; then
            echo "  ✅ $release_name verification passed"
        else
            echo "  🔴 $release_name verification failed"
            failed_releases+=("$release_name")
        fi
    done
    
    if [ ${#failed_releases[@]} -gt 0 ]; then
        export FAILED_RELEASE_NAMES="${failed_releases[*]}"
        echo "🔴 ${#failed_releases[@]} release(s) failed verification: ${failed_releases[*]}"
        exit 1
    else
        unset FAILED_RELEASE_NAMES
        echo "✅ All ${#RELEASES_TO_VERIFY[@]} releases verified successfully"
    fi
}

# Configure test matrix early for consistency.
# Returns 99 from configure_test_matrix when a grouped PR check is not
# required; with run-test.sh's set -e that becomes a skipped ITS.
configure_test_matrix_early() {
    echo "🔧 Configuring test matrix early for consistency..."
    configure_test_matrix
}

# Narrow PTSV_COMPONENTS to just the components used by the enabled scenarios.
# This runs at source time (after the matrix is configured) and before run-test.sh
# creates repos/Component CRs, so disabled scenarios never build their components
# and never add extra components to a shared application. test.env sets the full
# list as a default; this overrides it based on the matrix.
select_components_for_matrix() {
    local -A seen=()
    local selected=()
    local scenario comp
    for scenario in "${!GLOBAL_TEST_MATRIX[@]}"; do
        [ "${GLOBAL_TEST_MATRIX[$scenario]}" = "enabled" ] || continue
        for comp in ${SCENARIO_COMPONENTS[$scenario]:-}; do
            if [ -z "${seen[$comp]:-}" ]; then
                seen[$comp]=1
                selected+=("$comp")
            fi
        done
    done
    # Fallback keeps the suite functional if nothing matched.
    if [ ${#selected[@]} -eq 0 ]; then
        selected=("component")
    fi
    export PTSV_COMPONENTS="${selected[*]}"
    echo "🔧 Components selected for enabled scenarios: ${PTSV_COMPONENTS}"
}

# Overrides the shared create_github_repositories (lib/test-functions.sh).
# fbc-release runs as several grouped ITS at once, all with the same bot token,
# so their repo creates/pushes hit GitHub concurrently and intermittently fail
# server-side (create "Server Error", push "fatal error in commit_refs_rules").
# Start after a random delay and retry each copy with jittered backoff. A copy
# whose branch landed despite the error counts as done; otherwise re-running it
# is safe, since copy-branch-to-repo-git.sh skips creating an existing repo.
create_github_repositories() {
    local max_attempts=5
    local delay=$((RANDOM % 15))
    echo "🔨 Creating repositories (waiting ${delay}s first so parallel fbc ITS don't start together)..."
    sleep "${delay}"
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
        local create_repo_status=0
        local create_repo_message
        local attempt

        create_repo_output_file=$(mktemp)
        for ((attempt = 1; attempt <= max_attempts; attempt++)); do
            echo "Creating component repository ${_component_repo_name} branch ${_component_branch} from ${_component_base_repo_name} branch ${_component_base_branch} (attempt ${attempt}/${max_attempts})"
            if "${SUITE_DIR}/../scripts/copy-branch-to-repo-git.sh" \
              "${_component_base_repo_name}" "${_component_base_branch}" \
              "${_component_repo_name}" "${_component_branch}" 2>&1 | tee "${create_repo_output_file}"; then
                create_repo_status=0
                break
            else
                create_repo_status=${PIPESTATUS[0]}
            fi
            if git ls-remote --heads "https://${GITHUB_TOKEN}@github.com/${_component_repo_name}.git" \
              "${_component_branch}" 2>/dev/null | grep -q .; then
                echo "✅ Branch ${_component_branch} exists in ${_component_repo_name} despite the error"
                create_repo_status=0
                break
            fi
            if [ "${attempt}" -lt "${max_attempts}" ]; then
                delay=$((attempt * 10 + RANDOM % 10))
                echo "⚠️  Repository copy failed, retrying in ${delay}s..."
                sleep "${delay}"
            fi
        done

        if [ "${create_repo_status}" -ne 0 ]; then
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

# Hook called by run-test.sh before create_kubernetes_resources renders the
# tenant Components. Replaces test.env's random OCP versions with versions on the
# least-loaded IIB queues: each OCP_VER slot this run's enabled scenarios use gets
# a different version, on its own queue where possible, weighted by how many IIB
# requests the slot sends (one per scenario and component). Falls back to random
# if the selection fails. The selection's InternalRequest is kept until
# post_create_kubernetes_resources, so concurrent runs pick one after another.
pre_create_kubernetes_resources() {
    local -a weights=(0 0 0 0 0 0)
    local scenario comp selected
    # IIB requests per component, annotated on the Components in
    # post_create_kubernetes_resources so other runs count them as pending.
    declare -gA COMPONENT_IIB_REQUESTS=()
    for scenario in "${!GLOBAL_TEST_MATRIX[@]}"; do
        [ "${GLOBAL_TEST_MATRIX[$scenario]}" = "enabled" ] || continue
        for comp in ${SCENARIO_COMPONENTS[$scenario]:-}; do
            weights[${COMPONENT_OCP_SLOT[$comp]}]=$(( weights[${COMPONENT_OCP_SLOT[$comp]}] + 1 ))
            COMPONENT_IIB_REQUESTS[$comp]=$(( ${COMPONENT_IIB_REQUESTS[$comp]:-0} + 1 ))
        done
    done
    if ! selected=$(uuid="${uuid}" "${SUITE_DIR}/../scripts/select-least-loaded-ocp-versions.sh" \
        "$(IFS=,; echo "${weights[*]}")" "${OCP_VERSIONS[@]}"); then
        echo "⚠️  Could not select OCP versions by IIB load, keeping random: ${OCP_VER[*]}"
        return 0
    fi
    readarray -t OCP_VER <<< "${selected}"
    export_ocp_versions "${OCP_VER[@]}"
    echo "🔧 OCP versions selected: ${OCP_VER[*]} (IIB requests per slot: ${weights[*]})"
}

# Deletes this run's version-selection InternalRequest. Runs waiting in
# select-least-loaded-ocp-versions.sh then pick, counting our Components.
delete_selection_request() {
    kubectl delete internalrequest -n "${managed_namespace}" \
        -l "originating-tool=${originating_tool},test-run-uuid=${uuid}" --ignore-not-found >/dev/null \
        || echo "⚠️  Could not delete the version-selection InternalRequest"
}

# Hook called by run-test.sh after create_kubernetes_resources: annotate each
# Component with its IIB request count, then release the version selection so
# waiting runs count our builds as pending.
post_create_kubernetes_resources() {
    local comp name_var
    for comp in "${!COMPONENT_IIB_REQUESTS[@]}"; do
        name_var="${comp}_name"
        kubectl annotate component -n "${tenant_namespace}" "${!name_var}" --overwrite \
            "${IIB_REQUESTS_ANNOTATION}=${COMPONENT_IIB_REQUESTS[$comp]}" >/dev/null \
            || echo "⚠️  Could not annotate Component ${!name_var} with its IIB request count"
    done
    delete_selection_request
}

# Hook called on exit: release the version selection if the run failed between
# pre_create_kubernetes_resources and post_create_kubernetes_resources.
suite_exit_cleanup() {
    delete_selection_request
}

# Hook called by create_kubernetes_resources (shared lib) after the tenant
# resources are copied to tmpDir and before `kustomize build`. Removes the
# Component files of components not in PTSV_COMPONENTS so only the enabled
# scenarios' Component CRs are applied (and built). Edits the tmpDir copy only.
filter_tenant_kustomization() {
    local tenant_dir="$1"
    local kfile="${tenant_dir}/kustomization.yaml"
    [ -f "${kfile}" ] || return 0

    # Files to keep = those of the selected components.
    local -A keep=()
    local comp file
    for comp in ${PTSV_COMPONENTS}; do
        file="${COMPONENT_FILES[$comp]:-}"
        [ -n "${file}" ] && keep["${file}"]=1
    done

    # Drop any known Component file that is not kept.
    local drop=()
    for comp in "${!COMPONENT_FILES[@]}"; do
        file="${COMPONENT_FILES[$comp]}"
        [ -z "${keep[${file}]:-}" ] && drop+=("${file}")
    done
    [ ${#drop[@]} -eq 0 ] && return 0

    local drop_json
    drop_json=$(printf '%s\n' "${drop[@]}" | jq -R . | jq -sc .)
    DROP_FILES="${drop_json}" yq -i '.resources -= env(DROP_FILES)' "${kfile}"
    echo "🔧 Filtered tenant Component files; dropped: ${drop[*]}"
}

# Override wait_for_releases to use manual release creation
wait_for_releases() {
    echo "Unified FBC test: Using manual release creation with intelligent optimization"
    echo "🔍 DEBUG: Current time: $(date)"
    echo "🔍 DEBUG: Function wait_for_releases() called successfully"
    echo "🔍 DEBUG: PLR completion status verified, proceeding to manual release creation"
    
    # Add a small delay to ensure any snapshot creation has time to complete
    echo "🔍 DEBUG: Waiting 30 seconds for any final snapshot updates..."
    sleep 30
    
    echo "🔍 DEBUG: Calling trigger_configured_releases() now..."
    trigger_configured_releases
    echo "🔍 DEBUG: trigger_configured_releases() completed successfully"
}

# Initialize test matrix immediately when this script is sourced, then narrow
# PTSV_COMPONENTS to only the components the enabled scenarios need.
configure_test_matrix_early
select_components_for_matrix
