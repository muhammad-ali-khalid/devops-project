#!/usr/bin/env bash
#
# health-check.sh — operational troubleshooting for a host running the stack
# (an EC2 instance via SSM Session Manager, or a laptop running docker compose).
#
# Usage: scripts/health-check.sh [options]
#   -f, --frontend-url URL   frontend base URL   (default: http://127.0.0.1:3000)
#   -b, --backend-url URL    backend base URL    (default: http://127.0.0.1:5000)
#   -p, --project NAME       compose project     (default: poll-app)
#   -l, --logs N             show last N log lines of unhealthy containers (default: 30)
#   -q, --quiet              only print failures and the summary
#   -h, --help
#
# Local docker compose does not publish the backend port; use
#   scripts/health-check.sh --backend-url http://127.0.0.1:3000
# to reach the API through the frontend's /api proxy instead.
#
# Exit codes: 0 = all checks passed, 1 = at least one check failed, 2 = bad usage

set -euo pipefail

readonly SCRIPT_NAME="${0##*/}"

FRONTEND_URL="http://127.0.0.1:3000"
BACKEND_URL="http://127.0.0.1:5000"
PROJECT="poll-app"
LOG_LINES=30
QUIET=false
FAILURES=0
WARNINGS=0

if [[ -t 1 ]]; then
  readonly C_OK=$'\e[32m' C_FAIL=$'\e[31m' C_WARN=$'\e[33m' C_RESET=$'\e[0m'
else
  readonly C_OK='' C_FAIL='' C_WARN='' C_RESET=''
fi

ok() {
  [[ "$QUIET" == true ]] || printf '  %s[ OK ]%s %s\n' "$C_OK" "$C_RESET" "$*"
}

bad() {
  FAILURES=$((FAILURES + 1))
  printf '  %s[FAIL]%s %s\n' "$C_FAIL" "$C_RESET" "$*"
}

warn() {
  WARNINGS=$((WARNINGS + 1))
  printf '  %s[WARN]%s %s\n' "$C_WARN" "$C_RESET" "$*"
}

section() {
  [[ "$QUIET" == true ]] || printf '\n== %s ==\n' "$*"
}

on_error() {
  local exit_code=$? line_no=$1
  printf '%s: unexpected error on line %s (exit %s)\n' "$SCRIPT_NAME" "$line_no" "$exit_code" >&2
}
trap 'on_error $LINENO' ERR

usage() {
  sed -n '3,19p' "$0" | sed 's/^# \{0,1\}//'
}

parse_args() {
  while (($# > 0)); do
    case "$1" in
      -f | --frontend-url)
        FRONTEND_URL="${2:?missing value for $1}"
        shift 2
        ;;
      -b | --backend-url)
        BACKEND_URL="${2:?missing value for $1}"
        shift 2
        ;;
      -p | --project)
        PROJECT="${2:?missing value for $1}"
        shift 2
        ;;
      -l | --logs)
        LOG_LINES="${2:?missing value for $1}"
        shift 2
        ;;
      -q | --quiet)
        QUIET=true
        shift
        ;;
      -h | --help)
        usage
        exit 0
        ;;
      *)
        printf 'Unknown option: %s\n\n' "$1" >&2
        usage >&2
        exit 2
        ;;
    esac
  done
  [[ "$LOG_LINES" =~ ^[0-9]+$ ]] || {
    printf '--logs expects a number\n' >&2
    exit 2
  }
}

check_docker() {
  section "Docker engine"
  if ! command -v docker >/dev/null 2>&1; then
    bad "docker CLI not installed"
    return 1
  fi
  if docker info >/dev/null 2>&1; then
    ok "Docker daemon reachable ($(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?'))"
  else
    bad "Docker daemon not reachable (is the service running? are you root / in the docker group?)"
    return 1
  fi
}

check_containers() {
  section "Containers (compose project: ${PROJECT})"
  local rows name state health status info restarts
  rows="$(docker ps --all \
    --filter "label=com.docker.compose.project=${PROJECT}" \
    --format '{{.Names}}|{{.State}}|{{.Status}}')"

  if [[ -z "$rows" ]]; then
    bad "No containers found for project '${PROJECT}'"
    return 0
  fi

  while IFS='|' read -r name state status; do
    info="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.RestartCount}}' "$name" 2>/dev/null || echo 'unknown|0')"
    health="${info%%|*}"
    restarts="${info##*|}"
    if [[ "$restarts" =~ ^[0-9]+$ ]] && ((restarts > 3)); then
      warn "${name} has restarted ${restarts} times"
    fi
    if [[ "$state" == "running" && ("$health" == "healthy" || "$health" == "none") ]]; then
      ok "${name}: ${status}"
    elif [[ "$state" == "running" && "$health" == "starting" ]]; then
      warn "${name}: still starting (${status})"
    else
      bad "${name}: state=${state} health=${health} (${status})"
      if ((LOG_LINES > 0)); then
        printf '    --- last %s log lines ---\n' "$LOG_LINES"
        docker logs --tail "$LOG_LINES" "$name" 2>&1 | sed 's/^/    /' || true
      fi
    fi
  done <<<"$rows"
}

check_endpoint() {
  local label="$1" url="$2" expect="$3" body code
  if ! command -v curl >/dev/null 2>&1; then
    bad "curl not installed"
    return 0
  fi
  body="$(mktemp)"
  code="$(curl --silent --max-time 5 --output "$body" --write-out '%{http_code}' "$url" || true)"
  if [[ "$code" == "200" ]] && grep -q "$expect" "$body"; then
    ok "${label}: ${url} -> 200 $(head -c 120 "$body")"
  else
    bad "${label}: ${url} -> HTTP ${code:-000} $(head -c 200 "$body" 2>/dev/null)"
  fi
  rm -f "$body"
}

check_endpoints() {
  section "HTTP endpoints"
  check_endpoint "frontend /health" "${FRONTEND_URL%/}/health" '"ok"'
  check_endpoint "backend /api/health" "${BACKEND_URL%/}/api/health" '"connected"'
}

check_resources() {
  section "Host resources"
  local disk_pct
  disk_pct="$(df -P / | awk 'NR==2 {gsub("%", "", $5); print $5}')"
  if ((disk_pct >= 90)); then
    bad "Root filesystem ${disk_pct}% full (try: docker image prune -af)"
  elif ((disk_pct >= 80)); then
    warn "Root filesystem ${disk_pct}% full"
  else
    ok "Root filesystem ${disk_pct}% used"
  fi

  if [[ -r /proc/meminfo ]]; then
    local total avail used_pct
    total="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
    avail="$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo)"
    used_pct=$(((total - avail) * 100 / total))
    if ((used_pct >= 90)); then
      bad "Memory ${used_pct}% used"
    else
      ok "Memory ${used_pct}% used"
    fi
  fi

  if [[ -f /opt/poll-app/.deployed-image-tags ]]; then
    ok "Deployed image tags: $(tr '\n' ' ' </opt/poll-app/.deployed-image-tags)"
  fi
}

main() {
  parse_args "$@"
  printf 'Poll & Quick Vote health check — %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"

  if check_docker; then
    check_containers
  fi
  check_endpoints
  check_resources

  printf '\nSummary: %d failure(s), %d warning(s)\n' "$FAILURES" "$WARNINGS"
  if ((FAILURES > 0)); then
    exit 1
  fi
}

main "$@"
