#!/usr/bin/env bash
# Delete everything aws/setup.sh created. Safe to re-run; missing items are skipped.
# Usage: bash aws/teardown.sh           (asks for confirmation)
#        bash aws/teardown.sh --yes     (no prompt)
# Optional: DELETE_EXEC_ROLE=1 also removes ecsTaskExecutionRole (only if
# setup.sh created it; leave it if it pre-existed in the lab account).
set -uo pipefail
export AWS_REGION="${AWS_REGION:-us-east-1}" AWS_DEFAULT_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""

ECR_REPOSITORY=finbert-api SG_NAME=finbert-sg CLUSTER=finbert-cluster
TASK_FAMILY=finbert-api SERVICE=finbert-api-service LOG_GROUP=/ecs/finbert-api
EXEC_ROLE=ecsTaskExecutionRole

log() { printf '\n==> %s\n' "$*"; }

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)" || exit 1
echo "About to DELETE finbert resources in account ${ACCOUNT_ID}, region ${AWS_REGION}:"
echo "  ECS service ${SERVICE}, cluster ${CLUSTER}, task definitions ${TASK_FAMILY}:*"
echo "  ECR repo ${ECR_REPOSITORY} (ALL images), security group ${SG_NAME}, log group ${LOG_GROUP}"
if [[ "${1:-}" != "--yes" ]]; then
  read -r -p "Type 'delete' to continue: " ans
  [[ "$ans" == "delete" ]] || { echo "Aborted."; exit 1; }
fi

log "ECS service"
if [[ "$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
        --query 'services[0].status' --output text 2>/dev/null)" == "ACTIVE" ]]; then
  aws ecs update-service --cluster "$CLUSTER" --service "$SERVICE" --desired-count 0 >/dev/null
  aws ecs delete-service --cluster "$CLUSTER" --service "$SERVICE" --force >/dev/null
  echo "deleting; waiting for tasks to stop and the service to go inactive..."
  aws ecs wait services-inactive --cluster "$CLUSTER" --services "$SERVICE" || true
else
  echo "not found"
fi

log "Task definitions"
for td in $(aws ecs list-task-definitions --family-prefix "$TASK_FAMILY" --status ACTIVE \
              --query 'taskDefinitionArns[]' --output text); do
  aws ecs deregister-task-definition --task-definition "$td" >/dev/null && echo "deregistered $td"
done
INACTIVE="$(aws ecs list-task-definitions --family-prefix "$TASK_FAMILY" --status INACTIVE \
              --query 'taskDefinitionArns[]' --output text)"
if [[ -n "$INACTIVE" ]]; then
  # delete-task-definitions accepts at most 10 ARNs per call.
  echo "$INACTIVE" | tr '\t' '\n' | xargs -n 10 aws ecs delete-task-definitions \
    --query 'failures' --output text --task-definitions >/dev/null && echo "deleted inactive revisions"
fi

log "ECS cluster"
if [[ "$(aws ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].status' --output text 2>/dev/null)" == "ACTIVE" ]]; then
  aws ecs delete-cluster --cluster "$CLUSTER" >/dev/null && echo "deleted"
else
  echo "not found"
fi

log "ECR repository (and all images)"
aws ecr delete-repository --repository-name "$ECR_REPOSITORY" --force >/dev/null 2>&1 \
  && echo "deleted" || echo "not found"

log "Security group"
VPC_ID="$(aws ec2 describe-vpcs --filters Name=is-default,Values=true --query 'Vpcs[0].VpcId' --output text)"
SG_ID="$(aws ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC_ID" Name=group-name,Values="$SG_NAME" \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null)"
if [[ -n "$SG_ID" && "$SG_ID" != "None" ]]; then
  # The task ENI can take a minute to release after the task stops.
  for i in $(seq 1 12); do
    if aws ec2 delete-security-group --group-id "$SG_ID" 2>/dev/null; then echo "deleted $SG_ID"; break; fi
    echo "still in use (ENI releasing), retry $i/12 in 10s"; sleep 10
  done
else
  echo "not found"
fi

log "CloudWatch log group"
aws logs delete-log-group --log-group-name "$LOG_GROUP" 2>/dev/null && echo "deleted" || echo "not found"

if [[ "${DELETE_EXEC_ROLE:-0}" == "1" ]]; then
  log "IAM role ${EXEC_ROLE}"
  aws iam detach-role-policy --role-name "$EXEC_ROLE" \
    --policy-arn arn:aws:iam::aws:policy/service-role/AmazonECSTaskExecutionRolePolicy 2>/dev/null
  aws iam delete-role --role-name "$EXEC_ROLE" 2>/dev/null && echo "deleted" || echo "not found"
fi

log "Verification (each line should be empty / None / INACTIVE)"
aws ecs describe-clusters --clusters "$CLUSTER" --query 'clusters[0].status' --output text 2>/dev/null
aws ecs list-task-definitions --family-prefix "$TASK_FAMILY" --query 'taskDefinitionArns' --output text
aws ecr describe-repositories --query "repositories[?repositoryName=='${ECR_REPOSITORY}'].repositoryName" --output text
aws ec2 describe-security-groups --filters Name=group-name,Values="$SG_NAME" --query 'SecurityGroups[].GroupId' --output text
aws logs describe-log-groups --log-group-name-prefix "$LOG_GROUP" --query 'logGroups[].logGroupName' --output text
aws ec2 describe-network-interfaces --filters Name=group-name,Values="$SG_NAME" --query 'NetworkInterfaces[].NetworkInterfaceId' --output text
echo
echo "Also: remove the AWS_* secrets from GitHub (gh secret delete AWS_ACCESS_KEY_ID ...),"
echo "and check Cost Explorer the next day."
