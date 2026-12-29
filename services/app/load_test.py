"""One-off task: send steady traffic through the load balancer and measure what customers would see.

Run with: python -m app.load_test      (BASE_URL is set by the run script)

PHASES   comma-separated rate:seconds pairs, default "40:120,120:480"
         (40 requests a second for 2 minutes, then 3 times that for 8 minutes)
WORKERS  concurrent client threads, default 150
ACCOUNTS accounts created for the test, default 20

Traffic mix: 60% balance lookups, 20% statements, 20% new transfers (each with its own Idempotency-Key).
Requests are sent on a fixed schedule, so a slow platform shows up as slower answers, not fewer requests.
At the end the whole ledger is checked again: entries sum to zero and every balance matches its entries."""
import os
import random
import sys
import threading
import time
import uuid

from .guarantees import PROBLEMS, connect, expect, fund, new_account, pct, phase3, request

PHASES = [(float(r), float(s)) for r, s in (p.split(":") for p in os.environ.get("PHASES", "40:120,120:480").split(","))]
WORKERS = int(os.environ.get("WORKERS", "150"))
ACCOUNTS = int(os.environ.get("ACCOUNTS", "20"))
WINDOW = 30

lock = threading.Lock()
samples = []  # (seconds since start, phase index, seconds taken, ok)


def one_request(accounts):
    roll = random.random()
    if roll < 0.6:
        status, _, took = request("GET", f"/accounts/{random.choice(accounts)}")
        return status == 200, took
    if roll < 0.8:
        status, _, took = request("GET", f"/accounts/{random.choice(accounts)}/statement")
        return status == 200, took
    a, b = random.sample(accounts, 2)
    status, _, took = request(
        "POST", "/transfers", {"from": a, "to": b, "amount_minor": 1, "currency": "NGN"},
        key=f"load-{uuid.uuid4().hex}")
    return status == 201, took


def worker(idx, accounts, t0, boundaries):
    # Each thread fires on its own schedule, offset so the whole fleet is spread evenly in time.
    next_at = t0 + (idx / WORKERS) * (WORKERS / PHASES[0][0])
    while True:
        now = time.time()
        if next_at > now:
            time.sleep(next_at - now)
        started = time.time() - t0
        if started >= boundaries[-1]:
            return
        phase = next(i for i, end in enumerate(boundaries) if started < end)
        next_at += WORKERS / PHASES[phase][0]
        ok, took = one_request(accounts)
        with lock:
            samples.append((started, phase, took, ok))


def summarize(label, rows, seconds):
    if not rows:
        print(f"{label}: no requests")
        return
    lat = [took * 1000 for _, _, took, _ in rows]
    bad = sum(1 for r in rows if not r[3])
    print(f"{label}: {len(rows)} requests, {len(rows) / seconds:.0f}/s, errors {bad} ({100 * bad / len(rows):.2f}%), "
          f"latency ms p50 {pct(lat, .5):.0f}  p95 {pct(lat, .95):.0f}  p99 {pct(lat, .99):.0f}  max {max(lat):.0f}")


def main():
    run = uuid.uuid4().hex[:8]
    with connect() as conn:
        treasury = str(conn.execute(
            "INSERT INTO accounts (owner_ref, currency, allow_negative) "
            "VALUES (%s, 'NGN', true) RETURNING id", (f"load-treasury-{run}",)).fetchone()[0])
    accounts = [new_account(f"load-{run}-{i}") for i in range(ACCOUNTS)]
    for account in accounts:
        fund(treasury, account, 10_000_000)

    boundaries, total = [], 0.0
    for _, seconds in PHASES:
        total += seconds
        boundaries.append(total)
    plan = ", then ".join(f"{r:g}/s for {s:g}s" for r, s in PHASES)
    print(f"load test: {plan}; {WORKERS} client threads; {ACCOUNTS} accounts; started in UTC {time.strftime('%H:%M:%S', time.gmtime())}")
    sys.stdout.flush()

    t0 = time.time()
    threads = [threading.Thread(target=worker, args=(i, accounts, t0, boundaries)) for i in range(WORKERS)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    print("\n== Per phase")
    start = 0.0
    for i, (rate, seconds) in enumerate(PHASES):
        summarize(f"phase {i + 1} ({rate:g}/s target)", [s for s in samples if s[1] == i], seconds)
        start += seconds

    print(f"\n== Every {WINDOW} seconds (time since start)")
    for w in range(int(total // WINDOW) + 1):
        rows = [s for s in samples if w * WINDOW <= s[0] < (w + 1) * WINDOW]
        if rows:
            lat = [took * 1000 for _, _, took, _ in rows]
            bad = sum(1 for r in rows if not r[3])
            print(f"{w * WINDOW:4d}s  {len(rows) / WINDOW:5.0f}/s  errors {bad:4d}  p50 {pct(lat, .5):5.0f}  p95 {pct(lat, .95):5.0f}  p99 {pct(lat, .99):5.0f} ms")

    print("\n== Books after the load")
    phase3()
    print("\nLOAD TEST DONE, BOOKS RECONCILE" if not PROBLEMS else f"\n{len(PROBLEMS)} CHECK(S) FAILED")
    return 1 if PROBLEMS else 0


if __name__ == "__main__":
    sys.exit(main())
