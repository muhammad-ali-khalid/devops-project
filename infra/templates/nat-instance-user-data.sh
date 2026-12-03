#!/usr/bin/env bash
#
# NAT instance bootstrap (Amazon Linux 2023, arm64). Used by infra/01-network.sh
# when NAT_MODE=instance. Turns the instance into a router for the private
# subnets: IP forwarding + source NAT (masquerade) on the primary interface.
# Follows the AWS guide "Create a NAT AMI" for Amazon Linux 2023.

set -euo pipefail
exec > >(tee -a /var/log/nat-setup.log) 2>&1
trap 'echo "NAT setup failed on line ${LINENO}" >&2' ERR

# The Elastic IP is attached a few seconds after boot: retry until the package
# repositories are reachable (up to ~5 minutes).
attempt=0
until dnf install -y iptables-services; do
  attempt=$((attempt + 1))
  if ((attempt >= 30)); then
    echo "Package repositories unreachable" >&2
    exit 1
  fi
  sleep 10
done

systemctl enable --now iptables

cat >/etc/sysctl.d/90-nat.conf <<'EOF'
net.ipv4.ip_forward = 1
EOF
sysctl --system >/dev/null

iface="$(ip -o route show default | awk '{print $5; exit}')"
iptables -t nat -A POSTROUTING -o "$iface" -j MASQUERADE
# The default iptables-services rules REJECT forwarded packets; the security
# group decides what may pass, so clear the FORWARD chain.
iptables -F FORWARD
service iptables save

echo "NAT ready on ${iface}"
