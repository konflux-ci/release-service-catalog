#!/usr/bin/env bash
#
# Summary:
#   Resolve a GitHub API token for e2e tests from a credentials directory.
#
#   Dual-mode (RELEASE-2841 pilot):
#     1) If app_id is present, mint a short-lived GitHub App installation token
#        using installation_id + private_key (PEM).
#     2) Otherwise use the static token field (backward compatible with existing
#        github-bots PATs in Vault). Remove this fallback after all suites use
#        GitHub Apps.
#
#   Installation tokens expire after ~1 hour. Callers that run longer than that
#   (or that perform late GitHub cleanup) must invoke this script again before
#   those operations rather than reusing a token minted at task start.
#
#   Never prints the token or private key. Writes the resolved token to --output
#   only (caller should read that file with set +x / xtrace disabled).
#
# Usage:
#   resolve-github-token.sh --creds-dir DIR --output FILE
#   resolve-github-token.sh --k8s-secret SECRET_NAME --output FILE
#
# Credentials directory files (from a mounted K8s Secret or materialized copy):
#   App mode:  app_id, installation_id, private_key
#   PAT mode:  token
#
# Dependencies:
#   curl, jq, openssl (and kubectl when using --k8s-secret)
#
# Exit codes:
#   0 on success, non-zero on failure

set -euo pipefail

creds_dir=""
k8s_secret=""
output_file=""
tmp_creds_dir=""

usage() {
  echo "Usage: $0 (--creds-dir DIR | --k8s-secret NAME) --output FILE" >&2
  exit 2
}

cleanup() {
  if [[ -n "${tmp_creds_dir}" && -d "${tmp_creds_dir}" ]]; then
    rm -rf "${tmp_creds_dir}"
  fi
}
trap cleanup EXIT

while [[ $# -gt 0 ]]; do
  case "$1" in
    --creds-dir)
      creds_dir="${2:-}"
      shift 2
      ;;
    --k8s-secret)
      k8s_secret="${2:-}"
      shift 2
      ;;
    --output)
      output_file="${2:-}"
      shift 2
      ;;
    -h|--help)
      usage
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      ;;
  esac
done

if [[ -z "${output_file}" ]]; then
  usage
fi

if [[ -n "${k8s_secret}" ]]; then
  if [[ -n "${creds_dir}" ]]; then
    echo "🔴 error: use either --creds-dir or --k8s-secret, not both" >&2
    exit 2
  fi
  if ! command -v kubectl >/dev/null; then
    echo "🔴 error: kubectl required for --k8s-secret" >&2
    exit 1
  fi
  tmp_creds_dir="$(mktemp -d)"
  creds_dir="${tmp_creds_dir}"
  secret_json="$(kubectl get secret "${k8s_secret}" -o json)"
  while IFS= read -r key; do
    [[ -z "${key}" ]] && continue
    jq -r --arg k "${key}" '.data[$k] // empty' <<<"${secret_json}" | base64 -d > "${creds_dir}/${key}"
  done < <(jq -r '.data // {} | keys[]' <<<"${secret_json}")
elif [[ -z "${creds_dir}" ]]; then
  usage
fi

if [[ ! -d "${creds_dir}" ]]; then
  echo "🔴 error: credentials directory not found: ${creds_dir}" >&2
  exit 1
fi

read_cred() {
  local name="$1"
  local path="${creds_dir}/${name}"
  if [[ -f "${path}" ]]; then
    # Trim a single trailing newline commonly added by secret volume mounts.
    local value
    value="$(cat "${path}")"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "${value}"
  fi
}

b64url() {
  openssl base64 -e -A | tr '+/' '-_' | tr -d '='
}

mint_installation_token() {
  local app_id="$1"
  local installation_id="$2"
  local private_key_file="$3"

  local now iat exp header payload header_b64 payload_b64 signing_input sig_b64 jwt
  local token_json token

  now="$(date +%s)"
  iat=$((now - 60))
  exp=$((now + 540))

  header='{"alg":"RS256","typ":"JWT"}'
  payload="$(printf '{"iat":%s,"exp":%s,"iss":"%s"}' "${iat}" "${exp}" "${app_id}")"

  header_b64="$(printf '%s' "${header}" | b64url)"
  payload_b64="$(printf '%s' "${payload}" | b64url)"
  signing_input="${header_b64}.${payload_b64}"
  sig_b64="$(printf '%s' "${signing_input}" | openssl dgst -sha256 -sign "${private_key_file}" | b64url)"
  jwt="${signing_input}.${sig_b64}"

  token_json="$(curl -sS --fail-with-body --retry 3 -X POST \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer ${jwt}" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    "https://api.github.com/app/installations/${installation_id}/access_tokens")"

  token="$(jq -r '.token // empty' <<<"${token_json}")"
  if [[ -z "${token}" ]]; then
    echo "🔴 error: failed to mint GitHub App installation token" >&2
    # Do not dump token_json; it can contain the token on partial parses.
    echo "   Check app_id, installation_id, private_key, and App permissions." >&2
    exit 1
  fi

  printf '%s' "${token}"
}

app_id="$(read_cred app_id)"
installation_id="$(read_cred installation_id)"
private_key_file="${creds_dir}/private_key"
static_token="$(read_cred token)"

resolved=""

# RELEASE-2841: prefer GitHub App credentials when present (pilot for collectors).
# Backward-compatible static token path remains until all suites migrate; remove
# the PAT fallback after full rollout.
if [[ -n "${app_id}" ]]; then
  if [[ -z "${installation_id}" ]]; then
    echo "🔴 error: app_id present but installation_id is missing in ${creds_dir}" >&2
    exit 1
  fi
  if [[ ! -f "${private_key_file}" ]]; then
    echo "🔴 error: app_id present but private_key is missing in ${creds_dir}" >&2
    exit 1
  fi
  echo "GitHub auth: app installation path (app_id=${app_id}, installation_id=${installation_id})"
  resolved="$(mint_installation_token "${app_id}" "${installation_id}" "${private_key_file}")"
elif [[ -n "${static_token}" ]]; then
  echo "GitHub auth: backward-compatible static token path (RELEASE-2841 pilot fallback)"
  resolved="${static_token}"
else
  echo "🔴 error: no GitHub credentials in ${creds_dir}" >&2
  echo "   Expected app_id+installation_id+private_key or token." >&2
  exit 1
fi

umask 077
printf '%s' "${resolved}" > "${output_file}"
chmod 600 "${output_file}"
