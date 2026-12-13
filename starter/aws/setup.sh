#!/usr/bin/env bash
# Create the AWS resources the CI/CD pipeline deploys to (Task 5).
#
#   ECR repository   finbert-api           (scan on push, keep last 5 images)
#   Security group   finbert-sg            (inbound TCP 80 from 0.0.0.0/0)
#   Log group        /ecs/finbert-api      (1-day retention)
#   ECS cluster      finbert-cluster       (Fargate)
#   Task definition  finbert-api           (0.5 vCPU / 2 GB, non-root, read-only rootfs)
#   ECS service      finbert-api-service   (desiredCount 0 until CI pushes an image)
#
# Idempotent: re-running skips anything that already exists.
# Usage:   cd starter && AWS_REGION=us-east-1 bash aws/setup.sh
# Undo:    bash aws/teardown.sh
#
# Cost while the service runs 1 task (us-east-1, on-demand, 2026 list prices):
#   Fargate 0.5 vCPU + 2 GB ~ $0.029/h, public IPv4 ~ $0.005/h  => ~ $0.034/h (~$0.82/day)
#   ECR storage ~ $0.10/GB-month. Scale to 0 or tear down when you step away.
set -euo pipefail

REGION="${AWS_REGION:-us-east-1}"
export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION" AWS_PAGER=""

ECR_REPOSITORY=finbert-api
SG_NAME=finbert-sg
CLUSTER=finbert-cluster
TASK_FAMILY=finbert-api
SERVICE=finbert-api-service
LOG_GROUP=/ecs/finbert-api
EXEC_ROLE=ecsTaskExecutionRole
# Generic tag only: no personal information in resource names or tags.
TAGS_KV="Key=Project,Value=finbert-mlops"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

log() { printf '\n==> %s\n' "$*"; }

log "Checking identity and region"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
ECR_REGISTRY="${ACCOUNT_ID}.dkr.ecr.${REGION}.amazonaws.com"
echo "Account ${ACCOUNT_ID}, region ${REGION}"

# --- 1. ECR repository -------------------------------------------------------
log "ECR repository ${ECR_REPOSITORY}"
if aws ecr describe-repositories --repository-names "$ECR_REPOSITORY" >/dev/null 2>&1; then
  echo "exists"
else
  # MUTABLE because the pipeline re-pushes :latest; the SHA tags stay unique.
  aws ecr create-repository \
    --repository-name "$ECR_REPOSITORY" \
    --image-tag-mutability MUTABLE \
    --image-scanning-configuration scanOnPush=true \
    --encryption-configuration encryptionType=AES256 \
    --tags "$TAGS_KV" >/dev/null
  echo "created"
fi
aws ecr put-lifecycle-policy --repository-name "$ECR_REPOSITORY" --lifecycle-policy-text '{
  "rules": [{
    "rulePriority": 1,
    "description": "Keep only the 5 most recent images (storage cost)",
    "selection": {"tagStatus": "any", "countType": "imageCountMoreThan", "countNumber": 5},
    "action": {"type": "expire"}
  }]
}' >/dev/null
echo "lifecycle policy set (keep 5 images)"

# --- 2. Networking: default VPC + finbert-sg ---------------------------------
log "Default VPC and subnets"
VPC_ID="$(aws ec2 describe-vpcs --filters Name=is-default,Values=true \
  --query 'Vpcs[0].VpcId' --output text)"
if [[ -z "$VPC_ID" || "$VPC_ID" == "None" ]]; then
  echo "ERROR: no default VPC in ${REGION}. Create one with: aws ec2 create-default-vpc" >&2
  exit 1
fi
SUBNETS="$(aws ec2 describe-subnets \
  --filters Name=vpc-id,Values="$VPC_ID" Name=default-for-az,Values=true \
  --query 'Subnets[0:2].SubnetId' --output text | tr '\t' ',')"
echo "VPC ${VPC_ID}, subnets ${SUBNETS}"

log "Security group ${SG_NAME}"
SG_ID="$(aws ec2 describe-security-groups \
  --filters Name=vpc-id,Values="$VPC_ID" Name=group-name,Values="$SG_NAME" \
  --query 'SecurityGroups[0].GroupId' --output text)"
if [[ "$SG_ID" == "None" || -z "$SG_ID" ]]; then
  SG_ID="$(aws ec2 create-security-group \
    --group-name "$SG_NAME" \
    --description "finbert-api inbound HTTP 80" \
    --vpc-id "$VPC_ID" \
    --tag-specifications "ResourceType=security-group,Tags=[{${TAGS_KV}}]" \
    --query GroupId --output text)"
  echo "created ${SG_ID}"
else
  echo "exists ${SG_ID}"
fi
# Rubric requires 0.0.0.0/0. For a tighter lab, use your own /32 instead.
aws ec2 authorize-security-group-ingress --group-id "$SG_ID" \
  --ip-permissions 'IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=0.0.0.0/0,Description="HTTP to finbert-api"}]' \
  >/dev/null 2>&1 && echo "ingress tcp/80 added" || echo "ingress tcp/80 already present"

# --- 3. CloudWatch log group -------------------------------------------------
log "Log group ${LOG_GROUP}"
if aws logs describe-log-groups --log-group-name-prefix "$LOG_GROUP" \
     --query "logGroups[?logGroupName=='${LOG_GROUP}'] | length(@)" --output text | grep -q '^1$'; then
  echo "exists"
else
  aws logs create-log-group --log-group-name "$LOG_GROUP" --tags Project=finbert-mlops
  echo "created"
fi
aws logs put-retention-policy --log-group-name "$LOG_GROUP" --retention-in-days 1

# --- 4. Task execution role (pull from ECR, write logs) ----------------------
log "Task execution role ${EXEC_ROLE}"
EXEC_POLICY_ARN=arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy
iam_help() {
  echo "ERROR: $1. Create the role once from the ECS console" >&2
  echo "(Task definitions > Create > Task execution role: 'Create new role'), then re-run." >&2
  exit 1
}
if EXEC_ROLE_ARN="$(aws iam get-role --role-name "$EXEC_ROLE" --query Role.Arn --output text 2>/dev/null)"; then
  echo "exists ${EXEC_ROLE_ARN}"
else
  echo "not found, creating (the lab may deny IAM writes)"
  EXEC_ROLE_ARN="$(aws iam create-role --role-name "$EXEC_ROLE" \
    --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},"Action":"sts:AssumeRole"}]}' \
    --tags "$TAGS_KV" --query Role.Arn --output text)" || iam_help "cannot create ${EXEC_ROLE}"
  echo "created ${EXEC_ROLE_ARN}"
  CREATED_ROLE=1
fi
# Idempotent: make sure the role can pull from ECR and write CloudWatch logs.
if ! aws iam list-attached-role-policies --role-name "$EXEC_ROLE" \
       --query "AttachedPolicies[?PolicyArn=='${EXEC_POLICY_ARN}'] | length(@)" --output text | grep -q '^1$'; then
  aws iam attach-role-policy --role-name "$EXEC_ROLE" --policy-arn "$EXEC_POLICY_ARN" \
    || iam_help "cannot attach AmazonECSTaskExecutionRolePolicy to ${EXEC_ROLE}"
  echo "attached AmazonECSTaskExecutionRolePolicy"
fi
if [[ "${CREATED_ROLE:-0}" == "1" ]]; then
  echo "waiting 10s for IAM propagation"; sleep 10
fi

# --- 5. ECS cluster ----------------------------------------------------------
log "ECS cluster ${CLUSTER}"
STATUS="$(aws ecs describe-clusters --clusters "$CLUSTER" \
  --query 'clusters[0].status' --output text 2>/dev/null || true)"
if [[ "$STATUS" == "ACTIVE" ]]; then
  echo "exists"
else
  aws ecs create-cluster --cluster-name "$CLUSTER" \
    --capacity-providers FARGATE \
    --default-capacity-provider-strategy capacityProvider=FARGATE,weight=1 \
    --settings name=containerInsights,value=disabled \
    --tags key=Project,value=finbert-mlops >/dev/null
  echo "created"
fi

# --- 6. Task definition ------------------------------------------------------
log "Task definition ${TASK_FAMILY}"
TD_FILE="$(mktemp)"
trap 'rm -f "$TD_FILE"' EXIT
sed -e "s|__EXECUTION_ROLE_ARN__|${EXEC_ROLE_ARN}|" \
    -e "s|__ECR_REGISTRY__|${ECR_REGISTRY}|" \
    -e "s|__AWS_REGION__|${REGION}|" \
    "${SCRIPT_DIR}/task-definition.template.json" > "$TD_FILE"
TD_ARN="$(aws ecs register-task-definition --cli-input-json "file://${TD_FILE}" \
  --tags key=Project,value=finbert-mlops \
  --query taskDefinition.taskDefinitionArn --output text)"
echo "registered ${TD_ARN}"

# --- 7. ECS service ----------------------------------------------------------
log "ECS service ${SERVICE}"
SVC_STATUS="$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].status' --output text 2>/dev/null || true)"
if [[ "$SVC_STATUS" == "ACTIVE" ]]; then
  echo "exists (not modified; CI deploys new revisions)"
else
  # desiredCount 0: no image exists until the first pipeline run, which sets it to 1.
  # min 0 / max 100 %: replace the task in place (no 2nd task during deploys:
  # lower cost and concurrency, at the price of ~1-2 min downtime per deploy).
  # Circuit breaker rolls back automatically if a new revision never becomes healthy.
  aws ecs create-service \
    --cluster "$CLUSTER" \
    --service-name "$SERVICE" \
    --task-definition "$TASK_FAMILY" \
    --desired-count 0 \
    --launch-type FARGATE \
    --platform-version LATEST \
    --network-configuration "awsvpcConfiguration={subnets=[${SUBNETS}],securityGroups=[${SG_ID}],assignPublicIp=ENABLED}" \
    --deployment-configuration "minimumHealthyPercent=0,maximumPercent=100,deploymentCircuitBreaker={enable=true,rollback=true}" \
    --tags key=Project,value=finbert-mlops >/dev/null
  echo "created (desiredCount=0)"
fi

# --- Validation ----------------------------------------------------------------
log "Validation"
aws ecr describe-repositories --repository-names "$ECR_REPOSITORY" \
  --query 'repositories[0].[repositoryName,repositoryUri]' --output text
aws ec2 describe-security-groups --group-ids "$SG_ID" \
  --query 'SecurityGroups[0].[GroupName,IpPermissions[0].FromPort,IpPermissions[0].IpRanges[0].CidrIp]' --output text
aws ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].[clusterName,status]' --output text
aws ecs describe-task-definition --task-definition "$TASK_FAMILY" \
  --query 'taskDefinition.[family,revision,cpu,memory]' --output text
aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
  --query 'services[0].[serviceName,status,desiredCount,runningCount]' --output text

cat <<EOF

Done. Next: add the GitHub secrets (run from the repo; gh prompts for each
value so keys never land in shell history):
  gh secret set AWS_ACCESS_KEY_ID
  gh secret set AWS_SECRET_ACCESS_KEY
  gh secret set AWS_SESSION_TOKEN
  gh secret set AWS_REGION   --body "${REGION}"
  gh secret set ECR_REGISTRY --body "${ECR_REGISTRY}"
Then push to main. After the deploy job succeeds: bash aws/endpoint.sh
EOF
