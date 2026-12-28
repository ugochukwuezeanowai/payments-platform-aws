#!/usr/bin/env bash
# Run a one-off task inside the platform's network, wait for it, and print its output.
#   bash scripts/run-task.sh app.migrate     load the ledger tables
#   bash scripts/run-task.sh app.smoke       end-to-end check through the load balancer
# Run it from anywhere; it reads the cluster, subnets and load balancer from Terraform outputs.
set -euo pipefail

MODULE="${1:?usage: run-task.sh <python module, e.g. app.smoke>}"
cd "$(dirname "$0")/../terraform"

CLUSTER=$(terraform output -raw ecs_cluster_name)
TASKDEF=$(terraform output -raw tools_task_definition)
SG=$(terraform output -raw app_security_group_id)
ALB=$(terraform output -raw alb_dns_name)
SUBNETS=$(terraform output -json app_subnet_ids | python3 -c 'import sys,json;print(",".join(json.load(sys.stdin)))')

# Optional: PROBE_SECONDS=600 bash scripts/run-task.sh app.failover_probe  (how long the probe runs)
EXTRA=""
if [ -n "${PROBE_SECONDS:-}" ]; then EXTRA=",{\"name\":\"PROBE_SECONDS\",\"value\":\"${PROBE_SECONDS}\"}"; fi
OVERRIDES=$(printf '{"containerOverrides":[{"name":"app","command":["python","-m","%s"],"environment":[{"name":"BASE_URL","value":"http://%s"}%s]}]}' "$MODULE" "$ALB" "$EXTRA")

TASK_ARN=$(aws ecs run-task --cluster "$CLUSTER" --launch-type FARGATE --task-definition "$TASKDEF" \
  --network-configuration "awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$SG],assignPublicIp=DISABLED}" \
  --overrides "$OVERRIDES" --query 'tasks[0].taskArn' --output text)
echo "started task ${TASK_ARN##*/}, waiting for it to finish..."

aws ecs wait tasks-stopped --cluster "$CLUSTER" --tasks "$TASK_ARN"
sleep 5

EXIT_CODE=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" --query 'tasks[0].containers[0].exitCode' --output text)
aws logs get-log-events --log-group-name "/ecs/payments" --log-stream-name "tools/app/${TASK_ARN##*/}" \
  --query 'events[].message' --output text | tr '\t' '\n' || true
echo "exit code: $EXIT_CODE"
[ "$EXIT_CODE" = "0" ]
