#!/usr/bin/env bash
#
# deploy.sh — deploy the frontend and backend image tags on THIS EC2 instance.
#
# Runs on each instance in the Auto Scaling Group, either:
#   * from EC2 user data at boot, or
#   * via AWS SSM Run Command during a rolling deployment (scripts/rolling-deploy.sh).
#
# Usage:   sudo /opt/poll-app/deploy.sh --from-ssm
#              tags from SSM /poll-app/image-tag/frontend and /poll-app/image-tag/backend
#          sudo /opt/poll-app/deploy.sh <frontend-tag> <backend-tag>
#          sudo /opt/poll-app/deploy.sh <tag>          # same tag for both services
#
# Each service has its own tag, so services deploy independently: Compose only
# recreates the container whose image changed; the other keeps running untouched.
#
# What it does:
#   1. Discovers region / instance id from IMDSv2.
#   2. Reads the ECR registry + non-secret config from SSM Parameter Store and
#      the MongoDB URI from AWS Secrets Manager (kept in memory only).
#   3. Logs in to Amazon ECR and pulls the requested images.
#   4. Recreates the containers with docker-compose.prod.yml.
#   5. Waits for both containers to report healthy and the local /health
#      endpoints to answer 200. Exits non-zero (with container logs) otherwise.
#
# Environment overrides:
#   APP_DIR          directory holding docker-compose.prod.yml (default: script dir)
#   PARAM_PREFIX     SSM parameter prefix                     (default: /poll-app)
#   SECRET_ID        Secrets Manager secret with the Mongo URI (default: poll-app/mongodb-uri)
#   AWS_REGION       region (default: from instance metadata)
#   ECR_REGISTRY     registry host (default: SSM ${PARAM_PREFIX}/ecr-registry)
#   HEALTH_TIMEOUT   seconds to wait for healthy containers   (default: 120)

set -euo pipefail

readonly SCRIPT_NAME="${0##*/}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly APP_DIR="${APP_DIR:-$SCRIPT_DIR}"
readonly COMPOSE_FILE="${APP_DIR}/docker-compose.prod.yml"
readonly PROJECT_NAME="poll-app"
readonly PARAM_PREFIX="${PARAM_PREFIX:-/poll-app}"
readonly SECRET_ID="${SECRET_ID:-poll-app/mongodb-uri}"
readonly HEALTH_TIMEOUT="${HEALTH_TIMEOUT:-120}"
readonly IMDS="http://169.254.169.254/latest"
readonly LOCK_FILE="/var/lock/poll-app-deploy.lock"

COMPOSE=()

log() {
  local level="$1"
  shift
  printf '%s [%-5s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$level" "$*" >&2
}

die() {
  log ERROR "$*"
  exit 1
}

on_error() {
  local exit_code=$? line_no=$1
  log ERROR "${SCRIPT_NAME} failed on line ${line_no} (exit ${exit_code})"
  if ((${#COMPOSE[@]} > 0)) && [[ -f "$COMPOSE_FILE" ]]; then
    log ERROR "Recent container logs:"
    "${COMPOSE[@]}" ps --all >&2 2>/dev/null || true
    "${COMPOSE[@]}" logs --no-color --tail=50 >&2 2>/dev/null || true
  fi
}

trap 'on_error $LINENO' ERR
trap 'log ERROR "Interrupted"; exit 130' INT TERM

usage() {
  cat >&2 <<EOF
Usage: ${SCRIPT_NAME} --from-ssm
       ${SCRIPT_NAME} <frontend-tag> <backend-tag>
       ${SCRIPT_NAME} <tag>

Deploys immutable image tags (git commit SHAs) on this instance.
EOF
}

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: ${cmd}"
  done
}

imds_get() {
  local path="$1" token
  token="$(curl -fsS -X PUT "${IMDS}/api/token" \
    -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' --max-time 2)"
  curl -fsS -H "X-aws-ec2-metadata-token: ${token}" --max-time 2 "${IMDS}/${path}"
}

ssm_param() {
  aws ssm get-parameter --region "$AWS_REGION" --name "$1" \
    --query 'Parameter.Value' --output text
}

detect_compose() {
  if docker compose version >/dev/null 2>&1; then
    COMPOSE=(docker compose)
  elif command -v docker-compose >/dev/null 2>&1; then
    COMPOSE=(docker-compose)
  else
    die "Docker Compose (plugin or standalone) is not installed"
  fi
  COMPOSE+=(--project-name "$PROJECT_NAME" --file "$COMPOSE_FILE")
}

# Export every parameter under ${PARAM_PREFIX}/config/ as an env var
# (e.g. /poll-app/config/POLL_TTL_DAYS -> POLL_TTL_DAYS). Non-secret values only.
load_config_params() {
  local name value key
  while IFS=$'\t' read -r name value; do
    [[ -z "$name" || "$name" == "None" ]] && continue
    key="${name##*/}"
    if [[ "$key" =~ ^[A-Z_][A-Z0-9_]*$ ]]; then
      export "${key}=${value}"
      log INFO "Loaded config ${key} from SSM"
    else
      log WARN "Skipping SSM parameter with invalid env name: ${name}"
    fi
  done < <(aws ssm get-parameters-by-path --region "$AWS_REGION" \
    --path "${PARAM_PREFIX}/config/" --query 'Parameters[].[Name,Value]' --output text)
}

load_secrets() {
  local uri
  uri="$(aws secretsmanager get-secret-value --region "$AWS_REGION" \
    --secret-id "$SECRET_ID" --query 'SecretString' --output text)" ||
    die "Unable to read secret ${SECRET_ID} from Secrets Manager"
  [[ -n "$uri" && "$uri" != "None" ]] || die "Secret ${SECRET_ID} is empty"
  # Exported for docker compose interpolation only; never written to disk or logs.
  export MONGODB_URI="$uri"
}

ecr_login() {
  log INFO "Logging in to ${ECR_REGISTRY}"
  aws ecr get-login-password --region "$AWS_REGION" |
    docker login --username AWS --password-stdin "$ECR_REGISTRY" >/dev/null
}

container_health() {
  local service="$1" cid
  cid="$("${COMPOSE[@]}" ps --quiet "$service" 2>/dev/null || true)"
  [[ -n "$cid" ]] || {
    printf 'missing'
    return 0
  }
  docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$cid"
}

wait_for_healthy() {
  local deadline=$((SECONDS + HEALTH_TIMEOUT))
  local fe be
  log INFO "Waiting up to ${HEALTH_TIMEOUT}s for containers to become healthy"
  while ((SECONDS < deadline)); do
    fe="$(container_health frontend)"
    be="$(container_health backend)"
    if [[ "$fe" == "healthy" && "$be" == "healthy" ]] &&
      curl -fsS --max-time 3 http://127.0.0.1:3000/health >/dev/null &&
      curl -fsS --max-time 3 http://127.0.0.1:5000/api/health >/dev/null; then
      log INFO "frontend=${fe} backend=${be}; local health endpoints OK"
      return 0
    fi
    if [[ "$fe" == "unhealthy" || "$be" == "unhealthy" || "$fe" == "exited" || "$be" == "exited" ]]; then
      log WARN "frontend=${fe} backend=${be}"
    fi
    sleep 5
  done
  die "Containers not healthy after ${HEALTH_TIMEOUT}s (frontend=${fe:-?} backend=${be:-?})"
}

valid_tag() {
  [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ && "$1" != "none" ]]
}

main() {
  if [[ $# -lt 1 || $# -gt 2 || "$1" == "-h" || "$1" == "--help" ]]; then
    usage
    exit 2
  fi

  require_cmd aws docker curl flock
  [[ -f "$COMPOSE_FILE" ]] || die "Compose file not found: ${COMPOSE_FILE}"

  # Never run two deployments on the same host at once (boot + SSM overlap).
  exec 9>"$LOCK_FILE"
  flock -w 300 9 || die "Another deployment holds ${LOCK_FILE}"

  AWS_REGION="${AWS_REGION:-$(imds_get meta-data/placement/region)}"
  INSTANCE_ID="${INSTANCE_ID:-$(imds_get meta-data/instance-id || echo unknown)}"
  export AWS_REGION INSTANCE_ID

  local fe_tag be_tag
  if [[ "$1" == "--from-ssm" ]]; then
    fe_tag="$(ssm_param "${PARAM_PREFIX}/image-tag/frontend")"
    be_tag="$(ssm_param "${PARAM_PREFIX}/image-tag/backend")"
  else
    fe_tag="$1"
    be_tag="${2:-$1}"
  fi
  valid_tag "$fe_tag" || die "Invalid frontend image tag: '${fe_tag}'"
  valid_tag "$be_tag" || die "Invalid backend image tag: '${be_tag}'"
  export FRONTEND_IMAGE_TAG="$fe_tag" BACKEND_IMAGE_TAG="$be_tag"

  ECR_REGISTRY="${ECR_REGISTRY:-$(ssm_param "${PARAM_PREFIX}/ecr-registry")}"
  export ECR_REGISTRY

  log INFO "Deploying frontend=${FRONTEND_IMAGE_TAG} backend=${BACKEND_IMAGE_TAG} on ${INSTANCE_ID} (${AWS_REGION})"

  detect_compose
  load_config_params
  load_secrets
  ecr_login

  log INFO "Pulling images"
  "${COMPOSE[@]}" pull --quiet

  # Only services whose image changed are recreated (independent deploys).
  log INFO "Applying changes (unchanged services keep running)"
  "${COMPOSE[@]}" up --detach --remove-orphans

  wait_for_healthy

  printf 'frontend=%s\nbackend=%s\n' "$FRONTEND_IMAGE_TAG" "$BACKEND_IMAGE_TAG" \
    >"${APP_DIR}/.deployed-image-tags"
  docker logout "$ECR_REGISTRY" >/dev/null 2>&1 || true

  # Keep disk usage bounded; images for older tags can be re-pulled on rollback.
  docker image prune --all --force --filter 'until=168h' >/dev/null || true

  log INFO "Deployment succeeded on ${INSTANCE_ID}: frontend=${FRONTEND_IMAGE_TAG} backend=${BACKEND_IMAGE_TAG}"
}

main "$@"
