#!/usr/bin/env bash
# Run a one-off task inside the platform's network, wait for it, and print its output.
#   bash scripts/run-task.sh app.migrate     load the ledger tables
#   bash scripts/run-task.sh app.smoke       end-to-end check through the load balancer
# Optional settings, given before the command:
#   TASK_ENV="NAME=value;NAME2=value2"   environment variables for the task (for example PHASES=40:120,120:480)
#   PROBE_SECONDS=600                    how long the failover probe runs
#   TASK_CPU=1024 TASK_MEMORY=2048       a bigger machine for the task (Fargate sizes)
#   PYCODE="print('hi')"                 run this Python code instead of the module (the module name is then ignored)
# Run it from anywhere; it reads the cluster, subnets and load balancer from Terraform outputs.
set -euo pipefail

MODULE="${1:?usage: run-task.sh <python module, e.g. app.smoke>}"
cd "$(dirname "$0")/../terraform"

CLUSTER=$(terraform output -raw ecs_cluster_name)
TASKDEF=$(terraform output -raw tools_task_definition)
SG=$(terraform output -raw app_security_group_id)
ALB=$(terraform output -raw alb_dns_name)
SUBNETS=$(terraform output -json app_subnet_ids | python3 -c 'import sys,json;print(",".join(json.load(sys.stdin)))')

OVERRIDES=$(MODULE="$MODULE" ALB="$ALB" PYCODE="${PYCODE:-}" python3 - <<'PY'
import json, os
env = [{"name": "BASE_URL", "value": "http://" + os.environ["ALB"]}]
if os.environ.get("PROBE_SECONDS"):
    env.append({"name": "PROBE_SECONDS", "value": os.environ["PROBE_SECONDS"]})
for pair in filter(None, os.environ.get("TASK_ENV", "").split(";")):
    name, value = pair.split("=", 1)
    env.append({"name": name.strip(), "value": value.strip()})
command = ["python", "-c", os.environ["PYCODE"]] if os.environ.get("PYCODE") else ["python", "-m", os.environ["MODULE"]]
overrides = {"containerOverrides": [{"name": "app", "command": command, "environment": env}]}
if os.environ.get("TASK_CPU"):
    overrides["cpu"] = os.environ["TASK_CPU"]
if os.environ.get("TASK_MEMORY"):
    overrides["memory"] = os.environ["TASK_MEMORY"]
print(json.dumps(overrides))
PY
)

TASK_ARN=$(aws ecs run-task --cluster "$CLUSTER" --launch-type FARGATE --task-definition "$TASKDEF" \
  --network-configuration "awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$SG],assignPublicIp=DISABLED}" \
  --overrides "$OVERRIDES" --query 'tasks[0].taskArn' --output text)
echo "started task ${TASK_ARN##*/}, waiting for it to finish..."

# Poll for up to an hour (the built-in waiter gives up after 10 minutes).
for _ in $(seq 1 360); do
  STATUS=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" --query 'tasks[0].lastStatus' --output text)
  [ "$STATUS" = "STOPPED" ] && break
  sleep 10
done
sleep 5

EXIT_CODE=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$TASK_ARN" --query 'tasks[0].containers[0].exitCode' --output text)
aws logs get-log-events --log-group-name "/ecs/payments" --log-stream-name "tools/app/${TASK_ARN##*/}" \
  --query 'events[].message' --output text | tr '\t' '\n' || true
echo "exit code: $EXIT_CODE"
[ "$EXIT_CODE" = "0" ]
