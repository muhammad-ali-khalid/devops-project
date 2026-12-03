#!/usr/bin/env bash
#
# 07-compute.sh — Launch Template + Auto Scaling Group in the PRIVATE subnets.
#
#   Launch Template ${LAUNCH_TEMPLATE_NAME}
#     - latest Amazon Linux 2023 AMI (from the public SSM parameter)
#     - ${INSTANCE_TYPE}, IAM instance profile, app security group, NO key pair
#     - IMDSv2 required (hop limit 1: containers cannot reach instance metadata)
#     - encrypted gp3 root volume; detailed monitoring only if DETAILED_MONITORING=true
#     - user data: templates/user-data.sh (installs Docker, deploys current tag)
#   Auto Scaling Group ${ASG_NAME}
#     - min ${ASG_MIN} / desired ${ASG_DESIRED} / max ${ASG_MAX}, spread over both AZs
#     - registered with both ALB target groups, ELB health checks
#     - target tracking: CPU ${CPU_TARGET_PERCENT}% and ${REQUESTS_PER_TARGET_PER_MIN} ALB requests/target/min
#
# Prerequisite: at least one release pushed to ECR by the CD pipeline (Stage 11),
# so new instances have something to run.
#
# Re-running applies changes; REFRESH=true also rolls instances onto the newest
# launch template version (instance refresh, launch-before-terminate).

set -euo pipefail
# shellcheck source=infra/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
init_script

readonly AMI_PARAM="/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64"

ensure_initial_image_tag() {
  local current latest_tags tag candidate
  current="$(aws ssm get-parameter --name "${PARAM_PREFIX}/image-tag/backend" \
    --query Parameter.Value --output text 2>/dev/null || echo none)"
  if [[ "$current" != "none" ]]; then
    log INFO "Instances will run the tags recorded in ${PARAM_PREFIX}/image-tag/*"
    return
  fi
  latest_tags="$(aws ecr describe-images --repository-name "${ECR_REPO_PREFIX}-backend" \
    --query 'sort_by(imageDetails,&imagePushedAt)[-1].imageTags' --output text 2>/dev/null || true)"
  tag=""
  for candidate in $latest_tags; do
    if [[ "$candidate" =~ ^[0-9a-f]{40}$ ]]; then
      tag="$candidate"
    fi
  done
  [[ -n "$tag" ]] || die "No release in ECR yet. Configure GitHub (README → 'GitHub setup'), merge to main so the CD pipeline pushes images (Stage 11), then re-run this script."
  aws s3api head-object --bucket "$ARTIFACT_BUCKET" --key "releases/${tag}/deploy.sh" >/dev/null ||
    die "Release bundle for ${tag} missing in s3://${ARTIFACT_BUCKET}/releases/"
  local param
  for param in image-tag/frontend image-tag/backend bundle-tag; do
    aws ssm put-parameter --name "${PARAM_PREFIX}/${param}" --value "$tag" --type String --overwrite >/dev/null
  done
  log INFO "Initial image tags (both services) set to latest release ${tag}"
}

ensure_launch_template() {
  local ami user_data lt_data lt_id
  [[ "$DETAILED_MONITORING" == true || "$DETAILED_MONITORING" == false ]] ||
    die "DETAILED_MONITORING must be true or false"
  ami="$(aws ssm get-parameter --name "$AMI_PARAM" --query Parameter.Value --output text)"
  log INFO "Using AMI ${ami} (Amazon Linux 2023)"

  user_data="$(render_template "${INFRA_DIR}/templates/user-data.sh" | base64 | tr -d '\n')"

  lt_data="$(printf '{
    "ImageId": "%s",
    "InstanceType": "%s",
    "IamInstanceProfile": {"Name": "%s"},
    "SecurityGroupIds": ["%s"],
    "UserData": "%s",
    "Monitoring": {"Enabled": %s},
    "MetadataOptions": {"HttpTokens": "required", "HttpPutResponseHopLimit": 1, "HttpEndpoint": "enabled"},
    "BlockDeviceMappings": [{"DeviceName": "/dev/xvda",
      "Ebs": {"VolumeSize": %s, "VolumeType": "gp3", "Encrypted": true, "DeleteOnTermination": true}}],
    "TagSpecifications": [
      {"ResourceType": "instance", "Tags": [{"Key": "Name", "Value": "%s-app"}, {"Key": "Project", "Value": "%s"}]},
      {"ResourceType": "volume", "Tags": [{"Key": "Name", "Value": "%s-app"}, {"Key": "Project", "Value": "%s"}]}
    ]
  }' "$ami" "$INSTANCE_TYPE" "$(state_require INSTANCE_PROFILE_NAME)" "$(state_require APP_SG_ID)" \
    "$user_data" "$DETAILED_MONITORING" "$ROOT_VOLUME_GB" "$PROJECT" "$PROJECT" "$PROJECT" "$PROJECT")"

  lt_id="$(aws ec2 describe-launch-templates --launch-template-names "$LAUNCH_TEMPLATE_NAME" \
    --query 'LaunchTemplates[0].LaunchTemplateId' --output text 2>/dev/null || true)"
  if [[ -z "$lt_id" || "$lt_id" == "None" ]]; then
    log INFO "Creating launch template ${LAUNCH_TEMPLATE_NAME}"
    lt_id="$(aws ec2 create-launch-template --launch-template-name "$LAUNCH_TEMPLATE_NAME" \
      --version-description "initial" --launch-template-data "$lt_data" \
      --tag-specifications "$(tag_spec launch-template "$LAUNCH_TEMPLATE_NAME")" \
      --query 'LaunchTemplate.LaunchTemplateId' --output text)"
  else
    local version
    version="$(aws ec2 create-launch-template-version --launch-template-id "$lt_id" \
      --version-description "updated $(date -u '+%Y-%m-%dT%H:%MZ')" \
      --launch-template-data "$lt_data" \
      --query 'LaunchTemplateVersion.VersionNumber' --output text)"
    aws ec2 modify-launch-template --launch-template-id "$lt_id" --default-version "$version" >/dev/null
    log INFO "Launch template ${LAUNCH_TEMPLATE_NAME} updated to version ${version}"
  fi
  state_set LAUNCH_TEMPLATE_ID "$lt_id"
}

ensure_asg() {
  local subnets exists
  subnets="$(state_require PRIVATE_SUBNET_1),$(state_require PRIVATE_SUBNET_2)"
  exists="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG_NAME" \
    --query 'length(AutoScalingGroups)' --output text)"

  if [[ "$exists" == "0" ]]; then
    log INFO "Creating Auto Scaling Group ${ASG_NAME} (${ASG_MIN}/${ASG_DESIRED}/${ASG_MAX}) in private subnets"
    aws autoscaling create-auto-scaling-group \
      --auto-scaling-group-name "$ASG_NAME" \
      --launch-template "LaunchTemplateName=${LAUNCH_TEMPLATE_NAME},Version=\$Default" \
      --min-size "$ASG_MIN" --max-size "$ASG_MAX" --desired-capacity "$ASG_DESIRED" \
      --vpc-zone-identifier "$subnets" \
      --target-group-arns "$(state_require TG_FRONTEND_ARN)" "$(state_require TG_BACKEND_ARN)" \
      --health-check-type ELB --health-check-grace-period 300 \
      --default-instance-warmup 180 \
      --tags "Key=Project,Value=${PROJECT},PropagateAtLaunch=true" \
      "Key=Name,Value=${PROJECT}-app,PropagateAtLaunch=true"
  else
    log INFO "Updating Auto Scaling Group ${ASG_NAME}"
    aws autoscaling update-auto-scaling-group \
      --auto-scaling-group-name "$ASG_NAME" \
      --launch-template "LaunchTemplateName=${LAUNCH_TEMPLATE_NAME},Version=\$Default" \
      --min-size "$ASG_MIN" --max-size "$ASG_MAX" \
      --vpc-zone-identifier "$subnets" \
      --health-check-type ELB --health-check-grace-period 300
  fi

  aws autoscaling enable-metrics-collection --auto-scaling-group-name "$ASG_NAME" --granularity 1Minute
  state_set ASG_NAME "$ASG_NAME"
}

ensure_scaling_policies() {
  local alb_arn tg_arn resource_label
  alb_arn="$(state_require ALB_ARN)"
  tg_arn="$(state_require TG_BACKEND_ARN)"
  resource_label="${alb_arn#*:loadbalancer/}/${tg_arn##*:}"

  log INFO "Target tracking: average CPU ${CPU_TARGET_PERCENT}%"
  aws autoscaling put-scaling-policy --auto-scaling-group-name "$ASG_NAME" \
    --policy-name "${PROJECT}-cpu-target-tracking" --policy-type TargetTrackingScaling \
    --target-tracking-configuration "{
      \"PredefinedMetricSpecification\": {\"PredefinedMetricType\": \"ASGAverageCPUUtilization\"},
      \"TargetValue\": ${CPU_TARGET_PERCENT}
    }" >/dev/null

  log INFO "Target tracking: ${REQUESTS_PER_TARGET_PER_MIN} requests per target per minute"
  aws autoscaling put-scaling-policy --auto-scaling-group-name "$ASG_NAME" \
    --policy-name "${PROJECT}-requests-target-tracking" --policy-type TargetTrackingScaling \
    --target-tracking-configuration "{
      \"PredefinedMetricSpecification\": {
        \"PredefinedMetricType\": \"ALBRequestCountPerTarget\",
        \"ResourceLabel\": \"${resource_label}\"
      },
      \"TargetValue\": ${REQUESTS_PER_TARGET_PER_MIN}
    }" >/dev/null
}

maybe_refresh() {
  [[ "${REFRESH:-false}" == true ]] || return 0
  log INFO "Starting instance refresh (launch new instances before terminating old ones)"
  aws autoscaling start-instance-refresh --auto-scaling-group-name "$ASG_NAME" \
    --preferences '{"MinHealthyPercentage":100,"MaxHealthyPercentage":200,"InstanceWarmup":180,"SkipMatching":true}' \
    --query InstanceRefreshId --output text
}

wait_for_healthy_targets() {
  local tg deadline healthy
  tg="$(state_require TG_BACKEND_ARN)"
  deadline=$((SECONDS + 900))
  log INFO "Waiting (up to 15 min) for ${ASG_MIN} healthy backend targets"
  while ((SECONDS < deadline)); do
    healthy="$(aws elbv2 describe-target-health --target-group-arn "$tg" \
      --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)"
    if ((healthy >= ASG_MIN)); then
      log INFO "${healthy} healthy backend target(s)"
      return 0
    fi
    log INFO "  ${healthy}/${ASG_MIN} healthy — waiting"
    sleep 20
  done
  log WARN "Targets not healthy yet. Check CloudWatch log group /${PROJECT}/deployments (bootstrap) or use SSM Session Manager."
}

main() {
  ensure_initial_image_tag
  ensure_launch_template
  ensure_asg
  ensure_scaling_policies
  maybe_refresh
  wait_for_healthy_targets
  log INFO "Application URL: $(state_get ALB_URL)"
}

main "$@"
