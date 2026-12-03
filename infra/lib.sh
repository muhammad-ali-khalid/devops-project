# shellcheck shell=bash
# Common helpers sourced by every infra/*.sh script.
# Compatible with bash 3.2 (macOS default) and bash 5 (Linux / AWS CloudShell).

INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly INFRA_DIR
# shellcheck source=infra/config.env
source "${INFRA_DIR}/config.env"

readonly STATE_DIR="${INFRA_DIR}/.state"
readonly STATE_FILE="${STATE_DIR}/${PROJECT}-${AWS_REGION}.env"

log() {
  local level="$1"
  shift
  printf '%s [%-5s] %s\n' "$(date -u '+%H:%M:%S')" "$level" "$*" >&2
}

die() {
  log ERROR "$*"
  exit 1
}

on_error() {
  local exit_code=$? line_no=$1
  log ERROR "${0##*/} failed on line ${line_no} (exit ${exit_code}). Fix the cause and re-run; finished steps are skipped."
}

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: ${cmd}"
  done
}

# Call at the top of each script, right after sourcing lib.sh.
init_script() {
  trap 'on_error $LINENO' ERR
  trap 'log ERROR "Interrupted"; exit 130' INT TERM
  require_cmd aws
  mkdir -p "$STATE_DIR"
  chmod 700 "$STATE_DIR"
  touch "$STATE_FILE"
  AWS_ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" ||
    die "AWS credentials not configured (run 'aws configure' or 'aws sso login')"
  : "${ARTIFACT_BUCKET:=${PROJECT}-artifacts-${AWS_ACCOUNT_ID}-${AWS_REGION}}"
  : "${ECR_REGISTRY:=${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com}"
  export AWS_ACCOUNT_ID ARTIFACT_BUCKET ECR_REGISTRY
  log INFO "Account ${AWS_ACCOUNT_ID} | region ${AWS_REGION} | project ${PROJECT}"
}

# ── State file: KEY=value lines holding the IDs of resources we created ──────
state_get() {
  local key="$1"
  [[ -f "$STATE_FILE" ]] || return 0
  awk -F= -v k="$key" '$1 == k { sub(/^[^=]*=/, ""); v = $0 } END { if (v != "") print v }' "$STATE_FILE"
}

state_set() {
  local key="$1" value="$2" tmp
  tmp="$(mktemp)"
  if [[ -f "$STATE_FILE" ]]; then
    awk -F= -v k="$key" '$1 != k' "$STATE_FILE" >"$tmp"
  fi
  printf '%s=%s\n' "$key" "$value" >>"$tmp"
  mv "$tmp" "$STATE_FILE"
  chmod 600 "$STATE_FILE"
  log INFO "  ${key}=${value}"
}

state_require() {
  local key="$1" value
  value="$(state_get "$key")"
  [[ -n "$value" ]] || die "${key} missing from ${STATE_FILE}; run the earlier infra scripts first"
  printf '%s' "$value"
}

# Value for --tag-specifications
tag_spec() {
  local resource_type="$1" name="$2"
  printf 'ResourceType=%s,Tags=[{Key=Name,Value=%s},{Key=Project,Value=%s},{Key=ManagedBy,Value=infra-scripts}]' \
    "$resource_type" "$name" "$PROJECT"
}

# Print a template with every {{VAR}} replaced by the value of $VAR.
# Fails if a referenced variable is unset.
render_template() {
  local file="$1" content var value
  content="$(cat "$file")"
  for var in $(grep -o '{{[A-Z_][A-Z0-9_]*}}' "$file" | sort -u | tr -d '{}'); do
    if [[ -z "${!var+x}" ]]; then
      die "Template ${file} needs \$${var}, which is not set"
    fi
    value="${!var}"
    content="${content//\{\{${var}\}\}/${value}}"
  done
  printf '%s\n' "$content"
}

confirm() {
  local prompt="$1" reply
  if [[ "${ASSUME_YES:-false}" == true ]]; then
    return 0
  fi
  read -r -p "${prompt} [y/N] " reply
  [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}
