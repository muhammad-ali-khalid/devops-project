#!/usr/bin/env bash
#
# 01-network.sh — VPC spanning 2 Availability Zones.
#
#   VPC 10.20.0.0/16
#   ├─ AZ a: public 10.20.0.0/24  (ALB, NAT)   private 10.20.10.0/24 (EC2)
#   └─ AZ b: public 10.20.1.0/24  (ALB[, NAT]) private 10.20.11.0/24 (EC2)
#   Internet Gateway → public route table (0.0.0.0/0 → IGW)
#   NAT              → private route table per AZ (0.0.0.0/0 → NAT)
#     NAT_MODE=instance (default): t4g.micro NAT instance + Elastic IP, ~US$0.26/day
#     NAT_MODE=gateway:            managed NAT Gateway + Elastic IP,   ~US$1.42/day
#   S3 Gateway endpoint on the private route tables (free; ECR layers come from S3)
#
# Idempotent: IDs are recorded in infra/.state and existing resources are skipped.

set -euo pipefail
# shellcheck source=infra/lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
init_script

readonly NAT_AMI_PARAM="/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64"

create_vpc() {
  local vpc_id
  vpc_id="$(state_get VPC_ID)"
  if [[ -n "$vpc_id" ]]; then
    log INFO "VPC exists: ${vpc_id}"
    return
  fi
  log INFO "Creating VPC ${VPC_CIDR}"
  vpc_id="$(aws ec2 create-vpc --cidr-block "$VPC_CIDR" \
    --tag-specifications "$(tag_spec vpc "${PROJECT}-vpc")" \
    --query 'Vpc.VpcId' --output text)"
  aws ec2 wait vpc-available --vpc-ids "$vpc_id"
  aws ec2 modify-vpc-attribute --vpc-id "$vpc_id" --enable-dns-support '{"Value":true}'
  aws ec2 modify-vpc-attribute --vpc-id "$vpc_id" --enable-dns-hostnames '{"Value":true}'
  state_set VPC_ID "$vpc_id"
}

create_igw() {
  local igw_id vpc_id
  vpc_id="$(state_require VPC_ID)"
  igw_id="$(state_get IGW_ID)"
  if [[ -n "$igw_id" ]]; then
    log INFO "Internet Gateway exists: ${igw_id}"
    return
  fi
  log INFO "Creating Internet Gateway"
  igw_id="$(aws ec2 create-internet-gateway \
    --tag-specifications "$(tag_spec internet-gateway "${PROJECT}-igw")" \
    --query 'InternetGateway.InternetGatewayId' --output text)"
  aws ec2 attach-internet-gateway --internet-gateway-id "$igw_id" --vpc-id "$vpc_id"
  state_set IGW_ID "$igw_id"
}

pick_azs() {
  if [[ -n "$(state_get AZ_1)" ]]; then
    return
  fi
  local azs
  azs="$(aws ec2 describe-availability-zones \
    --filters Name=state,Values=available Name=zone-type,Values=availability-zone \
    --query 'sort(AvailabilityZones[].ZoneName)[:2]' --output text)"
  local az1 az2
  read -r az1 az2 <<<"$azs"
  [[ -n "$az1" && -n "$az2" ]] || die "Region ${AWS_REGION} needs at least 2 available AZs"
  state_set AZ_1 "$az1"
  state_set AZ_2 "$az2"
}

# create_subnet KEY CIDR AZ NAME TIER
create_subnet() {
  local key="$1" cidr="$2" az="$3" name="$4" tier="$5" subnet_id vpc_id
  vpc_id="$(state_require VPC_ID)"
  subnet_id="$(state_get "$key")"
  if [[ -n "$subnet_id" ]]; then
    log INFO "Subnet ${name} exists: ${subnet_id}"
    return
  fi
  log INFO "Creating ${tier} subnet ${name} (${cidr}, ${az})"
  subnet_id="$(aws ec2 create-subnet --vpc-id "$vpc_id" --cidr-block "$cidr" \
    --availability-zone "$az" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=${name}},{Key=Project,Value=${PROJECT}},{Key=Tier,Value=${tier}}]" \
    --query 'Subnet.SubnetId' --output text)"
  # No public IPs are auto-assigned, even in public subnets (only the ALB/NAT live there).
  aws ec2 modify-subnet-attribute --subnet-id "$subnet_id" --no-map-public-ip-on-launch
  state_set "$key" "$subnet_id"
}

create_public_route_table() {
  local rt_id vpc_id igw_id
  vpc_id="$(state_require VPC_ID)"
  igw_id="$(state_require IGW_ID)"
  rt_id="$(state_get PUBLIC_RT_ID)"
  if [[ -z "$rt_id" ]]; then
    log INFO "Creating public route table"
    rt_id="$(aws ec2 create-route-table --vpc-id "$vpc_id" \
      --tag-specifications "$(tag_spec route-table "${PROJECT}-public-rt")" \
      --query 'RouteTable.RouteTableId' --output text)"
    aws ec2 create-route --route-table-id "$rt_id" \
      --destination-cidr-block 0.0.0.0/0 --gateway-id "$igw_id" >/dev/null
    state_set PUBLIC_RT_ID "$rt_id"
  fi
  local subnet
  for subnet in "$(state_require PUBLIC_SUBNET_1)" "$(state_require PUBLIC_SUBNET_2)"; do
    associate_route_table "$rt_id" "$subnet"
  done
}

associate_route_table() {
  local rt_id="$1" subnet_id="$2" existing
  existing="$(aws ec2 describe-route-tables --route-table-ids "$rt_id" \
    --query "RouteTables[0].Associations[?SubnetId=='${subnet_id}'].RouteTableAssociationId" --output text)"
  if [[ -z "$existing" || "$existing" == "None" ]]; then
    aws ec2 associate-route-table --route-table-id "$rt_id" --subnet-id "$subnet_id" >/dev/null
    log INFO "Associated ${subnet_id} with ${rt_id}"
  fi
}

# ensure_eip INDEX — Elastic IP for NAT INDEX (stable outbound IP for the Atlas allow-list)
ensure_eip() {
  local idx="$1" alloc_id
  alloc_id="$(state_get "NAT_EIP_${idx}")"
  if [[ -z "$alloc_id" ]]; then
    alloc_id="$(aws ec2 allocate-address --domain vpc \
      --tag-specifications "$(tag_spec elastic-ip "${PROJECT}-nat-eip-${idx}")" \
      --query 'AllocationId' --output text)"
    state_set "NAT_EIP_${idx}" "$alloc_id"
  fi
  printf '%s' "$alloc_id"
}

# NAT instance security group: forwards only what the app SG may send out
# (HTTPS and MongoDB) from inside the VPC. No inbound from the internet, no SSH.
ensure_nat_sg() {
  local vpc_id sg_id name="${PROJECT}-nat-sg"
  vpc_id="$(state_require VPC_ID)"
  sg_id="$(state_get NAT_SG_ID)"
  if [[ -n "$sg_id" ]]; then
    printf '%s' "$sg_id"
    return
  fi
  log INFO "Creating security group ${name}"
  sg_id="$(aws ec2 create-security-group --group-name "$name" --vpc-id "$vpc_id" \
    --description "NAT instance: 443/27017 from the VPC only" \
    --tag-specifications "$(tag_spec security-group "$name")" \
    --query GroupId --output text)"
  aws ec2 revoke-security-group-egress --group-id "$sg_id" \
    --ip-permissions '[{"IpProtocol":"-1","IpRanges":[{"CidrIp":"0.0.0.0/0"}]}]' >/dev/null
  local port
  for port in 443 27017; do
    aws ec2 authorize-security-group-ingress --group-id "$sg_id" \
      --ip-permissions "[{\"IpProtocol\":\"tcp\",\"FromPort\":${port},\"ToPort\":${port},\"IpRanges\":[{\"CidrIp\":\"${VPC_CIDR}\",\"Description\":\"from private subnets\"}]}]" >/dev/null
    aws ec2 authorize-security-group-egress --group-id "$sg_id" \
      --ip-permissions "[{\"IpProtocol\":\"tcp\",\"FromPort\":${port},\"ToPort\":${port},\"IpRanges\":[{\"CidrIp\":\"0.0.0.0/0\"}]}]" >/dev/null
  done
  state_set NAT_SG_ID "$sg_id"
  printf '%s' "$sg_id"
}

# create_nat_instance INDEX — NAT instance (+ Elastic IP) in public subnet INDEX
create_nat_instance() {
  local idx="$1" inst_id state subnet_id sg_id alloc_id ami eni
  inst_id="$(state_get "NAT_INSTANCE_${idx}")"
  if [[ -n "$inst_id" ]]; then
    state="$(aws ec2 describe-instances --instance-ids "$inst_id" \
      --query 'Reservations[0].Instances[0].State.Name' --output text 2>/dev/null || echo gone)"
    if [[ "$state" == "running" || "$state" == "pending" || "$state" == "stopped" ]]; then
      log INFO "NAT instance ${idx} exists: ${inst_id} (${state})"
      return
    fi
    log WARN "NAT instance ${inst_id} is ${state}; creating a new one"
  fi
  subnet_id="$(state_require "PUBLIC_SUBNET_${idx}")"
  sg_id="$(ensure_nat_sg)"
  alloc_id="$(ensure_eip "$idx")"
  ami="$(aws ssm get-parameter --name "$NAT_AMI_PARAM" --query Parameter.Value --output text)"

  log INFO "Launching NAT instance ${idx} (${NAT_INSTANCE_TYPE}, ${ami}) in ${subnet_id}"
  inst_id="$(aws ec2 run-instances --image-id "$ami" --instance-type "$NAT_INSTANCE_TYPE" \
    --subnet-id "$subnet_id" --security-group-ids "$sg_id" \
    --user-data "file://${INFRA_DIR}/templates/nat-instance-user-data.sh" \
    --metadata-options HttpTokens=required,HttpPutResponseHopLimit=1,HttpEndpoint=enabled \
    --block-device-mappings '[{"DeviceName":"/dev/xvda","Ebs":{"VolumeType":"gp3","Encrypted":true,"DeleteOnTermination":true}}]' \
    --tag-specifications \
    "ResourceType=instance,Tags=[{Key=Name,Value=${PROJECT}-nat-${idx}},{Key=Project,Value=${PROJECT}},{Key=Role,Value=nat}]" \
    "ResourceType=volume,Tags=[{Key=Name,Value=${PROJECT}-nat-${idx}},{Key=Project,Value=${PROJECT}}]" \
    --query 'Instances[0].InstanceId' --output text)"
  state_set "NAT_INSTANCE_${idx}" "$inst_id"
  aws ec2 wait instance-running --instance-ids "$inst_id"

  # A router forwards packets that are not addressed to itself.
  aws ec2 modify-instance-attribute --instance-id "$inst_id" --no-source-dest-check
  aws ec2 associate-address --instance-id "$inst_id" --allocation-id "$alloc_id" >/dev/null
  eni="$(aws ec2 describe-instances --instance-ids "$inst_id" \
    --query 'Reservations[0].Instances[0].NetworkInterfaces[0].NetworkInterfaceId' --output text)"
  state_set "NAT_ENI_${idx}" "$eni"
  log INFO "NAT instance ${inst_id} running (EC2 automatic recovery replaces it on host failure)"
}

# create_nat INDEX — NAT (instance or gateway, per NAT_MODE) in public subnet INDEX
create_nat() {
  case "$NAT_MODE" in
    instance) create_nat_instance "$1" ;;
    gateway) create_nat_gateway "$1" ;;
    *) die "NAT_MODE must be 'instance' or 'gateway' (got '${NAT_MODE}')" ;;
  esac
}

# create_nat_gateway INDEX — NAT Gateway (+ Elastic IP) in public subnet INDEX
create_nat_gateway() {
  local idx="$1" nat_id alloc_id subnet_id
  nat_id="$(state_get "NAT_GW_${idx}")"
  if [[ -n "$nat_id" ]]; then
    log INFO "NAT Gateway ${idx} exists: ${nat_id}"
    return
  fi
  subnet_id="$(state_require "PUBLIC_SUBNET_${idx}")"
  alloc_id="$(ensure_eip "$idx")"
  log INFO "Creating NAT Gateway ${idx} in ${subnet_id} (takes 1-3 minutes)"
  nat_id="$(aws ec2 create-nat-gateway --subnet-id "$subnet_id" --allocation-id "$alloc_id" \
    --tag-specifications "$(tag_spec natgateway "${PROJECT}-nat-${idx}")" \
    --query 'NatGateway.NatGatewayId' --output text)"
  state_set "NAT_GW_${idx}" "$nat_id"
  aws ec2 wait nat-gateway-available --nat-gateway-ids "$nat_id"
}

# create_private_route_table INDEX NAT_INDEX
create_private_route_table() {
  local idx="$1" nat_idx="$2" rt_id vpc_id target
  vpc_id="$(state_require VPC_ID)"
  if [[ "$NAT_MODE" == instance ]]; then
    target=(--network-interface-id "$(state_require "NAT_ENI_${nat_idx}")")
  else
    target=(--nat-gateway-id "$(state_require "NAT_GW_${nat_idx}")")
  fi
  rt_id="$(state_get "PRIVATE_RT_${idx}")"
  if [[ -z "$rt_id" ]]; then
    log INFO "Creating private route table ${idx}"
    rt_id="$(aws ec2 create-route-table --vpc-id "$vpc_id" \
      --tag-specifications "$(tag_spec route-table "${PROJECT}-private-rt-${idx}")" \
      --query 'RouteTable.RouteTableId' --output text)"
    state_set "PRIVATE_RT_${idx}" "$rt_id"
  fi
  # replace-route keeps re-runs (and a switch of NAT_MODE) idempotent.
  if ! aws ec2 replace-route --route-table-id "$rt_id" \
    --destination-cidr-block 0.0.0.0/0 "${target[@]}" >/dev/null 2>&1; then
    aws ec2 create-route --route-table-id "$rt_id" \
      --destination-cidr-block 0.0.0.0/0 "${target[@]}" >/dev/null
  fi
  log INFO "Private route table ${idx}: 0.0.0.0/0 → ${target[1]}"
  associate_route_table "$rt_id" "$(state_require "PRIVATE_SUBNET_${idx}")"
}

create_s3_endpoint() {
  local ep_id vpc_id
  vpc_id="$(state_require VPC_ID)"
  ep_id="$(state_get S3_ENDPOINT_ID)"
  if [[ -n "$ep_id" ]]; then
    log INFO "S3 gateway endpoint exists: ${ep_id}"
    return
  fi
  log INFO "Creating S3 gateway endpoint for the private route tables"
  ep_id="$(aws ec2 create-vpc-endpoint --vpc-id "$vpc_id" --vpc-endpoint-type Gateway \
    --service-name "com.amazonaws.${AWS_REGION}.s3" \
    --route-table-ids "$(state_require PRIVATE_RT_1)" "$(state_require PRIVATE_RT_2)" \
    --tag-specifications "$(tag_spec vpc-endpoint "${PROJECT}-s3-endpoint")" \
    --query 'VpcEndpoint.VpcEndpointId' --output text)"
  state_set S3_ENDPOINT_ID "$ep_id"
}

main() {
  create_vpc
  create_igw
  pick_azs

  local az1 az2
  az1="$(state_require AZ_1)"
  az2="$(state_require AZ_2)"
  create_subnet PUBLIC_SUBNET_1 "$PUBLIC_SUBNET_CIDR_1" "$az1" "${PROJECT}-public-${az1}" public
  create_subnet PUBLIC_SUBNET_2 "$PUBLIC_SUBNET_CIDR_2" "$az2" "${PROJECT}-public-${az2}" public
  create_subnet PRIVATE_SUBNET_1 "$PRIVATE_SUBNET_CIDR_1" "$az1" "${PROJECT}-private-${az1}" private
  create_subnet PRIVATE_SUBNET_2 "$PRIVATE_SUBNET_CIDR_2" "$az2" "${PROJECT}-private-${az2}" private

  create_public_route_table

  create_nat 1
  if [[ "$NAT_PER_AZ" == true ]]; then
    create_nat 2
    create_private_route_table 1 1
    create_private_route_table 2 2
  else
    create_private_route_table 1 1
    create_private_route_table 2 1
  fi

  create_s3_endpoint
  log INFO "Network ready: VPC $(state_get VPC_ID) across ${az1} + ${az2}"
  log INFO "Outbound (NAT) IP for the MongoDB Atlas allow-list: $(aws ec2 describe-addresses \
    --allocation-ids "$(state_require NAT_EIP_1)" --query 'Addresses[0].PublicIp' --output text)"
}

main "$@"
