#!/usr/bin/env bash
#
# EC2 user data (Amazon Linux 2023) — rendered by infra/07-compute.sh.
# Installs Docker + Compose + CloudWatch agent, then deploys the per-service image
# tags currently recorded in SSM ({{PARAM_PREFIX}}/image-tag/{frontend,backend}). No SSH keys, no secrets
# in user data: everything sensitive is fetched at runtime with the instance role.

set -euo pipefail
exec > >(tee -a /var/log/poll-app-bootstrap.log) 2>&1

REGION="{{AWS_REGION}}"
PARAM_PREFIX="{{PARAM_PREFIX}}"
COMPOSE_VERSION="{{COMPOSE_VERSION}}"
COMPOSE_SHA256="{{COMPOSE_SHA256}}"
APP_DIR="/opt/poll-app"

log() { printf '%s [bootstrap] %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*"; }
trap 'log "FAILED on line ${LINENO}"' ERR

log "Installing packages"
dnf -y -q upgrade --security || log "security upgrade skipped"
dnf -y -q install docker jq amazon-cloudwatch-agent

log "Installing Docker Compose ${COMPOSE_VERSION} (checksum verified)"
install -d -m 0755 /usr/local/lib/docker/cli-plugins
curl -fsSL -o /usr/local/lib/docker/cli-plugins/docker-compose \
  "https://github.com/docker/compose/releases/download/${COMPOSE_VERSION}/docker-compose-linux-x86_64"
echo "${COMPOSE_SHA256}  /usr/local/lib/docker/cli-plugins/docker-compose" | sha256sum --check --strict
chmod 0755 /usr/local/lib/docker/cli-plugins/docker-compose

log "Hardening and starting Docker"
install -d -m 0755 /etc/docker
cat >/etc/docker/daemon.json <<'JSON'
{
  "live-restore": true,
  "no-new-privileges": true,
  "log-driver": "local",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
JSON
systemctl enable --now docker

log "Starting CloudWatch agent (config from SSM ${PARAM_PREFIX}/cloudwatch-agent-config)"
/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a fetch-config -m ec2 \
  -c "ssm:${PARAM_PREFIX}/cloudwatch-agent-config" -s

ssm() { aws ssm get-parameter --region "$REGION" --name "$1" --query Parameter.Value --output text; }
FRONTEND_TAG="$(ssm "${PARAM_PREFIX}/image-tag/frontend")"
BACKEND_TAG="$(ssm "${PARAM_PREFIX}/image-tag/backend")"
BUNDLE_TAG="$(ssm "${PARAM_PREFIX}/bundle-tag")"
BUCKET="$(aws ssm get-parameter --region "$REGION" --name "${PARAM_PREFIX}/artifact-bucket" \
  --query Parameter.Value --output text)"

for tag in "$FRONTEND_TAG" "$BACKEND_TAG" "$BUNDLE_TAG"; do
  if [[ -z "$tag" || "$tag" == "none" ]]; then
    log "No release recorded in ${PARAM_PREFIX}/image-tag/* yet; the first CD run will deploy."
    exit 0
  fi
done

log "Fetching release bundle ${BUNDLE_TAG}"
install -d -m 0755 "$APP_DIR"
aws s3 cp "s3://${BUCKET}/releases/${BUNDLE_TAG}/" "${APP_DIR}/" --recursive --only-show-errors --region "$REGION"
chmod 0755 "${APP_DIR}"/*.sh

log "Deploying frontend=${FRONTEND_TAG} backend=${BACKEND_TAG}"
AWS_REGION="$REGION" "${APP_DIR}/deploy.sh" --from-ssm
log "Bootstrap complete"
