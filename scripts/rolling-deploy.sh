#!/usr/bin/env bash
#
# rolling-deploy.sh — zero-downtime rolling deployment across the Auto Scaling
# Group, one instance at a time, using AWS SSM Run Command (no SSH).
# Services are deployed independently: pass only the service(s) to change.
#
# Used by .github/workflows/cd.yml (Stage 12 + auto-rollback) and
# .github/workflows/rollback.yml. Runs on the CI runner with the short-lived
# credentials of the *deploy* IAM role (GitHub OIDC).
#
# Usage: scripts/rolling-deploy.sh frontend=<tag> [backend=<tag>]
#        scripts/rolling-deploy.sh backend=<tag>
#        scripts/rolling-deploy.sh all=<tag>          # both services, same tag
#
# Steps:
#   0. Verify every requested image exists in ECR and the release bundle in S3.
#   1. Record the new tag(s) in SSM (${PARAM_PREFIX}/image-tag/<service>) so
#      instances launched during/after the rollout run them too.
#   2. For each InService instance:
#      a. deregister it from the target group(s) of the service(s) being
#         deployed and wait for connection draining (other instances serve);
#      b. SSM Run Command: download the release bundle, run `deploy.sh --from-ssm`
#         (Compose recreates only the containers whose image changed);
#      c. re-register and wait until the ALB reports it healthy.
# ASG HealthCheck/ReplaceUnhealthy/AZRebalance processes are suspended during the
# rollout (so the ASG doesn't replace a deliberately drained instance) and always
# resumed on exit.
#
# Environment:
#   ARTIFACT_BUCKET  (required) S3 bucket holding releases/<tag>/...
#   BUNDLE_TAG       release bundle to use (default: backend tag, else frontend tag)
#   AWS_REGION       default ap-southeast-2
#   ASG_NAME         default poll-app-asg
#   PARAM_PREFIX     default /poll-app
#   ECR_REPO_PREFIX  default poll  (repositories poll-frontend / poll-backend)
#   COMMAND_TIMEOUT  seconds per instance for the SSM command (default 600)

set -euo pipefail

readonly SCRIPT_NAME="${0##*/}"
export AWS_REGION="${AWS_REGION:-ap-southeast-2}"
export AWS_DEFAULT_REGION="$AWS_REGION"
readonly ASG_NAME="${ASG_NAME:-poll-app-asg}"
readonly PARAM_PREFIX="${PARAM_PREFIX:-/poll-app}"
readonly ECR_REPO_PREFIX="${ECR_REPO_PREFIX:-poll}"
readonly COMMAND_TIMEOUT="${COMMAND_TIMEOUT:-600}"
readonly SUSPENDED_PROCESSES=(HealthCheck ReplaceUnhealthy AZRebalance)
readonly DEPLOY_LOG_GROUP="/poll-app/deployments"

FRONTEND_TAG=""
BACKEND_TAG=""
TARGET_GROUPS=()
CURRENT_INSTANCE=""
PROCESSES_SUSPENDED=false

log() {
  local level="$1"
  shift
  printf '%s [%-5s] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$level" "$*" >&2
}

die() {
  log ERROR "$*"
  exit 1
}

usage() {
  cat >&2 <<EOF
Usage: ${SCRIPT_NAME} frontend=<tag> [backend=<tag>]
       ${SCRIPT_NAME} backend=<tag>
       ${SCRIPT_NAME} all=<tag>
EOF
}

register_instance() {
  local instance="$1" tg
  for tg in "${TARGET_GROUPS[@]}"; do
    aws elbv2 register-targets --target-group-arn "$tg" --targets "Id=${instance}"
  done
}

cleanup() {
  local exit_code=$?
  trap - EXIT
  if [[ -n "$CURRENT_INSTANCE" ]]; then
    log WARN "Re-registering ${CURRENT_INSTANCE} after interrupted deployment"
    register_instance "$CURRENT_INSTANCE" || log ERROR "Failed to re-register ${CURRENT_INSTANCE}"
  fi
  if [[ "$PROCESSES_SUSPENDED" == true ]]; then
    log INFO "Resuming ASG processes: ${SUSPENDED_PROCESSES[*]}"
    aws autoscaling resume-processes --auto-scaling-group-name "$ASG_NAME" \
      --scaling-processes "${SUSPENDED_PROCESSES[@]}" ||
      log ERROR "Failed to resume ASG processes — resume them manually!"
  fi
  exit "$exit_code"
}

on_error() {
  local exit_code=$? line_no=$1
  log ERROR "${SCRIPT_NAME} failed on line ${line_no} (exit ${exit_code})"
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

valid_tag() {
  [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]{0,127}$ && "$1" != "none" ]]
}

parse_args() {
  (($# > 0)) || {
    usage
    exit 2
  }
  local arg service tag
  for arg in "$@"; do
    case "$arg" in
      -h | --help)
        usage
        exit 0
        ;;
      *=*) ;;
      *)
        usage
        exit 2
        ;;
    esac
    service="${arg%%=*}"
    tag="${arg#*=}"
    valid_tag "$tag" || die "Invalid image tag for ${service}: '${tag}'"
    case "$service" in
      frontend) FRONTEND_TAG="$tag" ;;
      backend) BACKEND_TAG="$tag" ;;
      all)
        FRONTEND_TAG="$tag"
        BACKEND_TAG="$tag"
        ;;
      *) die "Unknown service '${service}' (expected frontend, backend or all)" ;;
    esac
  done
}

# Prints "frontend backend" style list of services being deployed.
selected_services() {
  local out=""
  [[ -n "$FRONTEND_TAG" ]] && out="frontend"
  [[ -n "$BACKEND_TAG" ]] && out="${out:+${out} }backend"
  printf '%s' "$out"
}

tag_for() {
  if [[ "$1" == frontend ]]; then printf '%s' "$FRONTEND_TAG"; else printf '%s' "$BACKEND_TAG"; fi
}

verify_artifacts() {
  local service tag
  for service in $(selected_services); do
    tag="$(tag_for "$service")"
    aws ecr describe-images --repository-name "${ECR_REPO_PREFIX}-${service}" \
      --image-ids "imageTag=${tag}" >/dev/null 2>&1 ||
      die "Image ${ECR_REPO_PREFIX}-${service}:${tag} not found in ECR"
  done
  aws s3api head-object --bucket "$ARTIFACT_BUCKET" --key "releases/${BUNDLE_TAG}/deploy.sh" >/dev/null ||
    die "Release bundle s3://${ARTIFACT_BUCKET}/releases/${BUNDLE_TAG}/ not found"
}

# Keep only the target groups of the services being deployed (matched on the
# "frontend"/"backend" part of the target group name). Falls back to all.
select_target_groups() {
  local all_text tg service
  all_text="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
    --query 'AutoScalingGroups[0].TargetGroupARNs' --output text)"
  local -a all_tgs
  read -r -a all_tgs <<<"$all_text"
  if ((${#all_tgs[@]} == 0)) || [[ "${all_tgs[0]}" == "None" ]]; then
    die "ASG ${ASG_NAME} not found or has no target groups"
  fi
  for tg in "${all_tgs[@]}"; do
    for service in $(selected_services); do
      if [[ "${tg#*:targetgroup/}" == *"-${service}-"* ]]; then
        TARGET_GROUPS+=("$tg")
      fi
    done
  done
  if ((${#TARGET_GROUPS[@]} == 0)); then
    log WARN "No target group name matches $(selected_services); draining all target groups"
    TARGET_GROUPS=("${all_tgs[@]}")
  fi
}

# Polls an SSM command invocation until it reaches a terminal state.
wait_for_command() {
  local command_id="$1" instance="$2"
  local deadline=$((SECONDS + COMMAND_TIMEOUT + 60)) status="Pending"

  while ((SECONDS < deadline)); do
    sleep 5
    status="$(aws ssm get-command-invocation --command-id "$command_id" \
      --instance-id "$instance" --query 'Status' --output text 2>/dev/null || echo Pending)"
    case "$status" in
      Success)
        log INFO "SSM command ${command_id} succeeded on ${instance}"
        return 0
        ;;
      Failed | TimedOut | Cancelled | Cancelling | Undeliverable | Terminated)
        log ERROR "SSM command ${command_id} on ${instance} finished with status ${status}"
        aws ssm get-command-invocation --command-id "$command_id" --instance-id "$instance" \
          --query '[StandardOutputContent, StandardErrorContent]' --output text >&2 || true
        return 1
        ;;
      *) ;;
    esac
  done
  log ERROR "Timed out waiting for SSM command ${command_id} on ${instance} (last status ${status})"
  return 1
}

deploy_instance() {
  local instance="$1" tg params command_id

  log INFO "[${instance}] draining from ${#TARGET_GROUPS[@]} target group(s)"
  CURRENT_INSTANCE="$instance"
  for tg in "${TARGET_GROUPS[@]}"; do
    aws elbv2 deregister-targets --target-group-arn "$tg" --targets "Id=${instance}"
  done
  for tg in "${TARGET_GROUPS[@]}"; do
    aws elbv2 wait target-deregistered --target-group-arn "$tg" --targets "Id=${instance}"
  done

  log INFO "[${instance}] running deploy.sh --from-ssm (bundle ${BUNDLE_TAG}) via SSM Run Command"
  params="$(jq -cn --arg bucket "$ARTIFACT_BUCKET" --arg bundle "$BUNDLE_TAG" \
    --arg timeout "$COMMAND_TIMEOUT" '{
    commands: [
      "set -eu",
      "install -d -m 0755 /opt/poll-app",
      ("aws s3 cp s3://" + $bucket + "/releases/" + $bundle + "/ /opt/poll-app/ --recursive --only-show-errors"),
      "chmod 0755 /opt/poll-app/*.sh",
      "/opt/poll-app/deploy.sh --from-ssm"
    ],
    executionTimeout: [$timeout]
  }')"

  command_id="$(aws ssm send-command \
    --instance-ids "$instance" \
    --document-name AWS-RunShellScript \
    --comment "poll-app deploy $(selected_services)" \
    --timeout-seconds 60 \
    --parameters "$params" \
    --cloud-watch-output-config "CloudWatchOutputEnabled=true,CloudWatchLogGroupName=${DEPLOY_LOG_GROUP}" \
    --query 'Command.CommandId' --output text)"

  wait_for_command "$command_id" "$instance" || die "[${instance}] deployment failed"

  log INFO "[${instance}] re-registering and waiting for ALB health checks"
  register_instance "$instance"
  for tg in "${TARGET_GROUPS[@]}"; do
    aws elbv2 wait target-in-service --target-group-arn "$tg" --targets "Id=${instance}" ||
      die "[${instance}] did not become healthy in target group ${tg}"
  done
  CURRENT_INSTANCE=""
  log INFO "[${instance}] healthy"
}

main() {
  parse_args "$@"
  [[ -n "${ARTIFACT_BUCKET:-}" ]] || die "ARTIFACT_BUCKET is not set"
  require_cmd aws jq
  BUNDLE_TAG="${BUNDLE_TAG:-${BACKEND_TAG:-$FRONTEND_TAG}}"
  valid_tag "$BUNDLE_TAG" || die "Invalid BUNDLE_TAG: '${BUNDLE_TAG}'"

  log INFO "Deploying: frontend=${FRONTEND_TAG:-<unchanged>} backend=${BACKEND_TAG:-<unchanged>}"
  verify_artifacts
  select_target_groups

  # Point new instances (scale-out / replacement) at the new tag(s) first.
  local service
  for service in $(selected_services); do
    aws ssm put-parameter --name "${PARAM_PREFIX}/image-tag/${service}" \
      --value "$(tag_for "$service")" --type String --overwrite >/dev/null
    log INFO "Set ${PARAM_PREFIX}/image-tag/${service}=$(tag_for "$service")"
  done
  aws ssm put-parameter --name "${PARAM_PREFIX}/bundle-tag" --value "$BUNDLE_TAG" \
    --type String --overwrite >/dev/null

  aws autoscaling suspend-processes --auto-scaling-group-name "$ASG_NAME" \
    --scaling-processes "${SUSPENDED_PROCESSES[@]}"
  PROCESSES_SUSPENDED=true

  local instances_text
  instances_text="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
    --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].InstanceId" --output text)"
  local -a instances
  read -r -a instances <<<"$instances_text"
  if ((${#instances[@]} == 0)) || [[ "${instances[0]}" == "None" ]]; then
    die "No InService instances in ${ASG_NAME}"
  fi
  if ((${#instances[@]} < 2)); then
    log WARN "Only ${#instances[@]} instance InService — the rollout will cause a brief outage"
  fi

  log INFO "Rolling $(selected_services) across ${#instances[@]} instance(s): ${instances[*]}"
  local instance
  for instance in "${instances[@]}"; do
    deploy_instance "$instance"
  done

  log INFO "Rolling deployment complete ($(selected_services))"
}

main "$@"
