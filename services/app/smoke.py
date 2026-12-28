"""One-off task: end-to-end check of the live platform through the load balancer.

Run with: python -m app.smoke        (BASE_URL is set by the run script)
Creates two customer accounts, funds one from a treasury account, moves money, replays
the same request, and checks routing, balances, the statement and the error cases."""
import json
import os
import sys
import urllib.error
import urllib.request
import uuid

import psycopg

from .common import _credentials

BASE = os.environ["BASE_URL"].rstrip("/")
FAILED = []


def call(method, path, body=None, headers=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    req.add_header("Content-Type", "application/json")
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return resp.status, json.loads(resp.read() or b"{}"), dict(resp.headers)
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read() or b"{}"), dict(exc.headers)


def check(name, ok, detail=""):
    print(("PASS  " if ok else "FAIL  ") + name + (f"   {detail}" if detail and not ok else ""))
    if not ok:
        FAILED.append(name)


def make_treasury():
    """A system account that may go negative, used to put money into the ledger the proper way."""
    with psycopg.connect(
        host=os.environ["DB_HOST"],
        port=5432,
        dbname=os.environ.get("DB_NAME", "ledger"),
        sslmode="require",
        connect_timeout=10,
        **_credentials(),
    ) as conn:
        return str(
            conn.execute(
                "INSERT INTO accounts (owner_ref, currency, allow_negative) "
                "VALUES ('smoke-treasury', 'NGN', true) RETURNING id"
            ).fetchone()[0]
        )


def main():
    run = uuid.uuid4().hex[:8]
    treasury = make_treasury()

    s, a, _ = call("POST", "/accounts", {"owner_ref": f"smoke-a-{run}", "currency": "NGN"})
    check("create account A routes to accounts-svc", s == 201, f"status {s}")
    s, b, _ = call("POST", "/accounts", {"owner_ref": f"smoke-b-{run}", "currency": "NGN"})
    check("create account B", s == 201, f"status {s}")
    if FAILED:
        return finish()
    a_id, b_id = a["id"], b["id"]

    fund = {"from": treasury, "to": a_id, "amount_minor": 50000, "currency": "NGN"}
    key = f"smoke-fund-{run}"
    s, t1, _ = call("POST", "/transfers", fund, {"Idempotency-Key": key})
    check("fund account A (201, not a replay)", s == 201 and t1.get("replayed") is False, f"status {s} {t1}")

    s, t2, h = call("POST", "/transfers", fund, {"Idempotency-Key": key})
    same = t1.get("transfer_id") == t2.get("transfer_id")
    check("same request again returns the same transfer, flagged as replay", s == 200 and same and t2.get("replayed") is True, f"status {s} {t2}")

    s, _, _ = call("POST", "/transfers", {**fund, "amount_minor": 99}, {"Idempotency-Key": key})
    check("same key with a different amount is refused (409)", s == 409, f"status {s}")

    s, t3, _ = call("POST", "/transfers", {"from": a_id, "to": b_id, "amount_minor": 20000, "currency": "NGN"}, {"Idempotency-Key": f"smoke-pay-{run}"})
    check("move 20000 from A to B", s == 201, f"status {s} {t3}")

    s, acc_a, _ = call("GET", f"/accounts/{a_id}")
    s2, acc_b, _ = call("GET", f"/accounts/{b_id}")
    check("balance A is 30000", s == 200 and acc_a.get("balance_minor") == 30000, str(acc_a))
    check("balance B is 20000", s2 == 200 and acc_b.get("balance_minor") == 20000, str(acc_b))

    s, st, _ = call("GET", f"/accounts/{a_id}/statement")
    amounts = sorted(e["amount_minor"] for e in st.get("entries", []))
    check("statement path routes to statements-svc and shows both entries", s == 200 and amounts == [-20000, 50000], f"status {s} {st}")

    s, err, _ = call("POST", "/transfers", {"from": a_id, "to": b_id, "amount_minor": 10**9, "currency": "NGN"}, {"Idempotency-Key": f"smoke-big-{run}"})
    check("overdraft is refused (422)", s == 422 and err.get("error") == "insufficient_funds", f"status {s} {err}")

    s, _, _ = call("GET", "/nothing-here")
    check("unknown path gets 404 from the load balancer", s == 404, f"status {s}")
    return finish()


def finish():
    if FAILED:
        print(f"{len(FAILED)} CHECK(S) FAILED")
        return 1
    print("ALL CHECKS PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
