#!/usr/bin/env bash
# Print the public URL of the running finbert-api task and probe /health.
# Usage: bash aws/endpoint.sh
set -euo pipefail
export AWS_REGION="${AWS_REGION:-us-east-1}" AWS_DEFAULT_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""
CLUSTER=finbert-cluster SERVICE=finbert-api-service

TASK_ARN="$(aws ecs list-tasks --cluster "$CLUSTER" --service-name "$SERVICE" \
  --desired-status RUNNING --query 'taskArns[0]' --output text)"
if [[ "$TASK_ARN" == "None" || -z "$TASK_ARN" ]]; then
  echo "No running task. Check: aws ecs describe-services --cluster $CLUSTER --services $SERVICE --query 'services[0].events[0:5]'" >&2
  exit 1
fi
ENI_ID="$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" \
  --query "tasks[0].attachments[0].details[?name=='networkInterfaceId'].value" --output text)"
PUBLIC_IP="$(aws ec2 describe-network-interfaces --network-interface-ids "$ENI_ID" \
  --query 'NetworkInterfaces[0].Association.PublicIp' --output text)"
echo "Endpoint: http://${PUBLIC_IP}"
curl -fsS --max-time 5 "http://${PUBLIC_IP}/health" && echo
curl -fsS --max-time 15 -X POST "http://${PUBLIC_IP}/predict" \
  -H 'content-type: application/json' \
  -d '{"text":"Quarterly earnings beat analyst expectations by wide margin."}' && echo
