"""accounts-svc: create and read accounts."""
from flask import jsonify, request

from .common import db, error, make_app, valid_currency, valid_uuid

app = make_app("accounts-svc")


@app.post("/accounts")
def create_account():
    body = request.get_json(silent=True) or {}
    owner_ref, currency = body.get("owner_ref"), body.get("currency")
    if not isinstance(owner_ref, str) or not owner_ref.strip() or len(owner_ref) > 200:
        return error(400, "invalid_request", "owner_ref must be a non-empty string")
    if not valid_currency(currency):
        return error(400, "invalid_request", "currency must be a 3-letter uppercase code")
    with db() as conn:
        row = conn.execute(
            "INSERT INTO accounts (owner_ref, currency) VALUES (%s, %s) "
            "RETURNING id, owner_ref, currency, balance_minor",
            (owner_ref.strip(), currency),
        ).fetchone()
    return jsonify(_account(row)), 201


@app.get("/accounts/<account_id>")
def get_account(account_id):
    account_id = valid_uuid(account_id)
    if not account_id:
        return error(400, "invalid_request", "account id must be a UUID")
    with db() as conn:
        row = conn.execute(
            "SELECT id, owner_ref, currency, balance_minor FROM accounts WHERE id = %s", (account_id,)
        ).fetchone()
    if row is None:
        return error(404, "not_found", "no such account")
    return jsonify(_account(row))


def _account(row):
    return {"id": str(row[0]), "owner_ref": row[1], "currency": row[2], "balance_minor": row[3]}
