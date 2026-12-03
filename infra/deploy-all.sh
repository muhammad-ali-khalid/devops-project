#!/usr/bin/env bash
#
# deploy-all.sh — run the infrastructure scripts in order.
#
#   infra/deploy-all.sh             # 00–06 (everything except compute)
#   infra/deploy-all.sh --compute   # also 07 (needs a release in ECR first)
#
# Each script is idempotent, so this can be re-run safely after a failure.

set -euo pipefail

INFRA_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly INFRA_DIR

trap 'printf "deploy-all: step failed on line %s — fix and re-run\n" "$LINENO" >&2' ERR

steps=(00-budget.sh 01-network.sh 02-security-groups.sh 03-iam.sh 04-registry-secrets.sh 05-alb.sh 06-observability.sh)
if [[ "${1:-}" == "--compute" ]]; then
  steps+=(07-compute.sh)
elif [[ $# -gt 0 ]]; then
  printf 'Usage: %s [--compute]\n' "${0##*/}" >&2
  exit 2
fi

for step in "${steps[@]}"; do
  printf '\n════════ %s ════════\n' "$step" >&2
  "${INFRA_DIR}/${step}"
done

printf '\nDone. Resource IDs: %s\n' "${INFRA_DIR}/.state/" >&2
