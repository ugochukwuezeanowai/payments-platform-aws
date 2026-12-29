"""One-off task: create COUNT transfers through the load balancer, then report how long each
receipt message took to reach the queue.

Run with: python -m app.receipts_test      (BASE_URL is set by the run script; COUNT defaults to 20)

Every transfer goes from one funded-by-definition treasury account to one receiver, so each
creates exactly one outbox row and therefore exactly one receipt. The last line, RESULT, lists
[transfer id, created time, published time] in milliseconds so the test script can match each
transfer to the log line that says its email was sent."""
import json
import os
import statistics
import sys
import time
import uuid

from .guarantees import connect, new_account, request

COUNT = int(os.environ.get("COUNT", "20"))
WAIT_SECONDS = 120


def main():
    run = uuid.uuid4().hex[:8]
    with connect() as conn:
        treasury = str(conn.execute(
            "INSERT INTO accounts (owner_ref, currency, allow_negative) "
            "VALUES (%s, 'NGN', true) RETURNING id", (f"receipts-treasury-{run}",)).fetchone()[0])
    receiver = new_account(f"receipts-receiver-{run}")

    ids = []
    for i in range(COUNT):
        status, body, _ = request(
            "POST", "/transfers",
            {"from": treasury, "to": receiver, "amount_minor": 100, "currency": "NGN"},
            key=f"receipt-{run}-{i}",
        )
        if status != 201:
            print(f"transfer {i} failed: {status} {body}")
            return 1
        ids.append(body["transfer_id"])
    print(f"created {len(ids)} transfers")

    deadline = time.time() + WAIT_SECONDS
    rows = []
    while time.time() < deadline:
        with connect() as conn:
            rows = conn.execute(
                "SELECT payload->>'transfer_id', extract(epoch from created_at) * 1000, "
                "extract(epoch from published_at) * 1000 FROM outbox "
                "WHERE payload->>'transfer_id' = ANY(%s)", (ids,)).fetchall()
        if len(rows) == len(ids) and all(r[2] is not None for r in rows):
            break
        time.sleep(1)
    published = [r for r in rows if r[2] is not None]
    lags = [r[2] - r[1] for r in published]
    print(f"outbox rows: {len(rows)}   published to the queue: {len(published)}")
    if lags:
        print(f"relay lag: median {statistics.median(lags):.0f} ms   max {max(lags):.0f} ms")
    print("RESULT " + json.dumps({"run": run, "transfers": [[r[0], int(r[1]), int(r[2]) if r[2] else None] for r in rows]}))
    return 0 if len(published) == len(ids) == COUNT else 1


if __name__ == "__main__":
    sys.exit(main())
