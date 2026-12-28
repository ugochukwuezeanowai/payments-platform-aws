"""statements-svc: read an account's ledger entries."""
from flask import jsonify, request

from .common import db, error, make_app, valid_uuid

app = make_app("statements-svc")


@app.get("/accounts/<account_id>/statement")
def statement(account_id):
    account_id = valid_uuid(account_id)
    if not account_id:
        return error(400, "invalid_request", "account id must be a UUID")
    try:
        limit = min(max(int(request.args.get("limit", "50")), 1), 200)
    except ValueError:
        return error(400, "invalid_request", "limit must be a number")
    with db() as conn:
        acct = conn.execute("SELECT balance_minor FROM accounts WHERE id = %s", (account_id,)).fetchone()
        if acct is None:
            return error(404, "not_found", "no such account")
        rows = conn.execute(
            "SELECT id, transfer_id, amount_minor, created_at FROM ledger_entries "
            "WHERE account_id = %s ORDER BY id DESC LIMIT %s",
            (account_id, limit),
        ).fetchall()
    return jsonify(
        {
            "account_id": account_id,
            "balance_minor": acct[0],
            "entries": [
                {"id": r[0], "transfer_id": str(r[1]), "amount_minor": r[2], "created_at": r[3].isoformat()}
                for r in rows
            ],
        }
    )
