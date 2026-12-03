#!/usr/bin/env bash
#
# 05-alb.sh — internet-facing Application Load Balancer in the 2 public subnets.
#
#   Target group ${TG_FRONTEND_NAME}: HTTP :3000, health check GET /health
#   Target group ${TG_BACKEND_NAME} : HTTP :5000, health check GET /health
#   Listener :80  → default: frontend TG;  rule "/api/*" → backend TG
#   (If CERTIFICATE_ARN is set: listener :443 with the same routing and :80
#    redirects to HTTPS.)
#
# Deregistration delay is 30s so rolling deployments drain quickly.

set -euo pipefail
# shellcheck source=infra/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
init_script

# ensure_target_group KEY NAME PORT
ensure_target_group() {
  local key="$1" name="$2" port="$3" arn vpc_id
  vpc_id="$(state_require VPC_ID)"
  arn="$(aws elbv2 describe-target-groups --names "$name" \
    --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"
  if [[ -z "$arn" || "$arn" == "None" ]]; then
    log INFO "Creating target group ${name} (port ${port}, /health)"
    arn="$(aws elbv2 create-target-group --name "$name" --protocol HTTP --port "$port" \
      --vpc-id "$vpc_id" --target-type instance \
      --health-check-protocol HTTP --health-check-path /health \
      --health-check-interval-seconds 15 --health-check-timeout-seconds 5 \
      --healthy-threshold-count 2 --unhealthy-threshold-count 3 \
      --matcher HttpCode=200 \
      --tags "Key=Project,Value=${PROJECT}" "Key=Name,Value=${name}" \
      --query 'TargetGroups[0].TargetGroupArn' --output text)"
  else
    log INFO "Target group ${name} exists"
  fi
  aws elbv2 modify-target-group-attributes --target-group-arn "$arn" --attributes \
    Key=deregistration_delay.timeout_seconds,Value=30 \
    Key=load_balancing.algorithm.type,Value=least_outstanding_requests >/dev/null
  state_set "$key" "$arn"
}

ensure_alb() {
  local arn
  arn="$(aws elbv2 describe-load-balancers --names "$ALB_NAME" \
    --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)"
  if [[ -z "$arn" || "$arn" == "None" ]]; then
    log INFO "Creating Application Load Balancer ${ALB_NAME}"
    arn="$(aws elbv2 create-load-balancer --name "$ALB_NAME" --type application \
      --scheme internet-facing --ip-address-type ipv4 \
      --subnets "$(state_require PUBLIC_SUBNET_1)" "$(state_require PUBLIC_SUBNET_2)" \
      --security-groups "$(state_require ALB_SG_ID)" \
      --tags "Key=Project,Value=${PROJECT}" "Key=Name,Value=${ALB_NAME}" \
      --query 'LoadBalancers[0].LoadBalancerArn' --output text)"
    log INFO "Waiting for the ALB to become active"
    aws elbv2 wait load-balancer-available --load-balancer-arns "$arn"
  else
    log INFO "ALB ${ALB_NAME} exists"
  fi
  aws elbv2 modify-load-balancer-attributes --load-balancer-arn "$arn" --attributes \
    Key=routing.http.drop_invalid_header_fields.enabled,Value=true \
    Key=idle_timeout.timeout_seconds,Value=60 \
    Key=deletion_protection.enabled,Value=false >/dev/null
  state_set ALB_ARN "$arn"
  state_set ALB_DNS "$(aws elbv2 describe-load-balancers --load-balancer-arns "$arn" \
    --query 'LoadBalancers[0].DNSName' --output text)"
}

# ensure_listener KEY PORT PROTOCOL DEFAULT_ACTION_JSON [extra args...]
ensure_listener() {
  local key="$1" port="$2" protocol="$3" action="$4" arn alb_arn
  shift 4
  alb_arn="$(state_require ALB_ARN)"
  arn="$(aws elbv2 describe-listeners --load-balancer-arn "$alb_arn" \
    --query "Listeners[?Port==\`${port}\`].ListenerArn | [0]" --output text)"
  if [[ -z "$arn" || "$arn" == "None" ]]; then
    log INFO "Creating ${protocol} listener on :${port}"
    arn="$(aws elbv2 create-listener --load-balancer-arn "$alb_arn" \
      --protocol "$protocol" --port "$port" --default-actions "$action" "$@" \
      --query 'Listeners[0].ListenerArn' --output text)"
  else
    log INFO "Listener :${port} exists — updating default action"
    aws elbv2 modify-listener --listener-arn "$arn" --default-actions "$action" "$@" >/dev/null
  fi
  state_set "$key" "$arn"
}

ensure_api_rule() {
  local listener_arn="$1" backend_tg="$2" existing
  existing="$(aws elbv2 describe-rules --listener-arn "$listener_arn" \
    --query "Rules[?Priority=='10'].RuleArn | [0]" --output text)"
  if [[ -n "$existing" && "$existing" != "None" ]]; then
    log INFO "Rule /api/* → backend exists on ${listener_arn##*/}"
    return
  fi
  log INFO "Adding rule /api/* → backend target group"
  aws elbv2 create-rule --listener-arn "$listener_arn" --priority 10 \
    --conditions '[{"Field":"path-pattern","PathPatternConfig":{"Values":["/api/*","/api"]}}]' \
    --actions "[{\"Type\":\"forward\",\"TargetGroupArn\":\"${backend_tg}\"}]" >/dev/null
}

main() {
  ensure_target_group TG_FRONTEND_ARN "$TG_FRONTEND_NAME" 3000
  ensure_target_group TG_BACKEND_ARN "$TG_BACKEND_NAME" 5000
  ensure_alb

  local fe_tg be_tg forward_fe
  fe_tg="$(state_require TG_FRONTEND_ARN)"
  be_tg="$(state_require TG_BACKEND_ARN)"
  forward_fe="[{\"Type\":\"forward\",\"TargetGroupArn\":\"${fe_tg}\"}]"

  if [[ -n "$CERTIFICATE_ARN" ]]; then
    ensure_listener HTTPS_LISTENER_ARN 443 HTTPS "$forward_fe" \
      --certificates "CertificateArn=${CERTIFICATE_ARN}" \
      --ssl-policy ELBSecurityPolicy-TLS13-1-2-2021-06
    ensure_api_rule "$(state_require HTTPS_LISTENER_ARN)" "$be_tg"
    ensure_listener HTTP_LISTENER_ARN 80 HTTP \
      '[{"Type":"redirect","RedirectConfig":{"Protocol":"HTTPS","Port":"443","StatusCode":"HTTP_301"}}]'
    state_set ALB_URL "https://$(state_require ALB_DNS)"
  else
    ensure_listener HTTP_LISTENER_ARN 80 HTTP "$forward_fe"
    ensure_api_rule "$(state_require HTTP_LISTENER_ARN)" "$be_tg"
    state_set ALB_URL "http://$(state_require ALB_DNS)"
  fi

  cat >&2 <<EOF

ALB ready. Add this GitHub Actions variable:
  ALB_URL = $(state_get ALB_URL)
EOF
}

main "$@"
