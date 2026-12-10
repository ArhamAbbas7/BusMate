#!/usr/bin/env bash
# BusMate's own network (R5): a VPC with one public subnet, an internet gateway, a route table,
# a security group that opens only 80/443 (and 22 from our IP), and free gateway endpoints so the
# server reaches S3 and DynamoDB without leaving the AWS network. Safe to re-run.
#
#   bash deploy/aws/network.sh create     # the network
#   bash deploy/aws/network.sh migrate    # move the server from the default VPC into it (image -> new instance -> same Elastic IP)
#   bash deploy/aws/network.sh cleanup    # after checking the new server: delete the old server, its disk, its firewall and the image
set -euo pipefail
cd "$(dirname "$0")"
ROOT=$(cd ../.. && pwd)
STATE=.state
EVID="$ROOT/docs/ccp/evidence"
mkdir -p "$EVID"
AWS=aws
command -v aws >/dev/null 2>&1 || AWS="/c/Program Files/Amazon/AWSCLIV2/aws.exe"
aws_() { MSYS_NO_PATHCONV=1 "$AWS" "$@" | tr -d '\r'; }
export AWS_DEFAULT_REGION=${AWS_DEFAULT_REGION:-ap-south-1} AWS_PAGER=""
REGION=$AWS_DEFAULT_REGION
NAME=busmate
source "$STATE/server.env"
# Evidence goes into git: hide the account ID and public IPs (ours and the server's) before writing it
redact() { sed -E -e 's/\b[0-9]{12}\b/<account-id>/g' -e 's/\b(1[1-9]?|[2-9][0-9]?|1[0-9]{2}|2[0-9]{2})(\.[0-9]{1,3}){3}\b/<public-ip>/g'; }
ev() { local f=$1; shift; { echo "\$ aws $*"; aws_ "$@" 2>&1; echo; } | redact | tee -a "$EVID/$f.txt"; }
fresh() { echo "# $1 - $(date -u +'%Y-%m-%d %H:%M UTC') - caller $(aws_ sts get-caller-identity --query Arn --output text)" | redact >"$EVID/$1.txt"; }
tag() { echo "ResourceType=$1,Tags=[{Key=Name,Value=$2},{Key=Project,Value=$NAME}]"; }
find_id() { aws_ ec2 "$1" --filters "Name=tag:Name,Values=$2" --query "$3" --output text; }

create() {
  fresh network
  VPC=$(find_id describe-vpcs busmate-vpc 'Vpcs[0].VpcId')
  if [ "$VPC" = "None" ]; then
    VPC=$(aws_ ec2 create-vpc --cidr-block 10.20.0.0/16 --tag-specifications "$(tag vpc busmate-vpc)" --query Vpc.VpcId --output text)
    aws_ ec2 wait vpc-available --vpc-ids "$VPC"
  fi
  aws_ ec2 modify-vpc-attribute --vpc-id "$VPC" --enable-dns-support '{"Value":true}'
  aws_ ec2 modify-vpc-attribute --vpc-id "$VPC" --enable-dns-hostnames '{"Value":true}'

  IGW=$(find_id describe-internet-gateways busmate-igw 'InternetGateways[0].InternetGatewayId')
  if [ "$IGW" = "None" ]; then
    IGW=$(aws_ ec2 create-internet-gateway --tag-specifications "$(tag internet-gateway busmate-igw)" --query InternetGateway.InternetGatewayId --output text)
    aws_ ec2 attach-internet-gateway --internet-gateway-id "$IGW" --vpc-id "$VPC"
  fi

  SUBNET=$(find_id describe-subnets busmate-public-a 'Subnets[0].SubnetId')
  if [ "$SUBNET" = "None" ]; then
    SUBNET=$(aws_ ec2 create-subnet --vpc-id "$VPC" --cidr-block 10.20.1.0/24 --availability-zone "${REGION}a" \
      --tag-specifications "$(tag subnet busmate-public-a)" --query Subnet.SubnetId --output text)
  fi

  RT=$(find_id describe-route-tables busmate-public-rt 'RouteTables[0].RouteTableId')
  if [ "$RT" = "None" ]; then
    RT=$(aws_ ec2 create-route-table --vpc-id "$VPC" --tag-specifications "$(tag route-table busmate-public-rt)" --query RouteTable.RouteTableId --output text)
    aws_ ec2 create-route --route-table-id "$RT" --destination-cidr-block 0.0.0.0/0 --gateway-id "$IGW" >/dev/null
    aws_ ec2 associate-route-table --route-table-id "$RT" --subnet-id "$SUBNET" >/dev/null
  fi

  # Gateway endpoints for S3 and DynamoDB: free, private path from the server to both services
  for svc in s3 dynamodb; do
    if [ "$(aws_ ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$VPC" Name=service-name,Values="com.amazonaws.$REGION.$svc" --query 'VpcEndpoints[0].VpcEndpointId' --output text)" = "None" ]; then
      aws_ ec2 create-vpc-endpoint --vpc-id "$VPC" --vpc-endpoint-type Gateway --service-name "com.amazonaws.$REGION.$svc" \
        --route-table-ids "$RT" --tag-specifications "$(tag vpc-endpoint busmate-$svc-endpoint)" >/dev/null
    fi
  done

  WEBSG=$(aws_ ec2 describe-security-groups --filters Name=group-name,Values=busmate-web-sg Name=vpc-id,Values="$VPC" --query 'SecurityGroups[0].GroupId' --output text)
  if [ "$WEBSG" = "None" ]; then
    WEBSG=$(aws_ ec2 create-security-group --group-name busmate-web-sg --description "BusMate: HTTPS/HTTP from anyone, SSH from the team only" \
      --vpc-id "$VPC" --tag-specifications "$(tag security-group busmate-web-sg)" --query GroupId --output text)
    aws_ ec2 authorize-security-group-ingress --group-id "$WEBSG" --ip-permissions \
      'IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=0.0.0.0/0,Description=HTTPS}]' \
      'IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=0.0.0.0/0,Description=HTTP redirect + certificate check}]' >/dev/null
  fi
  MYIP=$(curl -s https://checkip.amazonaws.com | tr -d '\r\n')
  aws_ ec2 authorize-security-group-ingress --group-id "$WEBSG" --ip-permissions \
    "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=$MYIP/32,Description=SSH from our IP}]" >/dev/null 2>&1 || true

  cat >"$STATE/network.env" <<EOF
VPC=$VPC
SUBNET=$SUBNET
RT=$RT
IGW=$IGW
WEBSG=$WEBSG
EOF
  ev network ec2 describe-vpcs --vpc-ids "$VPC" --query 'Vpcs[].[VpcId,CidrBlock,State,Tags[?Key==`Name`]|[0].Value]' --output table
  ev network ec2 describe-subnets --subnet-ids "$SUBNET" --query 'Subnets[].[SubnetId,CidrBlock,AvailabilityZone,AvailableIpAddressCount]' --output table
  ev network ec2 describe-route-tables --route-table-ids "$RT" --query 'RouteTables[].Routes[].[DestinationCidrBlock,DestinationPrefixListId,GatewayId,State]' --output table
  ev network ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$VPC" --query 'VpcEndpoints[].[VpcEndpointId,ServiceName,VpcEndpointType,State]' --output table
  ev network ec2 describe-security-groups --group-ids "$WEBSG" --query 'SecurityGroups[].IpPermissions[].[IpProtocol,FromPort,ToPort,IpRanges[0].CidrIp,IpRanges[0].Description]' --output table
}

migrate() {
  source "$STATE/network.env"
  fresh migrate
  local OLD=$INSTANCE
  local SSH_OPTS=(-i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$STATE/known_hosts" -o ConnectTimeout=10)
  local subnet_of_old
  subnet_of_old=$(aws_ ec2 describe-instances --instance-ids "$OLD" --query 'Reservations[0].Instances[0].SubnetId' --output text)
  [ "$subnet_of_old" = "$SUBNET" ] && { echo "Server $OLD is already in busmate-vpc."; return; }

  echo "1/5 Stopping the app on the old server so the image has a clean copy of the data..."
  ssh "${SSH_OPTS[@]}" "ec2-user@$IP" 'sudo systemctl stop busmate && sync'
  echo "2/5 Making an image (AMI) of the old server..."
  local AMI
  AMI=$(aws_ ec2 create-image --instance-id "$OLD" --name "busmate-migrate-$(date +%Y%m%d-%H%M)" --description "BusMate server, moved to busmate-vpc" \
    --tag-specifications "ResourceType=image,Tags=[{Key=Project,Value=$NAME}]" "ResourceType=snapshot,Tags=[{Key=Project,Value=$NAME}]" --query ImageId --output text)
  aws_ ec2 wait image-available --image-ids "$AMI"
  echo "AMI=$AMI" >"$STATE/migrate.env"
  echo "OLD_INSTANCE=$OLD" >>"$STATE/migrate.env"
  echo "OLD_SG=$SG" >>"$STATE/migrate.env"
  echo "OLD_VOLUME=$(aws_ ec2 describe-instances --instance-ids "$OLD" --query 'Reservations[0].Instances[0].BlockDeviceMappings[0].Ebs.VolumeId' --output text)" >>"$STATE/migrate.env"
  aws_ ec2 create-tags --resources "$OLD" --tags Key=Name,Value=busmate-old
  aws_ ec2 create-tags --resources "$(grep OLD_VOLUME "$STATE/migrate.env" | cut -d= -f2)" --tags Key=Name,Value=busmate-data-old

  echo "3/5 Starting the new server in busmate-public-a with the busmate-ec2-profile role..."
  local NEW
  NEW=$(aws_ ec2 run-instances --image-id "$AMI" --instance-type "${INSTANCE_TYPE:-t3.micro}" --key-name "$NAME-key" \
    --subnet-id "$SUBNET" --security-group-ids "$WEBSG" --iam-instance-profile Name=busmate-ec2-profile \
    --metadata-options HttpTokens=required,HttpEndpoint=enabled \
    --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=20,VolumeType=gp3,DeleteOnTermination=false,Encrypted=true}' \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME},{Key=Project,Value=$NAME}]" "ResourceType=volume,Tags=[{Key=Name,Value=$NAME-data},{Key=Project,Value=$NAME}]" \
    --query 'Instances[0].InstanceId' --output text)
  aws_ ec2 wait instance-running --instance-ids "$NEW"

  echo "4/5 Moving the Elastic IP $IP to $NEW..."
  aws_ ec2 associate-address --allocation-id "$ALLOC" --instance-id "$NEW" --allow-reassociation >/dev/null
  sed -i -e "s/^INSTANCE=.*/INSTANCE=$NEW/" -e "s/^SG=.*/SG=$WEBSG/" "$STATE/server.env"
  ssh-keygen -R "$IP" -f "$STATE/known_hosts" >/dev/null 2>&1 || true # new server, new host key
  echo "5/5 Waiting for SSH on the new server..."
  for _ in $(seq 1 40); do
    ssh "${SSH_OPTS[@]}" "ec2-user@$IP" true 2>/dev/null && break
    sleep 5
  done
  ev migrate ec2 describe-instances --instance-ids "$NEW" "$OLD" --query 'Reservations[].Instances[].[InstanceId,Tags[?Key==`Name`]|[0].Value,State.Name,VpcId,SubnetId,PublicIpAddress,IamInstanceProfile.Arn]' --output table
  echo "New server $NEW is up. Next: bash deploy/aws/deploy.sh, check the site, then: bash deploy/aws/network.sh cleanup"
}

cleanup() {
  source "$STATE/migrate.env"
  fresh cleanup
  echo "Deleting the old server $OLD_INSTANCE, its disk $OLD_VOLUME, its security group $OLD_SG and image $AMI..."
  ev cleanup ec2 terminate-instances --instance-ids "$OLD_INSTANCE" --query 'TerminatingInstances[].[InstanceId,PreviousState.Name,CurrentState.Name]' --output table
  aws_ ec2 wait instance-terminated --instance-ids "$OLD_INSTANCE"
  ev cleanup ec2 delete-volume --volume-id "$OLD_VOLUME"
  ev cleanup ec2 delete-security-group --group-id "$OLD_SG"
  local snaps
  snaps=$(aws_ ec2 describe-images --image-ids "$AMI" --query 'Images[0].BlockDeviceMappings[].Ebs.SnapshotId' --output text)
  ev cleanup ec2 deregister-image --image-id "$AMI"
  for s in $snaps; do ev cleanup ec2 delete-snapshot --snapshot-id "$s"; done
  ev cleanup ec2 describe-instances --instance-ids "$OLD_INSTANCE" --query 'Reservations[].Instances[].[InstanceId,State.Name]' --output table
  ev cleanup ec2 describe-volumes --filters Name=tag:Project,Values=$NAME --query 'Volumes[].[VolumeId,Tags[?Key==`Name`]|[0].Value,State]' --output table
  rm -f "$STATE/migrate.env"
}

case "${1:-}" in
  create) create ;;
  migrate) migrate ;;
  cleanup) cleanup ;;
  *) echo "usage: $0 create|migrate|cleanup"; exit 1 ;;
esac
