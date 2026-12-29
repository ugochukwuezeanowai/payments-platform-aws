"""Sends one receipt email per message from the receipts queue.

Messages that fail are reported back to the queue individually. After three failed tries the
queue moves the message to the dead-letter queue, where it waits until someone fixes the
cause and moves it back. Nothing is thrown away.

FORCE_FAIL=true makes every send fail on purpose; the receipts test uses it to simulate an
email outage."""
import json
import os

import boto3
from botocore.config import Config

ses = boto3.client("sesv2", config=Config(retries={"max_attempts": 8, "mode": "adaptive"}))
ADDRESS = os.environ["RECEIPT_EMAIL"]


def money(minor, currency):
    return f"{minor // 100}.{minor % 100:02d} {currency}"


def send_receipt(payload):
    amount = money(int(payload["amount_minor"]), payload["currency"])
    body = (
        f"Transfer completed\n\n"
        f"Reference:    {payload['transfer_id']}\n"
        f"From account: {payload['from']}\n"
        f"To account:   {payload['to']}\n"
        f"Amount:       {amount}\n"
    )
    ses.send_email(
        FromEmailAddress=ADDRESS,
        Destination={"ToAddresses": [ADDRESS]},
        Content={"Simple": {"Subject": {"Data": f"Receipt: {amount} transfer completed"},
                            "Body": {"Text": {"Data": body}}}},
    )


def handler(event, _context):
    failures = []
    for record in event["Records"]:
        transfer_id = None
        try:
            payload = json.loads(record["body"])["payload"]
            transfer_id = payload["transfer_id"]
            if os.environ.get("FORCE_FAIL") == "true":
                raise RuntimeError("forced failure (test)")
            send_receipt(payload)
            print(json.dumps({"event": "receipt_sent", "transfer_id": transfer_id}))
        except Exception as exc:  # noqa: BLE001 - report this message as failed, keep the rest of the batch
            print(json.dumps({"event": "receipt_failed", "transfer_id": transfer_id, "error": str(exc)[:200]}))
            failures.append({"itemIdentifier": record["messageId"]})
    return {"batchItemFailures": failures}
