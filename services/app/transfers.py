"""transfers-svc: move money exactly once.

All the logic that protects the money lives in the database function create_transfer.
This service validates input, passes the client's idempotency key through, and maps
database errors to HTTP responses."""
from flask import jsonify, request

from .common import (
    db,
    error,
    make_app,
    request_hash,
    valid_amount,
    valid_currency,
    valid_uuid,
)

app = make_app("transfers-svc")

KEY_MIN, KEY_MAX = 8, 128

# SQLSTATE codes raised by create_transfer (see db/schema.sql).
ERRORS = {
    "P0402": (422, "insufficient_funds", "the source account does not have enough funds"),
    "P0403": (404, "unknown_account", "unknown account or currency mismatch"),
    "P0409": (409, "idempotency_key_reused", "this Idempotency-Key was already used for a different request"),
}


@app.post("/transfers")
def create_transfer():
    key = request.headers.get("Idempotency-Key", "")
    if not (KEY_MIN <= len(key) <= KEY_MAX) or not key.isprintable():
        return error(400, "invalid_request", f"Idempotency-Key header is required ({KEY_MIN}-{KEY_MAX} characters)")

    body = request.get_json(silent=True) or {}
    src, dst = valid_uuid(body.get("from")), valid_uuid(body.get("to"))
    amount, currency = body.get("amount_minor"), body.get("currency")
    if not src or not dst or src == dst:
        return error(400, "invalid_request", "from and to must be two different account UUIDs")
    if not valid_amount(amount):
        return error(400, "invalid_request", "amount_minor must be a positive whole number of minor units")
    if not valid_currency(currency):
        return error(400, "invalid_request", "currency must be a 3-letter uppercase code")

    fingerprint = request_hash({"from": src, "to": dst, "amount_minor": amount, "currency": currency})
    try:
        with db() as conn:
            row = conn.execute(
                "SELECT transfer_id, replayed FROM create_transfer(%s, %s, %s, %s, %s, %s)",
                (key, fingerprint, src, dst, amount, currency),
            ).fetchone()
    except Exception as exc:  # noqa: BLE001 - mapped below, anything unknown is re-raised
        mapped = ERRORS.get(getattr(exc, "sqlstate", None))
        if mapped:
            return error(*mapped)
        raise

    transfer_id, replayed = str(row[0]), bool(row[1])
    response = jsonify({"transfer_id": transfer_id, "status": "completed", "replayed": replayed})
    if replayed:
        response.headers["Idempotent-Replayed"] = "true"
    return response, (200 if replayed else 201)
