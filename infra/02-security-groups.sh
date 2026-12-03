#!/usr/bin/env bash
#
# 02-security-groups.sh — least-privilege network access.
#
#   ALB SG : inbound 80 (and 443) from the internet
#            outbound ONLY to the app SG on 3000/5000
#   App SG : inbound 3000/5000 ONLY from the ALB SG — no SSH (port 22 closed;
#            administrators use AWS SSM Session Manager)
#            outbound 443 (AWS APIs, ECR, package repos) and 27017 (MongoDB Atlas)

set -euo pipefail
# shellcheck source=infra/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
init_script

# create_sg KEY NAME DESCRIPTION — creates an SG and strips its default egress rule
create_sg() {
  local key="$1" name="$2" description="$3" sg_id vpc_id
  vpc_id="$(state_require VPC_ID)"
  sg_id="$(state_get "$key")"
  if [[ -n "$sg_id" ]]; then
    log INFO "Security group ${name} exists: ${sg_id}"
    return
  fi
  log INFO "Creating security group ${name}"
  sg_id="$(aws ec2 create-security-group --group-name "$name" --description "$description" \
    --vpc-id "$vpc_id" --tag-specifications "$(tag_spec security-group "$name")" \
    --query 'GroupId' --output text)"
  # Remove the default allow-all egress so outbound traffic is explicit.
  aws ec2 revoke-security-group-egress --group-id "$sg_id" \
    --ip-permissions '[{"IpProtocol":"-1","IpRanges":[{"CidrIp":"0.0.0.0/0"}]}]' >/dev/null
  state_set "$key" "$sg_id"
}

# authorize DIRECTION SG_ID IP_PERMISSIONS_JSON DESCRIPTION — ignores duplicates
authorize() {
  local direction="$1" sg_id="$2" perms="$3" desc="$4" out
  if out="$(aws ec2 "authorize-security-group-${direction}" --group-id "$sg_id" \
    --ip-permissions "$perms" 2>&1)"; then
    log INFO "  + ${direction} ${desc}"
  elif [[ "$out" == *InvalidPermission.Duplicate* ]]; then
    log INFO "  = ${direction} ${desc} (already present)"
  else
    die "Failed to add ${direction} rule '${desc}' to ${sg_id}: ${out}"
  fi
}

tcp_from_cidr() {
  printf '[{"IpProtocol":"tcp","FromPort":%s,"ToPort":%s,"IpRanges":[{"CidrIp":"%s","Description":"%s"}]}]' \
    "$1" "$1" "$2" "$3"
}

tcp_from_sg() {
  printf '[{"IpProtocol":"tcp","FromPort":%s,"ToPort":%s,"UserIdGroupPairs":[{"GroupId":"%s","Description":"%s"}]}]' \
    "$1" "$1" "$2" "$3"
}

main() {
  create_sg ALB_SG_ID "${PROJECT}-alb-sg" "Poll app ALB - HTTP(S) from internet"
  create_sg APP_SG_ID "${PROJECT}-app-sg" "Poll app EC2 - app ports from ALB only, no SSH"

  local alb_sg app_sg
  alb_sg="$(state_require ALB_SG_ID)"
  app_sg="$(state_require APP_SG_ID)"

  log INFO "ALB security group rules"
  authorize ingress "$alb_sg" "$(tcp_from_cidr 80 0.0.0.0/0 'HTTP from internet')" "80 from 0.0.0.0/0"
  authorize ingress "$alb_sg" "$(tcp_from_cidr 443 0.0.0.0/0 'HTTPS from internet')" "443 from 0.0.0.0/0"
  authorize egress "$alb_sg" "$(tcp_from_sg 3000 "$app_sg" 'to frontend')" "3000 to app SG"
  authorize egress "$alb_sg" "$(tcp_from_sg 5000 "$app_sg" 'to backend')" "5000 to app SG"

  log INFO "App (EC2) security group rules"
  authorize ingress "$app_sg" "$(tcp_from_sg 3000 "$alb_sg" 'frontend from ALB only')" "3000 from ALB SG"
  authorize ingress "$app_sg" "$(tcp_from_sg 5000 "$alb_sg" 'backend from ALB only')" "5000 from ALB SG"
  authorize egress "$app_sg" "$(tcp_from_cidr 443 0.0.0.0/0 'HTTPS: AWS APIs, ECR, repos')" "443 to 0.0.0.0/0"
  authorize egress "$app_sg" "$(tcp_from_cidr 27017 0.0.0.0/0 'MongoDB Atlas')" "27017 to 0.0.0.0/0"

  # Explicitly verify there is no SSH rule.
  local ssh_rules
  # shellcheck disable=SC2016 # backticks are JMESPath literals, not shell
  ssh_rules="$(aws ec2 describe-security-groups --group-ids "$app_sg" \
    --query 'SecurityGroups[0].IpPermissions[?FromPort==`22`]' --output text)"
  [[ -z "$ssh_rules" ]] || die "Unexpected SSH ingress rule found on ${app_sg}"
  log INFO "Verified: port 22 is closed on the app security group"
}

main "$@"
