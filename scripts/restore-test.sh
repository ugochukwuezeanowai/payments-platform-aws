#!/usr/bin/env bash
# Backup restore test: bring the database back from its automated backups into a NEW
# instance, prove the restored data is identical to the live data, then delete the copy.
#   bash scripts/restore-test.sh
# Run it when nothing is writing to the ledger. It reads settings from Terraform outputs.
# Steps:
#   1. fingerprint the live ledger (row counts, sums, a hash of every account balance)
#   2. pick a restore point just after that, wait until backups cover it, restore to a new instance
#   3. fingerprint the restored copy from inside the VPC and compare the two
#   4. delete the restored copy (always, even if something failed)
set -euo pipefail

SRC="payments-db"
DST="payments-db-restore-test"
cd "$(dirname "$0")/../terraform"

CLUSTER=$(terraform output -raw ecs_cluster_name)
TASKDEF=$(terraform output -raw tools_task_definition)
SG=$(terraform output -raw app_security_group_id)
SUBNETS=$(terraform output -json app_subnet_ids | python3 -c 'import sys,json;print(",".join(json.load(sys.stdin)))')

CREATED=0
cleanup() {
  if [ "$CREATED" = "1" ]; then
    echo "deleting the restored copy..."
    aws rds delete-db-instance --db-instance-identifier "$DST" --skip-final-snapshot --delete-automated-backups >/dev/null || true
    aws rds wait db-instance-deleted --db-instance-identifier "$DST" || true
    echo "restored copy deleted"
    CREATED=0
  fi
}
trap cleanup EXIT

CODE=$(cat <<'PY'
import os, json, boto3, psycopg
s = json.loads(boto3.client("secretsmanager").get_secret_value(SecretId=os.environ["DB_SECRET_ARN"])["SecretString"])
c = psycopg.connect(host=os.environ["DB_HOST"], port=5432, dbname=os.environ.get("DB_NAME", "ledger"),
                    user=s["username"], password=s["password"], sslmode="require", connect_timeout=10)
q = lambda sql: c.execute(sql).fetchone()[0]
facts = {
    "accounts": q("SELECT count(*) FROM accounts"),
    "transfers": q("SELECT count(*) FROM transfers"),
    "ledger_entries": q("SELECT count(*) FROM ledger_entries"),
    "idempotency_keys": q("SELECT count(*) FROM idempotency_keys"),
    "outbox_rows": q("SELECT count(*) FROM outbox"),
    "entries_sum": int(q("SELECT coalesce(sum(amount_minor), 0) FROM ledger_entries")),
    "entries_abs_sum": int(q("SELECT coalesce(sum(abs(amount_minor)), 0) FROM ledger_entries")),
    "balances_hash": q("SELECT coalesce(md5(string_agg(id::text || ':' || balance_minor::text, ',' ORDER BY id)), '') FROM accounts"),
}
print("FACTS " + json.dumps(facts, sort_keys=True))
PY
)

# Run the fingerprint inside the VPC; $1 = database host to use (empty = the live one). Prints the FACTS line.
fingerprint() {
  local host="$1"
  local overrides
  overrides=$(CODE="$CODE" HOST="$host" python3 - <<'PY'
import json, os
env = []
if os.environ["HOST"]:
    env.append({"name": "DB_HOST", "value": os.environ["HOST"]})
print(json.dumps({"containerOverrides": [{"name": "app", "command": ["python", "-c", os.environ["CODE"]], "environment": env}]}))
PY
)
  local task
  task=$(aws ecs run-task --cluster "$CLUSTER" --launch-type FARGATE --task-definition "$TASKDEF" \
    --network-configuration "awsvpcConfiguration={subnets=[$SUBNETS],securityGroups=[$SG],assignPublicIp=DISABLED}" \
    --overrides "$overrides" --query 'tasks[0].taskArn' --output text)
  for _ in $(seq 1 90); do
    [ "$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task" --query 'tasks[0].lastStatus' --output text)" = "STOPPED" ] && break
    sleep 5
  done
  sleep 5
  local code
  code=$(aws ecs describe-tasks --cluster "$CLUSTER" --tasks "$task" --query 'tasks[0].containers[0].exitCode' --output text)
  local out
  out=$(aws logs get-log-events --log-group-name "/ecs/payments" --log-stream-name "tools/app/${task##*/}" \
    --query 'events[].message' --output text | tr '\t' '\n')
  if [ "$code" != "0" ]; then
    echo "fingerprint task failed (exit $code):" >&2
    echo "$out" | tail -15 >&2
    return 1
  fi
  echo "$out" | grep '^FACTS ' | sed 's/^FACTS //'
}

echo "== 1. Fingerprint of the live database"
LIVE=$(fingerprint "")
echo "$LIVE"

POINT=$(date -u +%Y-%m-%dT%H:%M:%SZ)
echo
echo "== 2. Restore to a new instance as of $POINT"
echo "waiting until backups cover that moment..."
for _ in $(seq 1 60); do
  LATEST=$(aws rds describe-db-instances --db-instance-identifier "$SRC" --query 'DBInstances[0].LatestRestorableTime' --output text)
  if [[ "$LATEST" > "$POINT" ]]; then break; fi
  sleep 20
done
echo "latest restorable time: $LATEST"

CLASS=$(aws rds describe-db-instances --db-instance-identifier "$SRC" --query 'DBInstances[0].DBInstanceClass' --output text)
DBSG=$(aws rds describe-db-instances --db-instance-identifier "$SRC" --query 'DBInstances[0].VpcSecurityGroups[0].VpcSecurityGroupId' --output text)
SUBGRP=$(aws rds describe-db-instances --db-instance-identifier "$SRC" --query 'DBInstances[0].DBSubnetGroup.DBSubnetGroupName' --output text)

START=$(date +%s)
aws rds restore-db-instance-to-point-in-time \
  --source-db-instance-identifier "$SRC" --target-db-instance-identifier "$DST" \
  --restore-time "$POINT" --db-instance-class "$CLASS" --db-subnet-group-name "$SUBGRP" \
  --vpc-security-group-ids "$DBSG" --no-multi-az --no-publicly-accessible \
  --tags Key=Name,Value=payments-restore-test >/dev/null
CREATED=1
aws rds wait db-instance-available --db-instance-identifier "$DST"
END=$(date +%s)
SECONDS_TAKEN=$((END - START))
echo "restored instance available after $SECONDS_TAKEN seconds ($((SECONDS_TAKEN / 60)) min $((SECONDS_TAKEN % 60)) s)"

RESTORED_HOST=$(aws rds describe-db-instances --db-instance-identifier "$DST" --query 'DBInstances[0].Endpoint.Address' --output text)

echo
echo "== 3. Fingerprint of the restored copy"
RESTORED=$(fingerprint "$RESTORED_HOST")
echo "$RESTORED"

echo
if [ "$LIVE" = "$RESTORED" ]; then
  echo "RESTORE MATCHES: the restored database is identical to the live one"
  RESULT=0
else
  echo "RESTORE DIFFERS"
  RESULT=1
fi
echo "restore time: ${SECONDS_TAKEN} seconds"
cleanup
exit $RESULT
