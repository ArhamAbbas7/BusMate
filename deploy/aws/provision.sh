#!/usr/bin/env bash
# Create the AWS pieces for BusMate, once: an SSH key pair, a firewall (security group),
# one Amazon Linux 2023 EC2 server and a fixed public IP (Elastic IP).
# Safe to re-run: anything that already exists is reused.
#
#   bash deploy/aws/provision.sh          (from Git Bash, after `aws configure`)
#
# Everything it creates is tagged/named "busmate". Details are kept in deploy/aws/.state/ (git-ignored).
set -euo pipefail
cd "$(dirname "$0")"
STATE=.state
mkdir -p "$STATE"

AWS=aws
command -v aws >/dev/null 2>&1 || AWS="/c/Program Files/Amazon/AWSCLIV2/aws.exe"
aws_() { MSYS_NO_PATHCONV=1 "$AWS" "$@"; }

REGION=$(aws_ configure get region || true)
REGION=${REGION:-ap-south-1}
export AWS_DEFAULT_REGION=$REGION
NAME=busmate
TYPE=${INSTANCE_TYPE:-t3.micro}
echo "Region $REGION, instance type $TYPE"
aws_ sts get-caller-identity --query Arn --output text >/dev/null || { echo "AWS credentials not working: run 'aws configure' first."; exit 1; }

# --- SSH key pair (private key stays on this computer)
KEY="$STATE/$NAME-key.pem"
if ! aws_ ec2 describe-key-pairs --key-names "$NAME-key" >/dev/null 2>&1; then
  aws_ ec2 create-key-pair --key-name "$NAME-key" --key-type ed25519 --query KeyMaterial --output text | tr -d '\r' >"$KEY"
  echo "Created key pair $NAME-key"
elif [ ! -s "$KEY" ]; then
  echo "Key pair $NAME-key exists in AWS but $KEY is missing here. Delete the key pair in the EC2 console and re-run."
  exit 1
fi
chmod 600 "$KEY" || true

# --- Security group: SSH only from this computer's IP, web from anywhere
VPC=$(aws_ ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)
[ "$VPC" = "None" ] && { echo "No default VPC in $REGION. Create one in the VPC console (Actions > Create default VPC)."; exit 1; }
SG=$(aws_ ec2 describe-security-groups --filters Name=group-name,Values="$NAME-sg" Name=vpc-id,Values="$VPC" --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = "None" ]; then
  SG=$(aws_ ec2 create-security-group --group-name "$NAME-sg" --description "BusMate web + SSH" --vpc-id "$VPC" --query GroupId --output text)
  aws_ ec2 authorize-security-group-ingress --group-id "$SG" --ip-permissions \
    'IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=0.0.0.0/0}]' \
    'IpProtocol=tcp,FromPort=443,ToPort=443,IpRanges=[{CidrIp=0.0.0.0/0}]' >/dev/null
  echo "Created security group $SG"
fi
MYIP=$(curl -s https://checkip.amazonaws.com | tr -d '\r\n')
aws_ ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 22 --cidr "$MYIP/32" >/dev/null 2>&1 && echo "Allowed SSH from $MYIP" || true

# --- Server
INSTANCE=$(aws_ ec2 describe-instances --filters Name=tag:Name,Values="$NAME" Name=instance-state-name,Values=pending,running,stopping,stopped --query 'Reservations[0].Instances[0].InstanceId' --output text)
if [ "$INSTANCE" = "None" ]; then
  AMI=$(aws_ ec2 describe-images --owners amazon \
    --filters 'Name=name,Values=al2023-ami-2023.*-kernel-6.*-x86_64' Name=state,Values=available \
    --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text)
  echo "Launching $TYPE from $AMI"
  INSTANCE=$(aws_ ec2 run-instances --image-id "$AMI" --instance-type "$TYPE" --key-name "$NAME-key" \
    --security-group-ids "$SG" \
    --block-device-mappings 'DeviceName=/dev/xvda,Ebs={VolumeSize=20,VolumeType=gp3,DeleteOnTermination=false,Encrypted=true}' \
    --metadata-options HttpTokens=required \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NAME}]" "ResourceType=volume,Tags=[{Key=Name,Value=$NAME-data}]" \
    --query 'Instances[0].InstanceId' --output text)
fi
aws_ ec2 start-instances --instance-ids "$INSTANCE" >/dev/null 2>&1 || true
echo "Waiting for $INSTANCE to run..."
aws_ ec2 wait instance-running --instance-ids "$INSTANCE"

# --- Fixed public IP
ALLOC=$(aws_ ec2 describe-addresses --filters Name=tag:Name,Values="$NAME" --query 'Addresses[0].AllocationId' --output text)
if [ "$ALLOC" = "None" ]; then
  ALLOC=$(aws_ ec2 allocate-address --domain vpc --tag-specifications "ResourceType=elastic-ip,Tags=[{Key=Name,Value=$NAME}]" --query AllocationId --output text)
fi
aws_ ec2 associate-address --instance-id "$INSTANCE" --allocation-id "$ALLOC" >/dev/null
IP=$(aws_ ec2 describe-addresses --allocation-ids "$ALLOC" --query 'Addresses[0].PublicIp' --output text)

# Free hostname that points at the IP, so Caddy can get an HTTPS certificate without buying a domain
HOST=${DOMAIN:-$(echo "$IP" | tr . -).sslip.io}
cat >"$STATE/server.env" <<EOF
REGION=$REGION
INSTANCE=$INSTANCE
SG=$SG
ALLOC=$ALLOC
IP=$IP
HOST=$HOST
KEY=$KEY
EOF

echo "Waiting for SSH on $IP..."
for _ in $(seq 1 40); do
  ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$STATE/known_hosts" -o ConnectTimeout=5 "ec2-user@$IP" true 2>/dev/null && break
  sleep 5
done
echo
echo "Server ready: $IP  ->  https://$HOST"
echo "Next: bash deploy/aws/deploy.sh"
