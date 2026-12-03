#!/usr/bin/env bash
#
# 99-teardown.sh — delete EVERYTHING created by infra/01-07 (reverse order) so
# nothing keeps billing (ALB, EC2, NAT and public IPv4 addresses are the main costs).
#
# Usage:  infra/99-teardown.sh            # asks for confirmation
#         ASSUME_YES=true infra/99-teardown.sh
#         KEEP_OIDC_PROVIDER=true ...     # keep the account-wide GitHub OIDC provider
#         KEEP_DATA=true ...              # keep ECR images, S3 bundles and the secret
#         KEEP_BUDGET=true ...            # keep the AWS Budget alert
#
# Resources are found by name / Project tag as well as from infra/.state, so the
# script also works if the state file was lost. Every step tolerates "not found".

set -euo pipefail
# shellcheck source=infra/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
init_script

# Run a deletion command, ignoring "does not exist" style failures.
try() {
  local out
  if ! out="$("$@" 2>&1)"; then
    if [[ "$out" =~ NotFound|NoSuch|does\ not\ exist|InvalidGroup|InvalidVpcID|InvalidSubnetID|InvalidRouteTableID|InvalidInternetGatewayID|InvalidAllocationID|InvalidVpcEndpointId|ResourceNotFound|ValidationError ]]; then
      return 0
    fi
    log WARN "$* → ${out}"
    return 1
  fi
}

find_vpc() {
  local vpc
  vpc="$(state_get VPC_ID)"
  if [[ -z "$vpc" ]]; then
    vpc="$(aws ec2 describe-vpcs --filters "Name=tag:Project,Values=${PROJECT}" \
      --query 'Vpcs[0].VpcId' --output text)"
  fi
  [[ "$vpc" == "None" ]] && vpc=""
  printf '%s' "$vpc"
}

delete_compute() {
  log INFO "Deleting Auto Scaling Group ${ASG_NAME} (terminates instances)"
  try aws autoscaling delete-auto-scaling-group --auto-scaling-group-name "$ASG_NAME" --force-delete || true
  local i
  for i in $(seq 1 60); do
    if [[ "$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
      --query 'length(AutoScalingGroups)' --output text)" == "0" ]]; then
      break
    fi
    log INFO "  waiting for ASG deletion (${i})"
    sleep 15
  done
  log INFO "Deleting launch template ${LAUNCH_TEMPLATE_NAME}"
  try aws ec2 delete-launch-template --launch-template-name "$LAUNCH_TEMPLATE_NAME" || true
}

delete_alb() {
  local alb_arn tg
  alb_arn="$(aws elbv2 describe-load-balancers --names "$ALB_NAME" \
    --query 'LoadBalancers[0].LoadBalancerArn' --output text 2>/dev/null || true)"
  if [[ -n "$alb_arn" && "$alb_arn" != "None" ]]; then
    log INFO "Deleting ALB ${ALB_NAME}"
    aws elbv2 delete-load-balancer --load-balancer-arn "$alb_arn"
    aws elbv2 wait load-balancers-deleted --load-balancer-arns "$alb_arn"
  fi
  for tg in "$TG_FRONTEND_NAME" "$TG_BACKEND_NAME"; do
    local arn
    arn="$(aws elbv2 describe-target-groups --names "$tg" \
      --query 'TargetGroups[0].TargetGroupArn' --output text 2>/dev/null || true)"
    if [[ -n "$arn" && "$arn" != "None" ]]; then
      log INFO "Deleting target group ${tg}"
      try aws elbv2 delete-target-group --target-group-arn "$arn" || true
    fi
  done
}

delete_observability() {
  log INFO "Deleting alarms, dashboard, SNS topic, log groups"
  local alarms
  alarms="$(aws cloudwatch describe-alarms --alarm-name-prefix "${PROJECT}-" \
    --query 'MetricAlarms[].AlarmName' --output text)"
  if [[ -n "$alarms" ]]; then
    # shellcheck disable=SC2086 # intentional word splitting of alarm names
    aws cloudwatch delete-alarms --alarm-names $alarms
  fi
  try aws cloudwatch delete-dashboards --dashboard-names "$DASHBOARD_NAME" || true
  try aws sns delete-topic \
    --topic-arn "arn:aws:sns:${AWS_REGION}:${AWS_ACCOUNT_ID}:${SNS_TOPIC_NAME}" || true
  local group
  for group in frontend backend deployments; do
    try aws logs delete-log-group --log-group-name "/${PROJECT}/${group}" || true
  done
}

delete_network() {
  local vpc="$1" id ids
  [[ -n "$vpc" ]] || {
    log INFO "No VPC found — skipping network teardown"
    return 0
  }
  log INFO "Tearing down network in ${vpc}"

  ids="$(aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=${vpc}" \
    --query 'VpcEndpoints[].VpcEndpointId' --output text)"
  for id in $ids; do try aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$id" >/dev/null || true; done

  ids="$(aws ec2 describe-nat-gateways --filter "Name=vpc-id,Values=${vpc}" \
    "Name=state,Values=pending,available" --query 'NatGateways[].NatGatewayId' --output text)"
  if [[ -n "$ids" ]]; then
    for id in $ids; do
      log INFO "Deleting NAT Gateway ${id}"
      aws ec2 delete-nat-gateway --nat-gateway-id "$id" >/dev/null
    done
    # shellcheck disable=SC2086 # intentional word splitting of IDs
    aws ec2 wait nat-gateway-deleted --nat-gateway-ids $ids
  fi

  ids="$(aws ec2 describe-instances --filters "Name=vpc-id,Values=${vpc}" "Name=tag:Role,Values=nat" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId' --output text)"
  if [[ -n "$ids" ]]; then
    log INFO "Terminating NAT instance(s) ${ids}"
    # shellcheck disable=SC2086 # intentional word splitting of IDs
    aws ec2 terminate-instances --instance-ids $ids >/dev/null
    # shellcheck disable=SC2086
    aws ec2 wait instance-terminated --instance-ids $ids
  fi

  ids="$(aws ec2 describe-addresses --filters "Name=tag:Project,Values=${PROJECT}" \
    --query 'Addresses[].AllocationId' --output text)"
  for id in $ids; do
    log INFO "Releasing Elastic IP ${id}"
    try aws ec2 release-address --allocation-id "$id" || true
  done

  ids="$(aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=${vpc}" \
    --query 'InternetGateways[].InternetGatewayId' --output text)"
  for id in $ids; do
    log INFO "Deleting Internet Gateway ${id}"
    try aws ec2 detach-internet-gateway --internet-gateway-id "$id" --vpc-id "$vpc" || true
    try aws ec2 delete-internet-gateway --internet-gateway-id "$id" || true
  done

  ids="$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=${vpc}" \
    --query 'Subnets[].SubnetId' --output text)"
  for id in $ids; do
    log INFO "Deleting subnet ${id}"
    try aws ec2 delete-subnet --subnet-id "$id" || true
  done

  # shellcheck disable=SC2016 # backticks are JMESPath literals, not shell
  ids="$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=${vpc}" \
    --query 'RouteTables[?length(Associations[?Main==`true`])==`0`].RouteTableId' --output text)"
  for id in $ids; do
    log INFO "Deleting route table ${id}"
    try aws ec2 delete-route-table --route-table-id "$id" || true
  done

  # Security groups reference each other: drop all rules first, then delete.
  ids="$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=${vpc}" \
    --query "SecurityGroups[?GroupName!='default'].GroupId" --output text)"
  for id in $ids; do
    local perms
    perms="$(aws ec2 describe-security-groups --group-ids "$id" --query 'SecurityGroups[0].IpPermissions' --output json)"
    [[ "$perms" == "[]" ]] || try aws ec2 revoke-security-group-ingress --group-id "$id" --ip-permissions "$perms" >/dev/null || true
    perms="$(aws ec2 describe-security-groups --group-ids "$id" --query 'SecurityGroups[0].IpPermissionsEgress' --output json)"
    [[ "$perms" == "[]" ]] || try aws ec2 revoke-security-group-egress --group-id "$id" --ip-permissions "$perms" >/dev/null || true
  done
  for id in $ids; do
    log INFO "Deleting security group ${id}"
    try aws ec2 delete-security-group --group-id "$id" || true
  done

  log INFO "Deleting VPC ${vpc}"
  try aws ec2 delete-vpc --vpc-id "$vpc" || true
}

delete_data() {
  if [[ "${KEEP_DATA:-false}" == true ]]; then
    log INFO "KEEP_DATA=true — keeping ECR repositories, S3 bucket and secret"
    return
  fi
  local repo
  for repo in "${ECR_REPO_PREFIX}-frontend" "${ECR_REPO_PREFIX}-backend"; do
    log INFO "Deleting ECR repository ${repo} (and its images)"
    try aws ecr delete-repository --repository-name "$repo" --force >/dev/null || true
  done
  if aws s3api head-bucket --bucket "$ARTIFACT_BUCKET" >/dev/null 2>&1; then
    log INFO "Emptying and deleting s3://${ARTIFACT_BUCKET}"
    aws s3 rb "s3://${ARTIFACT_BUCKET}" --force >/dev/null
  fi
  log INFO "Deleting secret ${MONGODB_SECRET_ID} (no recovery window)"
  try aws secretsmanager delete-secret --secret-id "$MONGODB_SECRET_ID" \
    --force-delete-without-recovery >/dev/null || true
}

delete_parameters() {
  local names
  names="$(aws ssm get-parameters-by-path --path "$PARAM_PREFIX" --recursive \
    --query 'Parameters[].Name' --output text)"
  if [[ -n "$names" ]]; then
    log INFO "Deleting SSM parameters under ${PARAM_PREFIX}"
    # shellcheck disable=SC2086 # intentional word splitting of parameter names
    aws ssm delete-parameters --names $names >/dev/null
  fi
}

delete_role() {
  local role="$1" policy profile
  aws iam get-role --role-name "$role" >/dev/null 2>&1 || return 0
  log INFO "Deleting IAM role ${role}"
  for policy in $(aws iam list-role-policies --role-name "$role" --query 'PolicyNames' --output text); do
    aws iam delete-role-policy --role-name "$role" --policy-name "$policy"
  done
  for policy in $(aws iam list-attached-role-policies --role-name "$role" \
    --query 'AttachedPolicies[].PolicyArn' --output text); do
    aws iam detach-role-policy --role-name "$role" --policy-arn "$policy"
  done
  for profile in $(aws iam list-instance-profiles-for-role --role-name "$role" \
    --query 'InstanceProfiles[].InstanceProfileName' --output text); do
    aws iam remove-role-from-instance-profile --instance-profile-name "$profile" --role-name "$role"
    aws iam delete-instance-profile --instance-profile-name "$profile"
  done
  aws iam delete-role --role-name "$role"
}

delete_iam() {
  delete_role "$CICD_ROLE_NAME"
  delete_role "$DEPLOY_ROLE_NAME"
  delete_role "$EC2_ROLE_NAME"
  if [[ "${KEEP_OIDC_PROVIDER:-false}" != true ]]; then
    log INFO "Deleting GitHub OIDC provider (set KEEP_OIDC_PROVIDER=true if other projects use it)"
    try aws iam delete-open-id-connect-provider --open-id-connect-provider-arn \
      "arn:aws:iam::${AWS_ACCOUNT_ID}:oidc-provider/token.actions.githubusercontent.com" || true
  fi
}

delete_budget() {
  if [[ "${KEEP_BUDGET:-false}" == true ]]; then
    log INFO "KEEP_BUDGET=true — keeping the AWS Budget"
    return
  fi
  log INFO "Deleting AWS Budget ${PROJECT}-monthly-cost"
  try aws budgets delete-budget --region us-east-1 --account-id "$AWS_ACCOUNT_ID" \
    --budget-name "${PROJECT}-monthly-cost" || true
}

main() {
  local vpc
  vpc="$(find_vpc)"
  cat >&2 <<EOF

This PERMANENTLY deletes the ${PROJECT} stack in account ${AWS_ACCOUNT_ID} (${AWS_REGION}):
  ASG + instances, launch template, ALB + target groups, alarms, dashboard,
  SNS topic, log groups, NAT instance/Gateway(s), Elastic IPs, VPC ${vpc:-<none>},
  SSM parameters, IAM roles, AWS Budget$([[ "${KEEP_DATA:-false}" == true ]] || printf ', ECR images, S3 bundles, the MongoDB secret').
EOF
  confirm "Proceed with teardown?" || die "Aborted"

  delete_compute
  delete_alb
  delete_observability
  delete_network "$vpc"
  delete_data
  delete_parameters
  delete_iam
  delete_budget

  rm -f "$STATE_FILE"
  log INFO "Teardown complete. Verify in the console (EC2, VPC, CloudWatch) and remove the GitHub secrets/variables."
}

main "$@"
