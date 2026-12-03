#!/usr/bin/env bash
#
# 04-registry-secrets.sh — artefact storage and runtime configuration.
#
#   * ECR repositories poll-frontend / poll-backend
#       - tag immutability ON, scan-on-push ON, AES-256 encryption
#       - lifecycle: expire untagged after 7 days, keep the newest 50 images
#   * S3 bucket for release bundles (deploy.sh + docker-compose.prod.yml per tag)
#       - all public access blocked, SSE-S3, TLS-only bucket policy
#   * Secrets Manager secret  ${MONGODB_SECRET_ID}  (MongoDB connection string)
#       - value is read from the MONGODB_URI env var or prompted for (hidden input);
#         it is never written to disk, Git, or this script's output
#   * SSM Parameter Store
#       ${PARAM_PREFIX}/ecr-registry, /artifact-bucket, /bundle-tag,
#       /image-tag/{frontend,backend}, /prev-image-tag/{frontend,backend},
#       /config/POLL_TTL_DAYS, /cloudwatch-agent-config
#
# To replace the stored MongoDB URI later, re-run this script with the
# environment variable ROTATE_SECRET set to true.

set -euo pipefail
# shellcheck source=infra/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
init_script

ensure_ecr_repo() {
  local repo="$1"
  if aws ecr describe-repositories --repository-names "$repo" >/dev/null 2>&1; then
    log INFO "ECR repository ${repo} exists — enforcing settings"
    aws ecr put-image-tag-mutability --repository-name "$repo" --image-tag-mutability IMMUTABLE >/dev/null
    aws ecr put-image-scanning-configuration --repository-name "$repo" \
      --image-scanning-configuration scanOnPush=true >/dev/null
  else
    log INFO "Creating ECR repository ${repo} (immutable tags, scan on push)"
    aws ecr create-repository --repository-name "$repo" \
      --image-tag-mutability IMMUTABLE \
      --image-scanning-configuration scanOnPush=true \
      --encryption-configuration encryptionType=AES256 \
      --tags "Key=Project,Value=${PROJECT}" >/dev/null
  fi
  aws ecr put-lifecycle-policy --repository-name "$repo" --lifecycle-policy-text '{
    "rules": [
      {"rulePriority": 1, "description": "Expire untagged images after 7 days",
       "selection": {"tagStatus": "untagged", "countType": "sinceImagePushed", "countUnit": "days", "countNumber": 7},
       "action": {"type": "expire"}},
      {"rulePriority": 2, "description": "Keep the newest 50 images",
       "selection": {"tagStatus": "any", "countType": "imageCountMoreThan", "countNumber": 50},
       "action": {"type": "expire"}}
    ]}' >/dev/null
  state_set "ECR_REPO_${repo//-/_}" "${ECR_REGISTRY}/${repo}"
}

ensure_bucket() {
  local bucket="$ARTIFACT_BUCKET"
  if aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1; then
    log INFO "S3 bucket ${bucket} exists — enforcing settings"
  else
    log INFO "Creating S3 bucket ${bucket}"
    aws s3api create-bucket --bucket "$bucket" \
      --create-bucket-configuration "LocationConstraint=${AWS_REGION}" >/dev/null
  fi
  aws s3api put-public-access-block --bucket "$bucket" --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws s3api put-bucket-encryption --bucket "$bucket" --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}'
  aws s3api put-bucket-policy --bucket "$bucket" --policy "{
    \"Version\": \"2012-10-17\",
    \"Statement\": [{
      \"Sid\": \"DenyInsecureTransport\", \"Effect\": \"Deny\", \"Principal\": \"*\",
      \"Action\": \"s3:*\",
      \"Resource\": [\"arn:aws:s3:::${bucket}\", \"arn:aws:s3:::${bucket}/*\"],
      \"Condition\": {\"Bool\": {\"aws:SecureTransport\": \"false\"}}
    }]}"
  aws s3api put-bucket-tagging --bucket "$bucket" \
    --tagging "TagSet=[{Key=Project,Value=${PROJECT}}]"
  state_set ARTIFACT_BUCKET "$bucket"
}

ensure_secret() {
  local secret_arn uri
  secret_arn="$(aws secretsmanager describe-secret --secret-id "$MONGODB_SECRET_ID" \
    --query 'ARN' --output text 2>/dev/null || true)"

  if [[ -n "$secret_arn" && "${ROTATE_SECRET:-false}" != true ]]; then
    log INFO "Secret ${MONGODB_SECRET_ID} exists (set ROTATE_SECRET=true to replace its value)"
    state_set MONGODB_SECRET_ARN "$secret_arn"
    return
  fi

  uri="${MONGODB_URI:-}"
  if [[ -z "$uri" ]]; then
    [[ -t 0 ]] || die "Set MONGODB_URI or run interactively to enter the MongoDB connection string"
    read -r -s -p "MongoDB connection string (input hidden): " uri
    printf '\n' >&2
  fi
  [[ "$uri" =~ ^mongodb(\+srv)?:// ]] || die "Value does not look like a MongoDB URI"

  if [[ -n "$secret_arn" ]]; then
    log INFO "Updating value of secret ${MONGODB_SECRET_ID}"
    # Value is piped via stdin so it never appears in the process list.
    printf '%s' "$uri" | aws secretsmanager put-secret-value --secret-id "$MONGODB_SECRET_ID" \
      --secret-string file:///dev/stdin >/dev/null
  else
    log INFO "Creating secret ${MONGODB_SECRET_ID}"
    secret_arn="$(printf '%s' "$uri" | aws secretsmanager create-secret --name "$MONGODB_SECRET_ID" \
      --description "MongoDB connection string for ${PROJECT}" \
      --secret-string file:///dev/stdin --tags "Key=Project,Value=${PROJECT}" \
      --query 'ARN' --output text)"
  fi
  unset uri MONGODB_URI
  state_set MONGODB_SECRET_ARN "$secret_arn"
}

# put_param NAME VALUE [only-if-missing]
put_param() {
  local name="$1" value="$2" mode="${3:-overwrite}"
  if [[ "$mode" == "only-if-missing" ]] &&
    aws ssm get-parameter --name "$name" >/dev/null 2>&1; then
    log INFO "Parameter ${name} exists — leaving it unchanged"
    return
  fi
  aws ssm put-parameter --name "$name" --value "$value" --type String --overwrite \
    --tier Standard >/dev/null
  log INFO "Parameter ${name} set"
}

main() {
  ensure_ecr_repo "${ECR_REPO_PREFIX}-frontend"
  ensure_ecr_repo "${ECR_REPO_PREFIX}-backend"
  ensure_bucket
  ensure_secret

  put_param "${PARAM_PREFIX}/ecr-registry" "$ECR_REGISTRY"
  put_param "${PARAM_PREFIX}/artifact-bucket" "$ARTIFACT_BUCKET"
  local service
  for service in frontend backend; do
    put_param "${PARAM_PREFIX}/image-tag/${service}" none only-if-missing
    put_param "${PARAM_PREFIX}/prev-image-tag/${service}" none only-if-missing
  done
  put_param "${PARAM_PREFIX}/bundle-tag" none only-if-missing
  put_param "${PARAM_PREFIX}/config/POLL_TTL_DAYS" "$POLL_TTL_DAYS"
  put_param "${PARAM_PREFIX}/cloudwatch-agent-config" \
    "$(render_template "${INFRA_DIR}/templates/cloudwatch-agent.json")"

  cat >&2 <<EOF

Add these to GitHub → Settings → Secrets and variables → Actions → Variables:
  ARTIFACT_BUCKET = ${ARTIFACT_BUCKET}
  ASG_NAME        = ${ASG_NAME}
EOF
}

main "$@"
