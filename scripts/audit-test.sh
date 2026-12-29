#!/usr/bin/env bash
# Alarm and audit test. Run after the stack is up and the alerts email subscription is confirmed.
#   bash scripts/audit-test.sh          (all three parts)
#   bash scripts/audit-test.sh trace    (part 3 only)
#
#   1. An alarm fires: break the receipt emails on purpose, send one transfer, and time how long
#      until the dead-letter-queue alarm goes off and sends its email. Then fix it and time the all-clear.
#   2. A finding fires: ask GuardDuty for a sample finding and check that it reaches the alerts email.
#   3. One transfer is traced from the request to the audit log: the ledger, the relay, the email
#      function's own log, and the account-wide audit trail, with timestamps.
set -euo pipefail
cd "$(dirname "$0")/.."

out() { (cd terraform && terraform output -raw "$1"); }
FUNC=$(out receipts_function_name)
DLQ_URL=$(out receipts_dlq_url)
DLQ_ARN=$(out receipts_dlq_arn)
Q_ARN=$(out receipts_queue_arn)
BUCKET=$(out audit_bucket_name)
TRAIL=$(out audit_trail_name)
ALARM="payments-receipts-dead-letter-queue-not-empty"
TOPIC_NAME="payments-alerts"

SUBS=$(aws sns list-subscriptions-by-topic --topic-arn "$(aws sns list-topics --query "Topics[?ends_with(TopicArn, ':$TOPIC_NAME')].TopicArn | [0]" --output text)" \
  --query 'Subscriptions[].SubscriptionArn' --output text)
if [ -z "$SUBS" ] || [[ "$SUBS" == *PendingConfirmation* ]]; then
  echo "The alerts email is not confirmed yet. Click the link in the AWS confirmation email, then run this again."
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

# seconds_between ISO_A MS_B  -> seconds from epoch-ms MS_B to the ISO time A
seconds_since() {
  python3 - "$1" "$2" <<'PY'
import sys
from datetime import datetime
iso, ms = sys.argv[1], int(sys.argv[2])
t = datetime.fromisoformat(iso.replace("Z", "+00:00")).timestamp()
print(f"{t - ms / 1000:.0f}")
PY
}

send_one() {
  TASK_ENV="COUNT=1" bash scripts/run-task.sh app.receipts_test | tee /tmp/audit_send.out >/dev/null
  grep '^RESULT ' /tmp/audit_send.out | sed 's/^RESULT //' > /tmp/audit_send.json
  python3 -c "import json;r=json.load(open('/tmp/audit_send.json'))['transfers'][0];print(r[0],r[1],r[2])"
}

state_of() { aws cloudwatch describe-alarms --alarm-names "$ALARM" --query 'MetricAlarms[0].StateValue' --output text; }

SEC_ALARM="not run"; SEC_OK="not run"; ACTION=""; FIRED="not run"; FAILED="not run"
if [ "${1:-}" != "trace" ]; then
echo "== 1. Alarm: receipt emails broken on purpose"
set_force_fail true
read -r TID1 CREATED1 _ <<<"$(send_one)"
echo "transfer sent; waiting for the alarm (this takes a few minutes)..."
for _ in $(seq 1 60); do
  [ "$(state_of)" = "ALARM" ] && break
  sleep 15
done
ALARM_AT=$(aws cloudwatch describe-alarm-history --alarm-name "$ALARM" --history-item-type StateUpdate \
  --query "AlarmHistoryItems[?contains(HistorySummary, 'to ALARM')] | [0].Timestamp" --output text)
ACTION=$(aws cloudwatch describe-alarm-history --alarm-name "$ALARM" --history-item-type Action \
  --query "AlarmHistoryItems[?contains(HistorySummary, 'Successfully')] | [0].HistorySummary" --output text | cut -c1-40)
SEC_ALARM=$(seconds_since "$ALARM_AT" "$CREATED1")
echo "alarm went to ALARM $SEC_ALARM s after the transfer; notification: ${ACTION:-none recorded}"

echo "fixing the email and moving the waiting receipt back..."
FIXED_MS=$(date +%s%3N)
set_force_fail false
aws sqs start-message-move-task --source-arn "$DLQ_ARN" --destination-arn "$Q_ARN" >/dev/null
for _ in $(seq 1 60); do
  [ "$(state_of)" = "OK" ] && break
  sleep 15
done
OK_AT=$(aws cloudwatch describe-alarm-history --alarm-name "$ALARM" --history-item-type StateUpdate \
  --query "AlarmHistoryItems[?contains(HistorySummary, 'to OK')] | [0].Timestamp" --output text)
SEC_OK=$(seconds_since "$OK_AT" "$FIXED_MS")
echo "alarm returned to OK $SEC_OK s after the fix"

echo
echo "== 2. GuardDuty sample finding"
DET=$(aws guardduty list-detectors --query 'DetectorIds[0]' --output text)
GD_START=$(date -u +%Y-%m-%dT%H:%M:%SZ)
aws guardduty create-sample-findings --detector-id "$DET" --finding-types 'Backdoor:EC2/C&CActivity.B!DNS'
FIRED=0
for _ in $(seq 1 20); do
  FIRED=$(aws cloudwatch get-metric-statistics --namespace AWS/Events --metric-name TriggeredRules \
    --dimensions Name=RuleName,Value=payments-guardduty-findings --start-time "$GD_START" \
    --end-time "$(date -u -d '+2 minutes' +%Y-%m-%dT%H:%M:%SZ)" --period 60 --statistics Sum \
    --query 'sum(Datapoints[].Sum)' --output text)
  [ "${FIRED%.*}" -ge 1 ] 2>/dev/null && break
  sleep 15
done
FAILED=$(aws cloudwatch get-metric-statistics --namespace AWS/Events --metric-name FailedInvocations \
  --dimensions Name=RuleName,Value=payments-guardduty-findings --start-time "$GD_START" \
  --end-time "$(date -u -d '+2 minutes' +%Y-%m-%dT%H:%M:%SZ)" --period 60 --statistics Sum \
  --query 'sum(Datapoints[].Sum)' --output text)
echo "sample finding raised; alert rule fired ${FIRED} time(s), failed deliveries: ${FAILED}"
fi

echo
echo "== 3. Trace one transfer from request to audit log"
T_START=$(date -u +%Y-%m-%dT%H:%M:%SZ)
LOG_START=$(date +%s%3N)
read -r TID CREATED PUBLISHED <<<"$(send_one)"
echo "transfer $TID created; waiting for the receipt log line and the audit trail..."

SENT_MS=""
for _ in $(seq 1 20); do
  SENT_MS=$(aws logs filter-log-events --log-group-name "/aws/lambda/$FUNC" --start-time "$LOG_START" \
    --filter-pattern "\"$TID\"" --query 'events[?contains(message, `receipt_sent`)] | [0].timestamp' --output text | grep -E '^[0-9]+$' | head -1 || true)
  [ "$SENT_MS" != "None" ] && [ -n "$SENT_MS" ] && break
  sleep 5
done

AUDIT=""
for _ in $(seq 1 40); do
  aws cloudtrail lookup-events --start-time "$T_START" --lookup-attributes AttributeKey=EventSource,AttributeValue=ses.amazonaws.com --max-results 50 --output json > /tmp/audit_events.json || true
  AUDIT=$(python3 - "$CREATED" <<'PY'
import json, sys
created = int(sys.argv[1])
events = json.load(open("/tmp/audit_events.json")).get("Events", [])
rows = []
for e in events:
    detail = json.loads(e["CloudTrailEvent"])
    who = detail.get("userIdentity", {}).get("arn", "")
    if "payments-receipts-lambda" in who and detail["eventSource"] in ("ses.amazonaws.com",):
        t = e["EventTime"].timestamp() * 1000
        if t < created:
            continue
        rows.append((t, detail["eventSource"].split(".")[0].upper(), detail["eventName"], who.split("/")[-2]))
rows.sort()
for t, src, name, role in rows[:1]:
    print(f"{(t - created) / 1000:.1f}|{src} {name}|{role}")
PY
)
  [ -n "$AUDIT" ] && break
  sleep 30
done

DELIVERED=$(aws cloudtrail get-trail-status --name "$TRAIL" --query 'LatestDeliveryTime' --output text 2>/dev/null || echo "None")
OBJECTS=$(aws s3api list-objects-v2 --bucket "$BUCKET" --query 'length(Contents)' --output text 2>/dev/null || echo 0)

echo
echo "TRACE of one transfer (seconds after the transfer was committed)"
echo "  +0.0 s   transfer committed: two ledger entries and one receipt message, in one database transaction"
python3 - "$CREATED" "$PUBLISHED" "${SENT_MS:-None}" <<'PY'
import sys
c, p, s = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
print(f"  +{(p - c) / 1000:.1f} s   receipt message published to the queue by the relay")
if s != "None":
    print(f"  +{(int(s) - c) / 1000:.1f} s   email function logged the receipt as sent")
else:
    print("  (email function log line not found)")
PY
if [ -n "$AUDIT" ]; then
  echo "  +$(echo "$AUDIT" | cut -d'|' -f1) s   audit trail recorded: $(echo "$AUDIT" | cut -d'|' -f2) by the role $(echo "$AUDIT" | cut -d'|' -f3)"
else
  echo "  (audit trail has not shown the email event yet; run the lookup again in a few minutes)"
fi
echo "  audit archive bucket: $OBJECTS log file(s) delivered so far; latest delivery: $DELIVERED"

echo
echo "== Summary"
echo "Alarm: fired $SEC_ALARM s after a receipt failed (notification: ${ACTION:-none recorded}); cleared $SEC_OK s after the fix"
echo "GuardDuty: sample finding raised and the alert rule fired ${FIRED} time(s), ${FAILED} failed deliveries"
if [ -n "$AUDIT" ]; then echo "Audit: transfer traced through ledger, relay, email log and audit trail"; else echo "Audit: trail event not seen yet"; fi
