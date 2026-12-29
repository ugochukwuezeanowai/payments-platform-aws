"""Outbox relay: moves receipt messages from the database to the queue.

The transfer and its receipt message are written in ONE database transaction (the outbox
table). This process then publishes the unpublished rows to SQS and marks them published.
A crash at any point leaves the row unpublished, so it is sent again, never lost.
The cost of that guarantee is that a message can, rarely, be sent twice (sent to the queue,
then the process dies before marking the row). Two copies of this run, one per zone;
FOR UPDATE SKIP LOCKED keeps them from taking the same rows.

Run with: python -m app.relay      (QUEUE_URL is set by the service definition)"""
import json
import os
import signal
import time

from .common import db, log

BATCH = 10  # the most SQS accepts in one call

_stop = False


def _on_term(*_):
    global _stop
    _stop = True


def relay_once(sqs, queue_url):
    """Publish one batch. Returns how many rows were published."""
    with db() as conn:
        rows = conn.execute(
            "SELECT id, topic, payload FROM outbox WHERE published_at IS NULL "
            "ORDER BY id LIMIT %s FOR UPDATE SKIP LOCKED", (BATCH,)
        ).fetchall()
        if not rows:
            return 0
        entries = [
            {"Id": str(row_id), "MessageBody": json.dumps({"outbox_id": row_id, "topic": topic, "payload": payload})}
            for row_id, topic, payload in rows
        ]
        response = sqs.send_message_batch(QueueUrl=queue_url, Entries=entries)
        failed = {item["Id"] for item in response.get("Failed", [])}
        done = [row_id for row_id, _, _ in rows if str(row_id) not in failed]
        if done:
            conn.execute("UPDATE outbox SET published_at = now() WHERE id = ANY(%s)", (done,))
        if failed:
            log.warning("relay: %d message(s) not accepted by the queue, will retry", len(failed))
        return len(done)


def main():
    import boto3

    queue_url = os.environ["QUEUE_URL"]
    sqs = boto3.client("sqs")
    signal.signal(signal.SIGTERM, _on_term)
    log.info("relay started")
    while not _stop:
        try:
            published = relay_once(sqs, queue_url)
        except Exception:  # noqa: BLE001 - keep running; the rows stay unpublished and are retried
            log.exception("relay error")
            time.sleep(2)
            continue
        if published == 0:
            time.sleep(0.5)
    log.info("relay stopped")


if __name__ == "__main__":
    main()
