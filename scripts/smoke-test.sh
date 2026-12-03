#!/usr/bin/env bash
#
# smoke-test.sh — post-deployment smoke test against the live ALB.
#
# Usage:   scripts/smoke-test.sh <base-url>
# Example: scripts/smoke-test.sh http://poll-app-alb-123456.ap-southeast-2.elb.amazonaws.com
#
# Checks (any failure => non-zero exit, which triggers the automatic rollback
# in Stage 12 of the CD pipeline):
#   1. GET  /health         (frontend via ALB)  — retried with exponential backoff
#   2. GET  /api/health     (backend + MongoDB) — retried with exponential backoff
#   3. GET  /               serves the HTML app
#   4. POST /api/polls      creates a throw-away poll
#   5. POST /api/polls/:slug/vote  casts a vote
#   6. GET  /api/polls/:slug?token= confirms the vote count went up by exactly 1
#   7. DELETE /api/polls/:slug      cleans up the test poll (also done on exit)
#
# Environment overrides:
#   SMOKE_MAX_ATTEMPTS   retries for the health endpoints   (default 10)
#   SMOKE_INITIAL_DELAY  first backoff delay in seconds      (default 2)
#   SMOKE_MAX_DELAY      backoff cap in seconds              (default 30)
#   SMOKE_CURL_TIMEOUT   per-request timeout in seconds      (default 10)
#
# Requires: curl, jq

set -euo pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly MAX_ATTEMPTS="${SMOKE_MAX_ATTEMPTS:-10}"
readonly INITIAL_DELAY="${SMOKE_INITIAL_DELAY:-2}"
readonly MAX_DELAY="${SMOKE_MAX_DELAY:-30}"
readonly CURL_TIMEOUT="${SMOKE_CURL_TIMEOUT:-10}"

BASE_URL=""
POLL_SLUG=""
CREATOR_TOKEN=""
TMP_DIR=""
FAILURES=0
PASSES=0

log() {
  local level="$1"
  shift
  printf '%s [%-5s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$level" "$*" >&2
}

die() {
  log ERROR "$*"
  exit 1
}

pass() {
  PASSES=$((PASSES + 1))
  log PASS "$*"
}

fail() {
  FAILURES=$((FAILURES + 1))
  log FAIL "$*"
}

usage() {
  cat >&2 <<EOF
Usage: ${SCRIPT_NAME} <base-url>

Runs post-deployment smoke tests against the Poll & Quick Vote app.
Example: ${SCRIPT_NAME} http://my-alb-123.ap-southeast-2.elb.amazonaws.com
EOF
}

# Best-effort removal of the test poll so smoke runs don't pollute production.
delete_test_poll() {
  if [[ -n "$POLL_SLUG" && -n "$CREATOR_TOKEN" ]]; then
    local payload status
    payload="$(jq -cn --arg token "$CREATOR_TOKEN" '{token: $token}')"
    status="$(http_request DELETE "/api/polls/${POLL_SLUG}" "$payload" || true)"
    if [[ "$status" == "200" ]]; then
      log INFO "Cleaned up test poll ${POLL_SLUG}"
    else
      log WARN "Could not delete test poll ${POLL_SLUG} (HTTP ${status:-n/a})"
    fi
    POLL_SLUG=""
  fi
}

cleanup() {
  local exit_code=$?
  trap - EXIT
  delete_test_poll || true
  [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf "$TMP_DIR"
  exit "$exit_code"
}

on_error() {
  local exit_code=$? line_no=$1
  log ERROR "Unexpected error on line ${line_no} (exit code ${exit_code})"
}

trap cleanup EXIT
trap 'on_error $LINENO' ERR
trap 'log ERROR "Interrupted"; exit 130' INT TERM

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "Required command not found: ${cmd}"
  done
}

# http_request METHOD PATH [JSON_BODY]
# Writes the response body to $TMP_DIR/body and prints the HTTP status code.
# Prints 000 when the connection itself fails.
http_request() {
  local method="$1" path="$2" body="${3:-}"
  local -a args=(
    --silent --show-error
    --max-time "$CURL_TIMEOUT"
    --output "${TMP_DIR}/body"
    --write-out '%{http_code}'
    --request "$method"
    --header 'Accept: application/json'
  )
  if [[ -n "$body" ]]; then
    args+=(--header 'Content-Type: application/json' --data "$body")
  fi
  local code
  if ! code="$(curl "${args[@]}" "${BASE_URL}${path}" 2>"${TMP_DIR}/curl.err")"; then
    code="000"
  fi
  printf '%s' "$code"
}

response_body() {
  cat "${TMP_DIR}/body" 2>/dev/null || true
}

# wait_for_endpoint PATH JQ_FILTER DESCRIPTION
# Polls PATH until it returns HTTP 200 and the body satisfies JQ_FILTER,
# backing off exponentially (INITIAL_DELAY, x2, capped at MAX_DELAY).
wait_for_endpoint() {
  local path="$1" filter="$2" description="$3"
  local attempt=1 delay="$INITIAL_DELAY" status

  while ((attempt <= MAX_ATTEMPTS)); do
    status="$(http_request GET "$path")"
    if [[ "$status" == "200" ]] && response_body | jq -e "$filter" >/dev/null 2>&1; then
      pass "${description}: GET ${path} -> 200 (attempt ${attempt}/${MAX_ATTEMPTS})"
      return 0
    fi
    if ((attempt == MAX_ATTEMPTS)); then
      break
    fi
    log WARN "${description}: GET ${path} -> HTTP ${status} (attempt ${attempt}/${MAX_ATTEMPTS}); retrying in ${delay}s"
    sleep "$delay"
    delay=$((delay * 2))
    if ((delay > MAX_DELAY)); then
      delay="$MAX_DELAY"
    fi
    attempt=$((attempt + 1))
  done

  fail "${description}: ${path} not healthy after ${MAX_ATTEMPTS} attempts. Last body: $(response_body | head -c 300)"
  return 1
}

check_homepage() {
  local status
  status="$(http_request GET /)"
  if [[ "$status" == "200" ]] && grep -qi '<html' "${TMP_DIR}/body"; then
    pass "Frontend: GET / serves HTML"
  else
    fail "Frontend: GET / returned HTTP ${status} or non-HTML body"
  fi
}

create_poll() {
  local payload status
  payload="$(jq -cn --arg q "Smoke test $(date -u '+%Y%m%dT%H%M%SZ')?" \
    '{question: $q, options: ["Yes", "No"]}')"
  status="$(http_request POST /api/polls "$payload")"
  if [[ "$status" != "201" ]]; then
    fail "Create poll: POST /api/polls -> HTTP ${status}: $(response_body | head -c 300)"
    return 1
  fi
  POLL_SLUG="$(response_body | jq -r '.slug // empty')"
  CREATOR_TOKEN="$(response_body | jq -r '.creatorToken // empty')"
  if [[ -z "$POLL_SLUG" || -z "$CREATOR_TOKEN" ]]; then
    fail "Create poll: response missing slug/creatorToken"
    return 1
  fi
  pass "Create poll: POST /api/polls -> 201 (slug ${POLL_SLUG})"
}

# Prints "<totalVotes> <votes for option 0>" for the test poll.
read_vote_counts() {
  local status
  status="$(http_request GET "/api/polls/${POLL_SLUG}?token=${CREATOR_TOKEN}")"
  if [[ "$status" != "200" ]]; then
    log ERROR "GET /api/polls/${POLL_SLUG} -> HTTP ${status}"
    return 1
  fi
  response_body | jq -r '"\(.totalVotes) \(.options[0].votes)"'
}

vote_and_verify() {
  local before after total_before opt_before total_after opt_after payload status

  if ! before="$(read_vote_counts)"; then
    fail "Read poll before vote failed"
    return 1
  fi
  read -r total_before opt_before <<<"$before"

  payload='{"optionIndex":0}'
  status="$(http_request POST "/api/polls/${POLL_SLUG}/vote" "$payload")"
  if [[ "$status" != "200" ]]; then
    fail "Vote: POST /api/polls/${POLL_SLUG}/vote -> HTTP ${status}: $(response_body | head -c 300)"
    return 1
  fi
  pass "Vote: POST /api/polls/${POLL_SLUG}/vote -> 200"

  if ! after="$(read_vote_counts)"; then
    fail "Read poll after vote failed"
    return 1
  fi
  read -r total_after opt_after <<<"$after"

  local n
  for n in "$total_before" "$opt_before" "$total_after" "$opt_after"; do
    if [[ ! "$n" =~ ^[0-9]+$ ]]; then
      fail "Unexpected vote count value '${n}' in API response"
      return 1
    fi
  done

  if ((total_after == total_before + 1 && opt_after == opt_before + 1)); then
    pass "Vote count incremented: totalVotes ${total_before} -> ${total_after}, option[0] ${opt_before} -> ${opt_after}"
  else
    fail "Vote count NOT incremented correctly: totalVotes ${total_before} -> ${total_after}, option[0] ${opt_before} -> ${opt_after}"
    return 1
  fi
}

main() {
  if [[ $# -ne 1 || "$1" == "-h" || "$1" == "--help" ]]; then
    usage
    exit 2
  fi

  BASE_URL="${1%/}"
  [[ "$BASE_URL" =~ ^https?:// ]] || die "Base URL must start with http:// or https:// (got '${BASE_URL}')"

  require_cmd curl jq
  TMP_DIR="$(mktemp -d)"

  log INFO "Running smoke tests against ${BASE_URL}"

  wait_for_endpoint /health '.status == "ok"' "Frontend health" || true
  wait_for_endpoint /api/health '.status == "ok" and .db == "connected"' "Backend health" || true

  if ((FAILURES > 0)); then
    die "Health checks failed (${FAILURES}); skipping functional checks"
  fi

  check_homepage
  if create_poll; then
    vote_and_verify || true
    delete_test_poll
  fi

  log INFO "Summary: ${PASSES} passed, ${FAILURES} failed"
  if ((FAILURES > 0)); then
    die "Smoke tests FAILED"
  fi
  log INFO "All smoke tests passed"
}

main "$@"
