#!/usr/bin/env bash
# Pause (0) or resume (1) the service without deleting anything.
# Paused cost: ECR storage only (cents). Usage: bash aws/scale.sh 0|1
set -euo pipefail
export AWS_REGION="${AWS_REGION:-us-east-1}" AWS_DEFAULT_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""
COUNT="${1:?usage: scale.sh 0|1}"
[[ "$COUNT" =~ ^[01]$ ]] || { echo "count must be 0 or 1 (lab budget)" >&2; exit 1; }
aws ecs update-service --cluster finbert-cluster --service finbert-api-service \
  --desired-count "$COUNT" --query 'service.[serviceName,desiredCount]' --output text
aws ecs wait services-stable --cluster finbert-cluster --services finbert-api-service
aws ecs describe-services --cluster finbert-cluster --services finbert-api-service \
  --query 'services[0].[desiredCount,runningCount]' --output text
