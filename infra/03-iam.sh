#!/usr/bin/env bash
#
# 03-iam.sh — three separate least-privilege IAM roles (no static access keys).
#
#   1. GitHub OIDC identity provider (token.actions.githubusercontent.com)
#   2. CI/CD role   (${CICD_ROLE_NAME})   — assumable ONLY from refs/heads/main of
#      ${GITHUB_REPO}; pushes images to the two ECR repos, uploads release bundles,
#      records the previous image tag.            policies/cicd-policy.json
#   3. Deploy role  (${DEPLOY_ROLE_NAME}) — assumable ONLY by jobs bound to the
#      GitHub Environment "${GITHUB_DEPLOY_ENVIRONMENT}"; SSM Run Command on
#      project-tagged instances, drain/register ALB targets.  policies/deploy-policy.json
#   4. EC2 role + instance profile (${EC2_ROLE_NAME}) — pull images, read the Mongo
#      secret + /poll-app/* parameters, ship logs/metrics, SSM Session Manager.
#                                                  policies/ec2-instance-policy.json
#
# Policy JSON lives in infra/policies/ with {{PLACEHOLDERS}} rendered at run time.
# Re-running updates the inline policies and trust policies in place.

set -euo pipefail
# shellcheck source=infra/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
init_script

readonly OIDC_URL="token.actions.githubusercontent.com"
POLICY_DIR="${INFRA_DIR}/policies"
readonly POLICY_DIR

ensure_oidc_provider() {
  local arn="arn:aws:iam::${AWS_ACCOUNT_ID}:oidc-provider/${OIDC_URL}"
  if aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$arn" >/dev/null 2>&1; then
    log INFO "GitHub OIDC provider exists"
  else
    log INFO "Creating GitHub OIDC provider"
    # AWS validates GitHub's certificate via its own trusted CA library; the
    # thumbprint is still accepted for backwards compatibility.
    aws iam create-open-id-connect-provider \
      --url "https://${OIDC_URL}" \
      --client-id-list sts.amazonaws.com \
      --thumbprint-list 6938fd4d98bab03faadb97b34396831e3780aea1 \
      --tags "Key=Project,Value=${PROJECT}" >/dev/null
  fi
  state_set OIDC_PROVIDER_ARN "$arn"
}

# ensure_role ROLE_NAME TRUST_TEMPLATE POLICY_TEMPLATE DESCRIPTION STATE_KEY
ensure_role() {
  local role="$1" trust_tpl="$2" policy_tpl="$3" description="$4" key="$5"
  local trust policy arn

  trust="$(render_template "${POLICY_DIR}/${trust_tpl}")"
  policy="$(render_template "${POLICY_DIR}/${policy_tpl}")"

  if aws iam get-role --role-name "$role" >/dev/null 2>&1; then
    log INFO "Role ${role} exists — updating trust policy"
    aws iam update-assume-role-policy --role-name "$role" --policy-document "$trust"
  else
    log INFO "Creating role ${role}"
    aws iam create-role --role-name "$role" --description "$description" \
      --assume-role-policy-document "$trust" --max-session-duration 3600 \
      --tags "Key=Project,Value=${PROJECT}" >/dev/null
  fi
  aws iam put-role-policy --role-name "$role" --policy-name "${role}-policy" \
    --policy-document "$policy"
  arn="$(aws iam get-role --role-name "$role" --query 'Role.Arn' --output text)"
  state_set "$key" "$arn"
}

ensure_instance_profile() {
  local profile="${EC2_ROLE_NAME}-profile" attached
  if ! aws iam get-instance-profile --instance-profile-name "$profile" >/dev/null 2>&1; then
    log INFO "Creating instance profile ${profile}"
    aws iam create-instance-profile --instance-profile-name "$profile" \
      --tags "Key=Project,Value=${PROJECT}" >/dev/null
  fi
  attached="$(aws iam get-instance-profile --instance-profile-name "$profile" \
    --query 'InstanceProfile.Roles[].RoleName' --output text)"
  if [[ "$attached" != *"$EC2_ROLE_NAME"* ]]; then
    aws iam add-role-to-instance-profile --instance-profile-name "$profile" --role-name "$EC2_ROLE_NAME"
    log INFO "Waiting for instance profile to propagate"
    sleep 10
  fi
  state_set INSTANCE_PROFILE_NAME "$profile"
}

main() {
  export ASG_NAME TG_FRONTEND_NAME TG_BACKEND_NAME

  ensure_oidc_provider

  ensure_role "$CICD_ROLE_NAME" github-oidc-trust-cicd.json cicd-policy.json \
    "GitHub Actions CI/CD (main branch): push images to ECR" CICD_ROLE_ARN

  ensure_role "$DEPLOY_ROLE_NAME" github-oidc-trust-deploy.json deploy-policy.json \
    "GitHub Actions deploy (production environment): SSM rolling deploy" DEPLOY_ROLE_ARN

  ensure_role "$EC2_ROLE_NAME" ec2-trust.json ec2-instance-policy.json \
    "Poll app EC2 instances: pull images, read config/secrets, ship logs" EC2_ROLE_ARN
  # AWS-managed baseline for the SSM agent (Session Manager + Run Command).
  aws iam attach-role-policy --role-name "$EC2_ROLE_NAME" \
    --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
  ensure_instance_profile

  cat >&2 <<EOF

Add these to GitHub → Settings → Secrets and variables → Actions → Secrets:
  AWS_CICD_ROLE_ARN   = $(state_get CICD_ROLE_ARN)
  AWS_DEPLOY_ROLE_ARN = $(state_get DEPLOY_ROLE_ARN)
(and create the GitHub Environment "${GITHUB_DEPLOY_ENVIRONMENT}" — see README).
EOF
}

main "$@"
