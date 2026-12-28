"""One-off task: measure the money guarantees on the live platform, through the load balancer.

Run with: python -m app.guarantees      (BASE_URL is set by the run script)

Phase 1  the same transfer request is sent RETRIES times at once with one Idempotency-Key.
         Expected: one transfer, two ledger entries, the receiver paid once.
Phase 2  SPENDS concurrent 1-unit transfers from an account holding only 100.
         Expected: exactly 100 succeed, the rest are refused, the balance ends at exactly 0.
Phase 3  the whole ledger is checked: entries sum to zero, every balance equals its entries."""
import json
import os
import sys
import time
import urllib.error
import urllib.request
import uuid
from concurrent.futures import ThreadPoolExecutor

import psycopg

from .common import _credentials

BASE = os.environ["BASE_URL"].rstrip("/")
RETRIES = int(os.environ.get("RETRIES", "1000"))
SPENDS = int(os.environ.get("SPENDS", "1000"))
WORKERS = int(os.environ.get("WORKERS", "50"))
PROBLEMS = []


def request(method, path, body=None, key=None):
    """Returns (status, body, seconds). Network failures come back as status 0."""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    req.add_header("Content-Type", "application/json")
    if key:
        req.add_header("Idempotency-Key", key)
    start = time.perf_counter()
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            status, raw = resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        status, raw = exc.code, exc.read()
    except Exception:  # noqa: BLE001 - a dropped connection is a result to count, not a crash
        return 0, {}, time.perf_counter() - start
    elapsed = time.perf_counter() - start
    try:
        return status, json.loads(raw or b"{}"), elapsed
    except ValueError:
        return status, {}, elapsed


def connect():
    return psycopg.connect(
        host=os.environ["DB_HOST"],
        port=5432,
        dbname=os.environ.get("DB_NAME", "ledger"),
        sslmode="require",
        connect_timeout=10,
        **_credentials(),
    )


def expect(name, ok, detail=""):
    print(f"{'OK    ' if ok else 'WRONG '}{name}" + (f"  ({detail})" if detail else ""))
    if not ok:
        PROBLEMS.append(name)


def pct(values, p):
    values = sorted(values)
    return values[min(len(values) - 1, int(len(values) * p))]


def new_account(label):
    status, body, _ = request("POST", "/accounts", {"owner_ref": label, "currency": "NGN"})
    assert status == 201, f"could not create account: {status}"
    return body["id"]


def fund(treasury, account, amount):
    status, body, _ = request(
        "POST", "/transfers",
        {"from": treasury, "to": account, "amount_minor": amount, "currency": "NGN"},
        key=f"fund-{uuid.uuid4().hex}",
    )
    assert status == 201, f"could not fund account: {status} {body}"


def balance(account):
    return request("GET", f"/accounts/{account}")[1].get("balance_minor")


def phase1(treasury, run):
    print(f"\n== Phase 1: {RETRIES} identical retries of one transfer ({WORKERS} at a time)")
    a, b = new_account(f"g1-a-{run}"), new_account(f"g1-b-{run}")
    fund(treasury, a, 100000)
    key = f"retry-{run}"
    body = {"from": a, "to": b, "amount_minor": 2500, "currency": "NGN"}

    started = time.perf_counter()
    with ThreadPoolExecutor(WORKERS) as pool:
        results = list(pool.map(lambda _: request("POST", "/transfers", body, key=key), range(RETRIES)))
    wall = time.perf_counter() - started

    created = sum(1 for s, r, _ in results if s == 201)
    replays = sum(1 for s, r, _ in results if s == 200 and r.get("replayed") is True)
    other = RETRIES - created - replays
    lat = [t * 1000 for _, _, t in results]
    print(f"requests sent: {RETRIES}   created: {created}   replays: {replays}   other: {other}")
    print(f"wall time: {wall:.1f}s   rate: {RETRIES / wall:.0f} requests/s   "
          f"latency ms  p50 {pct(lat, .5):.0f}  p95 {pct(lat, .95):.0f}  p99 {pct(lat, .99):.0f}")

    with connect() as conn:
        transfers = conn.execute(
            "SELECT count(*) FROM idempotency_keys WHERE key = %s", (key,)).fetchone()[0]
        entries = conn.execute(
            "SELECT count(*) FROM ledger_entries e JOIN idempotency_keys k ON k.transfer_id = e.transfer_id "
            "WHERE k.key = %s", (key,)).fetchone()[0]
    print(f"ledger: transfers for this key = {transfers}   ledger entries = {entries}")
    expect("exactly one request created the transfer", created == 1, f"created={created}")
    expect("every other request got the original result back", replays == RETRIES - 1 and other == 0, f"replays={replays} other={other}")
    expect("one transfer and two ledger entries in the database", transfers == 1 and entries == 2, f"{transfers}/{entries}")
    expect("receiver paid exactly once", balance(b) == 2500, f"balance={balance(b)}")
    expect("sender debited exactly once", balance(a) == 97500, f"balance={balance(a)}")


def phase2(treasury, run):
    print(f"\n== Phase 2: {SPENDS} concurrent 1-unit spends from an account holding 100")
    c, d = new_account(f"g2-c-{run}"), new_account(f"g2-d-{run}")
    fund(treasury, c, 100)
    started = time.perf_counter()
    with ThreadPoolExecutor(WORKERS) as pool:
        results = list(pool.map(
            lambda i: request("POST", "/transfers",
                              {"from": c, "to": d, "amount_minor": 1, "currency": "NGN"},
                              key=f"spend-{run}-{i}"),
            range(SPENDS)))
    wall = time.perf_counter() - started
    ok = sum(1 for s, _, _ in results if s == 201)
    refused = sum(1 for s, r, _ in results if s == 422 and r.get("error") == "insufficient_funds")
    other = SPENDS - ok - refused
    print(f"requests sent: {SPENDS}   succeeded: {ok}   refused (insufficient funds): {refused}   other: {other}   wall {wall:.1f}s")
    expect("exactly 100 spends succeeded", ok == 100, f"ok={ok}")
    expect("all the rest were refused for insufficient funds", refused == SPENDS - 100 and other == 0, f"refused={refused} other={other}")
    expect("spending account ended at exactly 0", balance(c) == 0, f"balance={balance(c)}")
    expect("receiving account holds exactly 100", balance(d) == 100, f"balance={balance(d)}")


def phase3():
    print("\n== Phase 3: books reconcile")
    with connect() as conn:
        total = conn.execute("SELECT coalesce(sum(amount_minor), 0) FROM ledger_entries").fetchone()[0]
        mismatched = conn.execute(
            "SELECT count(*) FROM accounts a WHERE a.balance_minor <> "
            "coalesce((SELECT sum(amount_minor) FROM ledger_entries e WHERE e.account_id = a.id), 0)"
        ).fetchone()[0]
        transfers = conn.execute("SELECT count(*) FROM transfers").fetchone()[0]
        entries = conn.execute("SELECT count(*) FROM ledger_entries").fetchone()[0]
    print(f"transfers in ledger: {transfers}   ledger entries: {entries}")
    expect("all ledger entries sum to zero", total == 0, f"sum={total}")
    expect("every account balance equals the sum of its entries", mismatched == 0, f"mismatched={mismatched}")
    expect("two entries per transfer", entries == 2 * transfers, f"{entries} vs {transfers}")


def main():
    run = uuid.uuid4().hex[:8]
    with connect() as conn:
        treasury = str(conn.execute(
            "INSERT INTO accounts (owner_ref, currency, allow_negative) "
            "VALUES (%s, 'NGN', true) RETURNING id", (f"guarantees-treasury-{run}",)).fetchone()[0])
    phase1(treasury, run)
    phase2(treasury, run)
    phase3()
    print("\nALL GUARANTEES HELD" if not PROBLEMS else f"\n{len(PROBLEMS)} GUARANTEE(S) BROKEN")
    return 1 if PROBLEMS else 0


if __name__ == "__main__":
    sys.exit(main())
