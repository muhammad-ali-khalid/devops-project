#!/usr/bin/env bash
#
# 06-observability.sh — CloudWatch logs, alarms, SNS notifications and dashboard.
# Run before 07-compute.sh: the Docker awslogs driver writes into these log
# groups and does not create them.
#
#   Log groups (retention ${LOG_RETENTION_DAYS}d):
#     /poll-app/frontend, /poll-app/backend   — container stdout/stderr
#     /poll-app/deployments                   — SSM Run Command output + bootstrap log
#   SNS topic ${SNS_TOPIC_NAME} (+ optional e-mail subscription: ALERT_EMAIL)
#   Alarms → SNS:
#     poll-app-high-5xx-error-rate      (ELB+target 5xx / requests > 5% for 3 of 5 min)
#     poll-app-unhealthy-targets-{frontend,backend}  (UnHealthyHostCount ≥ 1 for 2 min)
#     poll-app-no-healthy-backend       (HealthyHostCount < 1)
#     poll-app-high-latency-p95         (TargetResponseTime p95 > 1s for 5 min)
#     poll-app-asg-high-cpu             (ASG avg CPU > 80% for 10 min)
#   Dashboard ${DASHBOARD_NAME}: request rate, errors, latency, CPU, memory, hosts.

set -euo pipefail
# shellcheck source=infra/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
init_script

ensure_log_group() {
  local name="$1" existing
  existing="$(aws logs describe-log-groups --log-group-name-prefix "$name" \
    --query "logGroups[?logGroupName=='${name}'].logGroupName | [0]" --output text)"
  if [[ -z "$existing" || "$existing" == "None" ]]; then
    aws logs create-log-group --log-group-name "$name" --tags "Project=${PROJECT}"
    log INFO "Created log group ${name}"
  fi
  aws logs put-retention-policy --log-group-name "$name" --retention-in-days "$LOG_RETENTION_DAYS"
}

ensure_sns_topic() {
  local arn
  arn="$(aws sns create-topic --name "$SNS_TOPIC_NAME" \
    --tags "Key=Project,Value=${PROJECT}" --query 'TopicArn' --output text)"
  state_set SNS_TOPIC_ARN "$arn"

  if [[ -n "$ALERT_EMAIL" ]]; then
    local subscribed
    subscribed="$(aws sns list-subscriptions-by-topic --topic-arn "$arn" \
      --query "Subscriptions[?Endpoint=='${ALERT_EMAIL}'] | length(@)" --output text)"
    if [[ "$subscribed" == "0" ]]; then
      aws sns subscribe --topic-arn "$arn" --protocol email \
        --notification-endpoint "$ALERT_EMAIL" >/dev/null
      log WARN "Subscription e-mail sent to ${ALERT_EMAIL} — click the confirmation link!"
    fi
  else
    log WARN "ALERT_EMAIL not set — alarms will publish to SNS but nobody is subscribed"
  fi
}

# Dimension values used by ALB / target group metrics: "app/<name>/<id>", "targetgroup/<name>/<id>"
resolve_dimensions() {
  local alb_arn fe_tg be_tg
  alb_arn="$(state_require ALB_ARN)"
  fe_tg="$(state_require TG_FRONTEND_ARN)"
  be_tg="$(state_require TG_BACKEND_ARN)"
  ALB_DIM="${alb_arn#*:loadbalancer/}"
  TG_FRONTEND_DIM="${fe_tg##*:}"
  TG_BACKEND_DIM="${be_tg##*:}"
  export ALB_DIM TG_FRONTEND_DIM TG_BACKEND_DIM
}

put_alarms() {
  local topic
  topic="$(state_require SNS_TOPIC_ARN)"

  log INFO "Alarm: ${PROJECT}-high-5xx-error-rate"
  aws cloudwatch put-metric-alarm \
    --alarm-name "${PROJECT}-high-5xx-error-rate" \
    --alarm-description "More than 5% of requests return 5xx (ALB + targets)" \
    --evaluation-periods 5 --datapoints-to-alarm 3 --threshold 5 \
    --comparison-operator GreaterThanThreshold --treat-missing-data notBreaching \
    --alarm-actions "$topic" --ok-actions "$topic" \
    --metrics "[
      {\"Id\":\"t5xx\",\"ReturnData\":false,\"MetricStat\":{\"Metric\":{\"Namespace\":\"AWS/ApplicationELB\",\"MetricName\":\"HTTPCode_Target_5XX_Count\",\"Dimensions\":[{\"Name\":\"LoadBalancer\",\"Value\":\"${ALB_DIM}\"}]},\"Period\":60,\"Stat\":\"Sum\"}},
      {\"Id\":\"e5xx\",\"ReturnData\":false,\"MetricStat\":{\"Metric\":{\"Namespace\":\"AWS/ApplicationELB\",\"MetricName\":\"HTTPCode_ELB_5XX_Count\",\"Dimensions\":[{\"Name\":\"LoadBalancer\",\"Value\":\"${ALB_DIM}\"}]},\"Period\":60,\"Stat\":\"Sum\"}},
      {\"Id\":\"req\",\"ReturnData\":false,\"MetricStat\":{\"Metric\":{\"Namespace\":\"AWS/ApplicationELB\",\"MetricName\":\"RequestCount\",\"Dimensions\":[{\"Name\":\"LoadBalancer\",\"Value\":\"${ALB_DIM}\"}]},\"Period\":60,\"Stat\":\"Sum\"}},
      {\"Id\":\"error_rate\",\"Label\":\"5xx error rate (%)\",\"ReturnData\":true,\"Expression\":\"IF(req > 0, 100 * (FILL(t5xx, 0) + FILL(e5xx, 0)) / req, 0)\"}
    ]"

  local svc tg_dim
  for svc in frontend backend; do
    if [[ "$svc" == frontend ]]; then tg_dim="$TG_FRONTEND_DIM"; else tg_dim="$TG_BACKEND_DIM"; fi
    log INFO "Alarm: ${PROJECT}-unhealthy-targets-${svc}"
    aws cloudwatch put-metric-alarm \
      --alarm-name "${PROJECT}-unhealthy-targets-${svc}" \
      --alarm-description "At least one ${svc} target is failing ALB health checks" \
      --namespace AWS/ApplicationELB --metric-name UnHealthyHostCount \
      --dimensions "Name=LoadBalancer,Value=${ALB_DIM}" "Name=TargetGroup,Value=${tg_dim}" \
      --statistic Maximum --period 60 --evaluation-periods 2 --datapoints-to-alarm 2 \
      --threshold 1 --comparison-operator GreaterThanOrEqualToThreshold \
      --treat-missing-data notBreaching \
      --alarm-actions "$topic" --ok-actions "$topic"
  done

  log INFO "Alarm: ${PROJECT}-no-healthy-backend"
  aws cloudwatch put-metric-alarm \
    --alarm-name "${PROJECT}-no-healthy-backend" \
    --alarm-description "No healthy backend targets — the API is down" \
    --namespace AWS/ApplicationELB --metric-name HealthyHostCount \
    --dimensions "Name=LoadBalancer,Value=${ALB_DIM}" "Name=TargetGroup,Value=${TG_BACKEND_DIM}" \
    --statistic Minimum --period 60 --evaluation-periods 2 --datapoints-to-alarm 2 \
    --threshold 1 --comparison-operator LessThanThreshold \
    --treat-missing-data breaching \
    --alarm-actions "$topic" --ok-actions "$topic"

  log INFO "Alarm: ${PROJECT}-high-latency-p95"
  aws cloudwatch put-metric-alarm \
    --alarm-name "${PROJECT}-high-latency-p95" \
    --alarm-description "p95 target response time above 1 second" \
    --namespace AWS/ApplicationELB --metric-name TargetResponseTime \
    --dimensions "Name=LoadBalancer,Value=${ALB_DIM}" \
    --extended-statistic p95 --period 60 --evaluation-periods 5 --datapoints-to-alarm 5 \
    --threshold 1 --comparison-operator GreaterThanThreshold \
    --treat-missing-data notBreaching \
    --alarm-actions "$topic" --ok-actions "$topic"

  log INFO "Alarm: ${PROJECT}-asg-high-cpu"
  aws cloudwatch put-metric-alarm \
    --alarm-name "${PROJECT}-asg-high-cpu" \
    --alarm-description "ASG average CPU above 80% for 10 minutes (scaling not keeping up?)" \
    --namespace AWS/EC2 --metric-name CPUUtilization \
    --dimensions "Name=AutoScalingGroupName,Value=${ASG_NAME}" \
    --statistic Average --period 300 --evaluation-periods 2 \
    --threshold 80 --comparison-operator GreaterThanThreshold \
    --treat-missing-data notBreaching \
    --alarm-actions "$topic" --ok-actions "$topic"
}

put_dashboard() {
  log INFO "Dashboard: ${DASHBOARD_NAME}"
  aws cloudwatch put-dashboard --dashboard-name "$DASHBOARD_NAME" \
    --dashboard-body "$(render_template "${INFRA_DIR}/templates/dashboard.json")" >/dev/null
  state_set DASHBOARD_URL \
    "https://${AWS_REGION}.console.aws.amazon.com/cloudwatch/home?region=${AWS_REGION}#dashboards/dashboard/${DASHBOARD_NAME}"
}

main() {
  ensure_log_group "/${PROJECT}/frontend"
  ensure_log_group "/${PROJECT}/backend"
  ensure_log_group "/${PROJECT}/deployments"
  ensure_sns_topic
  resolve_dimensions
  put_alarms
  put_dashboard
  log INFO "Observability ready: $(state_get DASHBOARD_URL)"
}

main "$@"
