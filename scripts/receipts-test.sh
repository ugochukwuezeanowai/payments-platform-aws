#!/usr/bin/env bash
# Receipts test.
#   bash scripts/receipts-test.sh prepare   once, BEFORE the receipts stack exists: mark receipts
#                                           left over from earlier load tests as published, so
#                                           they are not all sent when the relay first starts
#   bash scripts/receipts-test.sh           the test, after the stack is up and the email address is verified
#
# The test:
#   A. 20 transfers, email working: every transfer gets exactly one receipt, how fast
#   B. email broken on purpose, 10 transfers: the receipts must wait in the dead-letter queue
#   C. email fixed, dead-letter queue moved back: all 10 receipts must arrive, none lost
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "${1:-}" = "prepare" ]; then
  PYCODE='
import os, psycopg
from app.common import _credentials
with psycopg.connect(host=os.environ["DB_HOST"], port=5432, dbname=os.environ.get("DB_NAME", "ledger"),
                     sslmode="require", connect_timeout=10, **_credentials()) as c:
    n = c.execute("UPDATE outbox SET published_at = now() WHERE published_at IS NULL").rowcount
print("old receipts marked as published:", n)
' bash scripts/run-task.sh inline
  exit $?
fi

out() { (cd terraform && terraform output -raw "$1"); }
FUNC=$(out receipts_function_name)
DLQ_URL=$(out receipts_dlq_url)
DLQ_ARN=$(out receipts_dlq_arn)
Q_ARN=$(out receipts_queue_arn)
EMAIL=$(aws lambda get-function-configuration --function-name "$FUNC" --query 'Environment.Variables.RECEIPT_EMAIL' --output text)

STATUS=$(aws sesv2 get-email-identity --email-identity "$EMAIL" --query VerifiedForSendingStatus --output text 2>/dev/null || echo "missing")
if [ "$STATUS" != "True" ]; then
  echo "The email address is not verified yet (status: $STATUS). Click the link in the verification email, then run this again."
  exit 1
fi

set_force_fail() {
  local envjson
  envjson=$(aws lambda get-function-configuration --function-name "$FUNC" --query 'Environment' --output json |
    python3 -c "import sys,json; e=json.load(sys.stdin); e['Variables']['FORCE_FAIL']='$1'; print(json.dumps(e))")
  aws lambda update-function-configuration --function-name "$FUNC" --environment "$envjson" >/dev/null
  aws lambda wait function-updated --function-name "$FUNC"
}
trap 'set_force_fail false >/dev/null 2>&1 || true' EXIT

dlq_count() {
  aws sqs get-queue-attributes --queue-url "$DLQ_URL" --attribute-names ApproximateNumberOfMessages \
    --query 'Attributes.ApproximateNumberOfMessages' --output text
}

cat > /tmp/analyze.py <<'PY'
import json, statistics, sys
result = json.load(open(sys.argv[1]))
logs = json.load(open(sys.argv[2]))
created = {t: c for t, c, _ in result["transfers"]}
sent = {}
for ts, message in logs:
    try:
        item = json.loads(message)
    except ValueError:
        continue
    if item.get("event") == "receipt_sent" and item.get("transfer_id") in created:
        sent.setdefault(item["transfer_id"], []).append(ts)
delivered = len(sent)
duplicates = sum(len(v) - 1 for v in sent.values())
lat = [(min(v) - created[t]) / 1000 for t, v in sent.items()]
print(f"delivered={delivered} duplicates={duplicates} median_s={statistics.median(lat) if lat else 0:.1f} max_s={max(lat) if lat else 0:.1f}")
PY

# send_transfers COUNT NAME  ->  runs the transfers, keeps the RESULT line in /tmp/NAME.json
send_transfers() {
  TASK_ENV="COUNT=$1" bash scripts/run-task.sh app.receipts_test | tee "/tmp/$2.out"
  grep '^RESULT ' "/tmp/$2.out" | sed 's/^RESULT //' > "/tmp/$2.json"
}

# receipts_seen NAME START_MS -> prints "delivered=.. duplicates=.. median_s=.. max_s=.."
receipts_seen() {
  aws logs filter-log-events --log-group-name "/aws/lambda/$FUNC" --start-time "$2" \
    --filter-pattern '"receipt_sent"' --query 'events[].[timestamp,message]' --output json > "/tmp/$1.logs"
  python3 /tmp/analyze.py "/tmp/$1.json" "/tmp/$1.logs"
}

field() { echo "$1" | tr ' ' '\n' | grep "^$2=" | cut -d= -f2; }

T0=$(date +%s%3N)

echo "== A. 20 transfers with email working"
send_transfers 20 partA
for _ in $(seq 1 24); do
  A=$(receipts_seen partA "$T0")
  [ "$(field "$A" delivered)" = "20" ] && break
  sleep 10
done
echo "$A"
A_DLQ=$(dlq_count)
echo "dead-letter queue holds: $A_DLQ"

echo
echo "== B. Email broken on purpose, 10 transfers"
set_force_fail true
T1=$(date +%s%3N)
send_transfers 10 partB
echo "waiting for the failed receipts to reach the dead-letter queue..."
for _ in $(seq 1 60); do
  [ "$(dlq_count)" -ge 10 ] && break
  sleep 10
done
B_DLQ=$(dlq_count)
B=$(receipts_seen partB "$T1")
echo "dead-letter queue holds: $B_DLQ"
echo "$B"

echo
echo "== C. Email fixed, dead-letter queue moved back to the queue"
set_force_fail false
T2=$(date +%s%3N)
aws sqs start-message-move-task --source-arn "$DLQ_ARN" --destination-arn "$Q_ARN" >/dev/null
for _ in $(seq 1 36); do
  C=$(receipts_seen partB "$T1")
  [ "$(field "$C" delivered)" = "10" ] && break
  sleep 10
done
C_DLQ=$(dlq_count)
echo "$C"
echo "dead-letter queue holds: $C_DLQ"
RECOVERY=$(( ($(date +%s%3N) - T2) / 1000 ))

echo
echo "== Summary"
echo "A: 20 transfers -> $(field "$A" delivered) receipts sent, $(field "$A" duplicates) duplicates, median $(field "$A" median_s) s, slowest $(field "$A" max_s) s after the transfer"
echo "B: email broken -> $(field "$B" delivered) receipts sent, $B_DLQ held safely in the dead-letter queue"
echo "C: email fixed -> $(field "$C" delivered) of 10 receipts sent after the move back, $C_DLQ left in the dead-letter queue, recovery took about ${RECOVERY} s"
if [ "$(field "$A" delivered)" = "20" ] && [ "$B_DLQ" = "10" ] && [ "$(field "$B" delivered)" = "0" ] && [ "$(field "$C" delivered)" = "10" ] && [ "$C_DLQ" = "0" ]; then
  echo "NO RECEIPT LOST"
else
  echo "CHECK THE NUMBERS ABOVE"
  exit 1
fi
