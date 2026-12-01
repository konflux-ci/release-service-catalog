#!/usr/bin/env bash
set -eux

# mocks to be injected into task step scripts

function select-oci-auth() {
  echo "Mock select-oci-auth called with: $*"
  # Return empty auth
  echo '{}'
}

function retry() {
  echo "Mock retry called with: $*"
  # Just run the command without retry logic
  "$@"
}

function oras() {
  echo "Mock oras called with: $*"

  if [[ "$1" == "pull" ]]; then
    # Find the output directory from -o flag
    output_dir=""
    next_is_output=false
    for arg in "$@"; do
      if [[ "$next_is_output" == true ]]; then
        output_dir="$arg"
        next_is_output=false
      elif [[ "$arg" == "-o" ]]; then
        next_is_output=true
      fi
    done

    if [[ -n "$output_dir" ]]; then
      # Create mock Python package files
      if [[ -f "${TRUSTED_ARTIFACTS_EXTRACT_DIR}/.mock_no_artifacts" ]]; then
        echo "Creating no artifacts for failure test"
      elif [[ -f "${TRUSTED_ARTIFACTS_EXTRACT_DIR}/.mock_git_source_provenance" ]]; then
        # Simulate python-git-ingest's real OCI artifact shape: package-git-source-image
        # pushes the raw top-level entries of a git checkout as-is (see
        # taisce-cuan's package_git_source_image.py), never a .whl or sdist archive.
        echo "mock pyproject content" > "${output_dir}/pyproject.toml"
        mkdir -p "${output_dir}/src"
        echo "mock source content" > "${output_dir}/src/__init__.py"
        echo "Created mock git-source checkout tree (no wheels/sdists) in ${output_dir}"
      elif [[ -f "${TRUSTED_ARTIFACTS_EXTRACT_DIR}/.mock_no_wheels" ]]; then
        echo "mock sdist content" > "${output_dir}/test_package-1.0.0.tar.gz"
        echo "Created mock files (no wheels) in ${output_dir}"
      else
        echo "mock wheel content" > "${output_dir}/test_package-1.0.0-py3-none-any.whl"
        echo "mock sdist content" > "${output_dir}/test_package-1.0.0.tar.gz"
        echo "Created mock files in ${output_dir}"
      fi
    fi
    return 0
  fi

  return 0
}

function unzip() {
  echo "Mock unzip called with: $*" >&2
  if [[ "$1" == "-p" ]]; then
    # Return a mock SPDX SBOM with a pkg:pypi PURL
    cat << 'SBOM_EOF'
{
  "spdxVersion": "SPDX-2.3",
  "packages": [
    {
      "name": "test-package",
      "externalRefs": [
        {
          "referenceCategory": "PACKAGE-MANAGER",
          "referenceType": "purl",
          "referenceLocator": "pkg:pypi/test_package@1.0.0"
        }
      ]
    }
  ]
}
SBOM_EOF
    return 0
  fi
  return 0
}

function cosign() {
  echo "Mock cosign called with: $*" >&2

  if [[ "$1" == "verify-attestation" ]]; then
    local statement
    if [[ -f "${TRUSTED_ARTIFACTS_EXTRACT_DIR}/.mock_git_source_provenance" ]]; then
      # SLSA v0.2 "slsaprovenance" predicate shape (the format cosign's
      # --type=slsaprovenance flag actually requests), where Tekton Chains
      # records the triggering PipelineRun's params as a flat map at
      # predicate.invocation.parameters, keyed by param name. Used by the
      # git-source fixture test to simulate a python-git-ingest build.
      statement=$(jq -nc '{
        "_type": "https://in-toto.io/Statement/v0.1",
        "predicateType": "https://slsa.dev/provenance/v0.2",
        "subject": [{"name": "test", "digest": {"sha256": "abc123"}}],
        "predicate": {
          "builder": {"id": "https://konflux-ci.dev/chains/v2"},
          "buildType": "https://tekton.dev/chains/v2/slsa",
          "invocation": {
            "configSource": {},
            "parameters": {
              "SOURCE_TYPE": "git",
              "UPSTREAM_URL": "https://github.com/test-org/test-package",
              "UPSTREAM_REF": "v1.2.3",
              "PACKAGE": "test_package",
              "VERSION": "1.0.0"
            },
            "environment": {}
          },
          "metadata": {
            "buildInvocationId": "calunga-tenant/build-run-mock",
            "buildStartedOn": "2026-02-19T21:40:00Z",
            "buildFinishedOn": "2026-02-19T21:51:09Z"
          },
          "materials": [
            {"uri": "git+https://github.com/test-org/test-package.git", "digest": {"sha1": "abc123def456"}}
          ]
        }
      }')
      if [[ "$(cat "${TRUSTED_ARTIFACTS_EXTRACT_DIR}/.mock_git_source_provenance")" == "v1" ]]; then
        statement=$(jq '
          .predicateType = "https://slsa.dev/provenance/v1"
          | .predicate = {
              buildDefinition: {
                externalParameters: {runSpec: {
                  params: (.predicate.invocation.parameters | to_entries | map({name: .key, value: .value}))
                }}
              }
            }
        ' <<< "${statement}")
      fi
    else
      statement='{"_type":"https://in-toto.io/Statement/v0.1","predicateType":"https://slsa.dev/provenance/v1","subject":[{"name":"test","digest":{"sha256":"abc123"}}],"predicate":{"buildDefinition":{"buildType":"https://tekton.dev/chains/v2/slsa","externalParameters":{"runSpec":{"pipelineRef":{"name":"build-python-wheels-oci-ta"},"params":[{"name":"PACKAGES","value":["test_package==1.0.0"]}]}},"internalParameters":{},"resolvedDependencies":[{"uri":"git+https://github.com/calungaproject/index.git","digest":{"sha1":"abc123def456"}}]},"runDetails":{"builder":{"id":"https://konflux-ci.dev/chains/v2"},"metadata":{"invocationId":"calunga-tenant/build-run-mock","startedOn":"2026-02-19T21:40:00Z","finishedOn":"2026-02-19T21:51:09Z"}}}}'
      if [[ -f "${TRUSTED_ARTIFACTS_EXTRACT_DIR}/.mock_no_wheels" ]]; then
        statement=$(jq '
          .predicateType = "https://slsa.dev/provenance/v0.2"
          | .predicate = {invocation: {parameters: {}}}
        ' <<< "${statement}")
      fi
    fi

    local arg requested_type="" predicate_type payload
    for arg in "$@"; do
      case "${arg}" in
        --type=*) requested_type="${arg#--type=}" ;;
      esac
    done
    if [[ "${requested_type}" == "slsaprovenance" ]]; then
      requested_type="https://slsa.dev/provenance/v0.2"
    fi
    predicate_type=$(jq -r '.predicateType' <<< "${statement}")
    if [[ "${requested_type}" != "${predicate_type}" ]]; then
      echo "Error: none of the attestations matched the predicate type: ${requested_type}, found: ${predicate_type}" >&2
      return 1
    fi
    payload=$(printf '%s' "${statement}" | base64 -w0)
    jq -nc --arg payload "${payload}" '{
      payloadType: "application/vnd.in-toto+json", payload: $payload,
      signatures: [{keyid: "", sig: "mock-signature"}]
    }'
    return 0
  fi

  return 0
}

