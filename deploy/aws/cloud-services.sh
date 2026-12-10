#!/usr/bin/env bash
# The managed AWS services around the BusMate server (Assignment 3 / CCP).
# Each step is safe to re-run: what already exists is reused. Run from Git Bash:
#
#   bash deploy/aws/cloud-services.sh iam         # as the root/admin login, once: groups, users, roles
#   bash deploy/aws/cloud-services.sh all         # everything else, as the busmate-admin IAM user
#   bash deploy/aws/cloud-services.sh <step>      # one step: s3 dynamodb lambda sns ssm logs alarms budget backup
#
# ALERT_EMAIL must be set for the sns and budget steps (it is kept in .state, never in git).
# What each step created and a read-back of its settings is saved in docs/ccp/evidence/<step>.txt.
set -euo pipefail
cd "$(dirname "$0")"
HERE=$(pwd)
ROOT=$(cd ../.. && pwd)
STATE=.state
EVID="$ROOT/docs/ccp/evidence"
mkdir -p "$STATE" "$EVID"
AWS=aws
command -v aws >/dev/null 2>&1 || AWS="/c/Program Files/Amazon/AWSCLIV2/aws.exe"
aws_() { MSYS_NO_PATHCONV=1 "$AWS" "$@"; }
export AWS_DEFAULT_REGION=${AWS_DEFAULT_REGION:-ap-south-1}
export AWS_PAGER=""
REGION=$AWS_DEFAULT_REGION
NAME=busmate
TABLE=busmate-gps
FN=busmate-proof-check
TOPIC=busmate-alerts
LOG_GROUP=/busmate/app
[ -f "$STATE/server.env" ] && source "$STATE/server.env"
[ -f "$STATE/cloud.env" ] && source "$STATE/cloud.env"
ACCOUNT=$(aws_ sts get-caller-identity --query Account --output text)
BUCKET=busmate-proofs-$ACCOUNT
TAGS="Key=Project,Value=$NAME"
winpath() { cygpath -w "$1" 2>/dev/null || echo "$1"; }
policy() { sed -e "s/__REGION__/$REGION/g" -e "s/__ACCOUNT__/$ACCOUNT/g" -e "s/__BUCKET__/$BUCKET/g" "$HERE/iam/$1"; }
# Run a command, print it and its output to the screen and to the evidence file
# Evidence goes into git: hide the account ID and public IPs (ours and the server's) before writing it
redact() { sed -E -e 's/\b[0-9]{12}\b/<account-id>/g' -e 's/\b(1[1-9]?|[2-9][0-9]?|1[0-9]{2}|2[0-9]{2})(\.[0-9]{1,3}){3}\b/<public-ip>/g'; }
ev() { local f=$1; shift; { echo "\$ aws $*"; aws_ "$@" 2>&1; echo; } | redact | tee -a "$EVID/$f.txt"; }
fresh() { : >"$EVID/$1.txt"; echo "# $1 - $(date -u +'%Y-%m-%d %H:%M UTC') - account $ACCOUNT, region $REGION, caller $(aws_ sts get-caller-identity --query Arn --output text)" | redact >>"$EVID/$1.txt"; }
save_cloud_env() {
  cat >"$STATE/cloud.env" <<EOF
ACCOUNT=$ACCOUNT
BUCKET=$BUCKET
TABLE=$TABLE
FN=$FN
LOG_GROUP=$LOG_GROUP
ALERT_EMAIL=${ALERT_EMAIL:-}
TOPIC_ARN=${TOPIC_ARN:-}
EOF
}

# ------------------------------------------------------------------ R1 IAM
step_iam() {
  fresh iam
  # Groups: admins (full), developers (deploy + operate busmate only), viewers (console view, no data)
  aws_ iam create-group --group-name busmate-admins >/dev/null 2>&1 || true
  aws_ iam attach-group-policy --group-name busmate-admins --policy-arn arn:aws:iam::aws:policy/AdministratorAccess
  aws_ iam create-group --group-name busmate-developers >/dev/null 2>&1 || true
  aws_ iam put-group-policy --group-name busmate-developers --policy-name busmate-developer --policy-document "$(policy developer-policy.json)"
  aws_ iam create-group --group-name busmate-viewers >/dev/null 2>&1 || true
  aws_ iam attach-group-policy --group-name busmate-viewers --policy-arn arn:aws:iam::aws:policy/job-function/ViewOnlyAccess
  # One user per group
  for pair in busmate-admin:busmate-admins busmate-developer:busmate-developers busmate-viewer:busmate-viewers; do
    u=${pair%%:*} g=${pair##*:}
    aws_ iam create-user --user-name "$u" --tags "$TAGS" >/dev/null 2>&1 || true
    aws_ iam add-user-to-group --user-name "$u" --group-name "$g"
  done
  # Role the EC2 server uses instead of stored keys (DynamoDB table, proof bucket, app secrets, CloudWatch agent)
  aws_ iam create-role --role-name busmate-ec2-role --assume-role-policy-document "$(cat iam/ec2-trust.json)" --tags "$TAGS" >/dev/null 2>&1 || true
  aws_ iam put-role-policy --role-name busmate-ec2-role --policy-name busmate-app --policy-document "$(policy ec2-app-policy.json)"
  aws_ iam attach-role-policy --role-name busmate-ec2-role --policy-arn arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy
  aws_ iam create-instance-profile --instance-profile-name busmate-ec2-profile >/dev/null 2>&1 || true
  aws_ iam add-role-to-instance-profile --instance-profile-name busmate-ec2-profile --role-name busmate-ec2-role >/dev/null 2>&1 || true
  # Role for the Lambda function: read a proof and tag it, write its own logs
  aws_ iam create-role --role-name busmate-lambda-role --assume-role-policy-document "$(cat iam/lambda-trust.json)" --tags "$TAGS" >/dev/null 2>&1 || true
  aws_ iam put-role-policy --role-name busmate-lambda-role --policy-name busmate-proof-check --policy-document "$(policy lambda-policy.json)"
  # Password rules for console users
  aws_ iam update-account-password-policy --minimum-password-length 12 --require-symbols --require-numbers \
    --require-uppercase-characters --require-lowercase-characters --max-password-age 90 --password-reuse-prevention 5 --allow-users-to-change-password
  # CLI key for busmate-admin, saved only in this computer's AWS profile (never printed, never in git)
  if [ -z "$(aws_ configure get aws_secret_access_key --profile busmate-admin 2>/dev/null | tr -d '\r')" ]; then
    read -r KID SECRET < <(aws_ iam create-access-key --user-name busmate-admin --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text | tr -d '\r')
    aws_ configure set aws_access_key_id "$KID" --profile busmate-admin
    aws_ configure set aws_secret_access_key "$SECRET" --profile busmate-admin
    aws_ configure set region "$REGION" --profile busmate-admin
    unset KID SECRET
    echo "Saved an access key for busmate-admin in AWS CLI profile 'busmate-admin'."
  fi
  ev iam iam list-groups --query 'Groups[?starts_with(GroupName,`busmate`)].[GroupName,Arn]' --output table
  for g in busmate-admins busmate-developers busmate-viewers; do
    ev iam iam get-group --group-name "$g" --query '{Group:Group.GroupName,Users:Users[].UserName}' --output json
    ev iam iam list-attached-group-policies --group-name "$g" --output table
  done
  ev iam iam get-group-policy --group-name busmate-developers --policy-name busmate-developer --query PolicyDocument --output json
  ev iam iam get-role-policy --role-name busmate-ec2-role --policy-name busmate-app --query PolicyDocument --output json
  ev iam iam list-attached-role-policies --role-name busmate-ec2-role --output table
  ev iam iam get-role-policy --role-name busmate-lambda-role --policy-name busmate-proof-check --query PolicyDocument --output json
  ev iam iam get-account-password-policy --output table
  ev iam iam list-access-keys --user-name busmate-admin --query 'AccessKeyMetadata[].[UserName,Status,CreateDate]' --output table
  ev iam iam get-account-summary --query 'SummaryMap.{RootMFA:AccountMFAEnabled,RootAccessKeys:AccountAccessKeysPresent,Users:Users,Groups:Groups,Roles:Roles}' --output table
}

# ------------------------------------------------------------------ R4 S3
step_s3() {
  fresh s3
  if ! aws_ s3api head-bucket --bucket "$BUCKET" >/dev/null 2>&1; then
    aws_ s3api create-bucket --bucket "$BUCKET" --create-bucket-configuration LocationConstraint="$REGION" >/dev/null
  fi
  aws_ s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  aws_ s3api put-bucket-encryption --bucket "$BUCKET" --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"},"BucketKeyEnabled":true}]}'
  aws_ s3api put-bucket-versioning --bucket "$BUCKET" --versioning-configuration Status=Enabled
  aws_ s3api put-bucket-lifecycle-configuration --bucket "$BUCKET" --lifecycle-configuration '{"Rules":[{"ID":"old-versions-30-days","Status":"Enabled","Filter":{"Prefix":""},"NoncurrentVersionExpiration":{"NoncurrentDays":30},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":7}}]}'
  aws_ s3api put-bucket-policy --bucket "$BUCKET" --policy "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"HttpsOnly\",\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"s3:*\",\"Resource\":[\"arn:aws:s3:::$BUCKET\",\"arn:aws:s3:::$BUCKET/*\"],\"Condition\":{\"Bool\":{\"aws:SecureTransport\":\"false\"}}}]}"
  aws_ s3api put-bucket-tagging --bucket "$BUCKET" --tagging "TagSet=[{Key=Project,Value=$NAME}]"
  save_cloud_env
  ev s3 s3api get-bucket-location --bucket "$BUCKET"
  ev s3 s3api get-public-access-block --bucket "$BUCKET" --output table
  ev s3 s3api get-bucket-encryption --bucket "$BUCKET" --output json
  ev s3 s3api get-bucket-versioning --bucket "$BUCKET"
  ev s3 s3api get-bucket-lifecycle-configuration --bucket "$BUCKET" --output json
  ev s3 s3api get-bucket-policy --bucket "$BUCKET" --query Policy --output text
}

# ------------------------------------------------------------------ R3 DynamoDB
step_dynamodb() {
  fresh dynamodb
  if ! aws_ dynamodb describe-table --table-name "$TABLE" >/dev/null 2>&1; then
    aws_ dynamodb create-table --table-name "$TABLE" \
      --attribute-definitions AttributeName=pk,AttributeType=S AttributeName=sk,AttributeType=S \
      --key-schema AttributeName=pk,KeyType=HASH AttributeName=sk,KeyType=RANGE \
      --billing-mode PROVISIONED --provisioned-throughput ReadCapacityUnits=5,WriteCapacityUnits=10 \
      --tags "$TAGS" >/dev/null
    aws_ dynamodb wait table-exists --table-name "$TABLE"
  fi
  aws_ dynamodb update-time-to-live --table-name "$TABLE" --time-to-live-specification Enabled=true,AttributeName=expiresAt >/dev/null 2>&1 || true
  save_cloud_env
  ev dynamodb dynamodb describe-table --table-name "$TABLE" --query 'Table.{Name:TableName,Status:TableStatus,Keys:KeySchema,Capacity:ProvisionedThroughput.{Read:ReadCapacityUnits,Write:WriteCapacityUnits},Items:ItemCount,Encryption:SSEDescription.Status}' --output json
  ev dynamodb dynamodb describe-time-to-live --table-name "$TABLE" --output table
}

# ------------------------------------------------------------------ R8 Lambda (+ S3 event)
step_lambda() {
  fresh lambda
  local zip="$STATE/proof-check.zip"
  rm -f "$zip"
  powershell.exe -NoProfile -Command "Compress-Archive -Path '$(winpath "$HERE/lambda/proof-check/index.mjs")' -DestinationPath '$(winpath "$HERE/$zip")' -Force"
  local role
  role=$(aws_ iam get-role --role-name busmate-lambda-role --query Role.Arn --output text)
  aws_ logs create-log-group --log-group-name "/aws/lambda/$FN" --tags Project=$NAME >/dev/null 2>&1 || true
  aws_ logs put-retention-policy --log-group-name "/aws/lambda/$FN" --retention-in-days 14
  if aws_ lambda get-function --function-name "$FN" >/dev/null 2>&1; then
    aws_ lambda update-function-code --function-name "$FN" --zip-file "fileb://$(winpath "$HERE/$zip")" >/dev/null
  else
    for _ in 1 2 3 4 5 6; do # a new role takes a few seconds to be usable by Lambda
      aws_ lambda create-function --function-name "$FN" --runtime nodejs22.x --architectures arm64 --handler index.handler \
        --role "$role" --zip-file "fileb://$(winpath "$HERE/$zip")" --timeout 15 --memory-size 128 \
        --description "Checks uploaded BusMate payment proofs are real images/PDFs and tags them" --tags Project=$NAME >/dev/null && break
      sleep 10
    done
  fi
  aws_ lambda wait function-active-v2 --function-name "$FN"
  aws_ lambda add-permission --function-name "$FN" --statement-id s3-proof-upload --action lambda:InvokeFunction \
    --principal s3.amazonaws.com --source-arn "arn:aws:s3:::$BUCKET" --source-account "$ACCOUNT" >/dev/null 2>&1 || true
  local fnarn
  fnarn=$(aws_ lambda get-function --function-name "$FN" --query Configuration.FunctionArn --output text)
  aws_ s3api put-bucket-notification-configuration --bucket "$BUCKET" --notification-configuration \
    "{\"LambdaFunctionConfigurations\":[{\"Id\":\"check-new-proofs\",\"LambdaFunctionArn\":\"$fnarn\",\"Events\":[\"s3:ObjectCreated:*\"],\"Filter\":{\"Key\":{\"FilterRules\":[{\"Name\":\"prefix\",\"Value\":\"proofs/\"}]}}}]}"
  ev lambda lambda get-function-configuration --function-name "$FN" --query '{Name:FunctionName,Runtime:Runtime,Arch:Architectures,Memory:MemorySize,Timeout:Timeout,Role:Role,State:State}' --output json
  ev lambda s3api get-bucket-notification-configuration --bucket "$BUCKET" --output json
  ev lambda lambda get-policy --function-name "$FN" --query Policy --output text
}

# ------------------------------------------------------------------ SNS (alerts)
step_sns() {
  fresh sns
  [ -n "${ALERT_EMAIL:-}" ] || { echo "Set ALERT_EMAIL first."; exit 1; }
  TOPIC_ARN=$(aws_ sns create-topic --name "$TOPIC" --tags "$TAGS" --query TopicArn --output text)
  # Let CloudWatch alarms and AWS Budgets publish to the topic
  aws_ sns set-topic-attributes --topic-arn "$TOPIC_ARN" --attribute-name Policy --attribute-value \
    "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Sid\":\"Owner\",\"Effect\":\"Allow\",\"Principal\":{\"AWS\":\"arn:aws:iam::$ACCOUNT:root\"},\"Action\":[\"sns:Publish\",\"sns:Subscribe\",\"sns:GetTopicAttributes\",\"sns:SetTopicAttributes\",\"sns:ListSubscriptionsByTopic\"],\"Resource\":\"$TOPIC_ARN\"},{\"Sid\":\"AlarmsAndBudgets\",\"Effect\":\"Allow\",\"Principal\":{\"Service\":[\"cloudwatch.amazonaws.com\",\"budgets.amazonaws.com\"]},\"Action\":\"sns:Publish\",\"Resource\":\"$TOPIC_ARN\",\"Condition\":{\"StringEquals\":{\"aws:SourceAccount\":\"$ACCOUNT\"}}}]}"
  if ! aws_ sns list-subscriptions-by-topic --topic-arn "$TOPIC_ARN" --query 'Subscriptions[].Endpoint' --output text | grep -qF "$ALERT_EMAIL"; then
    aws_ sns subscribe --topic-arn "$TOPIC_ARN" --protocol email --notification-endpoint "$ALERT_EMAIL" >/dev/null
    echo "AWS sent a confirmation email to the alert address: click 'Confirm subscription' in it."
  fi
  save_cloud_env
  ev sns sns get-topic-attributes --topic-arn "$TOPIC_ARN" --query 'Attributes.{Topic:TopicArn,Subscriptions:SubscriptionsConfirmed,Pending:SubscriptionsPending}' --output table
  ev sns sns list-subscriptions-by-topic --topic-arn "$TOPIC_ARN" --query 'Subscriptions[].[Protocol,SubscriptionArn]' --output table
}

# ------------------------------------------------------------------ SSM Parameter Store (secrets)
step_ssm() {
  fresh ssm
  # Secrets leave the .env file and live here, encrypted; the server reads them at start through its role.
  local key val
  for key in JWT_SECRET WHATSAPP_TOKEN; do
    val=$(grep -h "^$key=" "$ROOT/backend/.env" "$STATE/overrides.env" 2>/dev/null | tail -1 | cut -d= -f2- | tr -d '\r')
    [ -n "$val" ] || continue
    aws_ ssm put-parameter --name "/busmate/prod/$key" --type SecureString --value "$val" --overwrite >/dev/null
    aws_ ssm add-tags-to-resource --resource-type Parameter --resource-id "/busmate/prod/$key" --tags "$TAGS" >/dev/null
  done
  unset val
  ev ssm ssm get-parameters-by-path --path /busmate/prod --query 'Parameters[].[Name,Type,Version,LastModifiedDate]' --output table
  ev ssm ssm describe-parameters --parameter-filters Key=Name,Option=BeginsWith,Values=/busmate/ --query 'Parameters[].[Name,Type,KeyId,Tier]' --output table
}

# ------------------------------------------------------------------ R6 CloudWatch Logs
step_logs() {
  fresh logs
  aws_ logs create-log-group --log-group-name "$LOG_GROUP" --tags Project=$NAME >/dev/null 2>&1 || true
  aws_ logs put-retention-policy --log-group-name "$LOG_GROUP" --retention-in-days 30
  # Count server errors ([error] lines from Express, failed background jobs) as a metric
  aws_ logs put-metric-filter --log-group-name "$LOG_GROUP" --filter-name busmate-errors \
    --filter-pattern '?"[error]" ?"[jobs]"' \
    --metric-transformations metricName=AppErrors,metricNamespace=BusMate,metricValue=1,defaultValue=0
  aws_ logs put-metric-filter --log-group-name "$LOG_GROUP" --filter-name busmate-5xx \
    --filter-pattern '[tag="[http]", method, route, status=5*, ms]' \
    --metric-transformations metricName=Http5xx,metricNamespace=BusMate,metricValue=1,defaultValue=0
  ev logs logs describe-log-groups --log-group-name-prefix /busmate --query 'logGroups[].[logGroupName,retentionInDays]' --output table
  ev logs logs describe-metric-filters --log-group-name "$LOG_GROUP" --query 'metricFilters[].[filterName,filterPattern,metricTransformations[0].metricName]' --output table
}

# ------------------------------------------------------------------ R6 CloudWatch alarms (needs the server and the topic)
step_alarms() {
  fresh alarms
  [ -n "${TOPIC_ARN:-}" ] || { echo "Run the sns step first."; exit 1; }
  aws_ cloudwatch put-metric-alarm --alarm-name busmate-app-errors --alarm-description "BusMate logged server errors" \
    --namespace BusMate --metric-name AppErrors --statistic Sum --period 300 --evaluation-periods 1 --threshold 5 \
    --comparison-operator GreaterThanOrEqualToThreshold --treat-missing-data notBreaching --alarm-actions "$TOPIC_ARN" --tags "$TAGS"
  aws_ cloudwatch put-metric-alarm --alarm-name busmate-cpu-high --alarm-description "BusMate server CPU above 80% for 10 minutes" \
    --namespace AWS/EC2 --metric-name CPUUtilization --dimensions Name=InstanceId,Value="$INSTANCE" --statistic Average --period 300 \
    --evaluation-periods 2 --threshold 80 --comparison-operator GreaterThanThreshold --alarm-actions "$TOPIC_ARN" --ok-actions "$TOPIC_ARN" --tags "$TAGS"
  aws_ cloudwatch put-metric-alarm --alarm-name busmate-server-down --alarm-description "BusMate server failed its status check" \
    --namespace AWS/EC2 --metric-name StatusCheckFailed --dimensions Name=InstanceId,Value="$INSTANCE" --statistic Maximum --period 60 \
    --evaluation-periods 2 --threshold 1 --comparison-operator GreaterThanOrEqualToThreshold --alarm-actions "$TOPIC_ARN" --ok-actions "$TOPIC_ARN" --tags "$TAGS"
  aws_ cloudwatch put-metric-alarm --alarm-name busmate-disk-full --alarm-description "BusMate disk more than 80% used" \
    --namespace CWAgent --metric-name disk_used_percent --dimensions Name=InstanceId,Value="$INSTANCE" Name=path,Value=/ Name=device,Value=nvme0n1p1 Name=fstype,Value=xfs \
    --statistic Average --period 300 --evaluation-periods 1 --threshold 80 --comparison-operator GreaterThanThreshold --treat-missing-data notBreaching --alarm-actions "$TOPIC_ARN" --tags "$TAGS"
  ev alarms cloudwatch describe-alarms --alarm-name-prefix busmate --query 'MetricAlarms[].[AlarmName,Namespace,MetricName,Threshold,StateValue]' --output table
}

# ------------------------------------------------------------------ R7 Budgets
step_budget() {
  fresh budget
  [ -n "${ALERT_EMAIL:-}" ] && [ -n "${TOPIC_ARN:-}" ] || { echo "Set ALERT_EMAIL and run the sns step first."; exit 1; }
  local subs="[{\"SubscriptionType\":\"EMAIL\",\"Address\":\"$ALERT_EMAIL\"},{\"SubscriptionType\":\"SNS\",\"Address\":\"$TOPIC_ARN\"}]"
  local n1="{\"Notification\":{\"NotificationType\":\"ACTUAL\",\"ComparisonOperator\":\"GREATER_THAN\",\"Threshold\":50,\"ThresholdType\":\"PERCENTAGE\"},\"Subscribers\":$subs}"
  local n2="{\"Notification\":{\"NotificationType\":\"ACTUAL\",\"ComparisonOperator\":\"GREATER_THAN\",\"Threshold\":80,\"ThresholdType\":\"PERCENTAGE\"},\"Subscribers\":$subs}"
  local n3="{\"Notification\":{\"NotificationType\":\"FORECASTED\",\"ComparisonOperator\":\"GREATER_THAN\",\"Threshold\":100,\"ThresholdType\":\"PERCENTAGE\"},\"Subscribers\":$subs}"
  # Real usage before credits, so the alert fires long before the $100 credit runs out
  local budget='{"BudgetName":"busmate-monthly","BudgetLimit":{"Amount":"15","Unit":"USD"},"TimeUnit":"MONTHLY","BudgetType":"COST","CostTypes":{"IncludeCredit":false,"IncludeRefund":false,"IncludeTax":true,"IncludeSubscription":true,"UseBlended":false}}'
  if ! aws_ budgets describe-budget --account-id "$ACCOUNT" --budget-name busmate-monthly >/dev/null 2>&1; then
    aws_ budgets create-budget --account-id "$ACCOUNT" --budget "$budget" --notifications-with-subscribers "[$n1,$n2,$n3]"
  fi
  ev budget budgets describe-budget --account-id "$ACCOUNT" --budget-name busmate-monthly --query 'Budget.{Name:BudgetName,Limit:BudgetLimit,Period:TimeUnit,Spent:CalculatedSpend}' --output json
  ev budget budgets describe-notifications-for-budget --account-id "$ACCOUNT" --budget-name busmate-monthly --output table
}

# ------------------------------------------------------------------ Optional: daily EBS snapshots (Data Lifecycle Manager)
step_backup() {
  fresh backup
  aws_ dlm create-default-role --resource-type snapshot >/dev/null 2>&1 || true
  local role
  role=$(aws_ iam get-role --role-name AWSDataLifecycleManagerDefaultRole --query Role.Arn --output text)
  if [ "$(aws_ dlm get-lifecycle-policies --query 'Policies[?Description==`busmate-daily-snapshots`].PolicyId' --output text)" = "" ]; then
    aws_ dlm create-lifecycle-policy --description busmate-daily-snapshots --state ENABLED --execution-role-arn "$role" \
      --tags Project=$NAME --policy-details \
      '{"ResourceTypes":["VOLUME"],"TargetTags":[{"Key":"Name","Value":"busmate-data"}],"Schedules":[{"Name":"daily-3am-pkt","CopyTags":true,"TagsToAdd":[{"Key":"Project","Value":"busmate"}],"CreateRule":{"Interval":24,"IntervalUnit":"HOURS","Times":["22:00"]},"RetainRule":{"Count":7}}]}' >/dev/null
  fi
  local id
  id=$(aws_ dlm get-lifecycle-policies --query 'Policies[?Description==`busmate-daily-snapshots`].PolicyId' --output text)
  ev backup dlm get-lifecycle-policy --policy-id "$id" --query 'Policy.{Id:PolicyId,State:State,Targets:PolicyDetails.TargetTags,Schedule:PolicyDetails.Schedules[0].{Every:CreateRule.Interval,Unit:CreateRule.IntervalUnit,At:CreateRule.Times,Keep:RetainRule.Count}}' --output json
  ev backup ec2 describe-volumes --filters Name=tag:Name,Values=busmate-data --query 'Volumes[].[VolumeId,Size,VolumeType,Encrypted,State]' --output table
}

case "${1:-}" in
  iam) step_iam ;;
  s3) step_s3 ;;
  dynamodb) step_dynamodb ;;
  lambda) step_lambda ;;
  sns) step_sns ;;
  ssm) step_ssm ;;
  logs) step_logs ;;
  alarms) step_alarms ;;
  budget) step_budget ;;
  backup) step_backup ;;
  all) step_s3; step_dynamodb; step_lambda; step_sns; step_ssm; step_logs; step_budget; step_backup ;;
  *) echo "usage: $0 iam|all|s3|dynamodb|lambda|sns|ssm|logs|alarms|budget|backup"; exit 1 ;;
esac
echo "Done: ${1}"
