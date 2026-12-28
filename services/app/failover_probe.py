"""One-off task: keep sending real transfers through the load balancer while the database fails over.

Run with: python -m app.failover_probe      (BASE_URL is set by the run script)

While this runs (PROBE_SECONDS, default 240), force a Multi-AZ failover from a second terminal.
Each worker sends one new transfer after another. A request that fails is retried with the SAME
Idempotency-Key until it succeeds, which is what a careful client does. At the end the ledger is
checked: every transfer the probe made exists exactly once, so nothing was lost and nothing moved twice."""
import os
import sys
import threading
import time
import uuid
from datetime import datetime, timezone

import json
import urllib.error
import urllib.request

from .guarantees import PROBLEMS, connect, expect, fund, new_account, request

BASE = os.environ["BASE_URL"].rstrip("/")
SECONDS = int(os.environ.get("PROBE_SECONDS", "240"))
WORKERS = int(os.environ.get("PROBE_WORKERS", "4"))
PAUSE = float(os.environ.get("PROBE_PAUSE", "0.2"))
ATTEMPT_TIMEOUT = 5
GIVE_UP_AFTER = 180

lock = threading.Lock()
attempts = []   # (seconds since start, ok)
keys_done = []  # (key, seconds from first attempt to success, number of attempts)
keys_lost = []
reads = []      # (seconds since start, ok, latency seconds) for the read path


def send(path_body, key):
    data = json.dumps(path_body).encode()
    req = urllib.request.Request(BASE + "/transfers", data=data, method="POST")
    req.add_header("Content-Type", "application/json")
    req.add_header("Idempotency-Key", key)
    try:
        with urllib.request.urlopen(req, timeout=ATTEMPT_TIMEOUT) as resp:
            return resp.status
    except urllib.error.HTTPError as exc:
        return exc.code
    except Exception:  # noqa: BLE001 - a dropped or timed-out connection is a failed attempt
        return 0


def worker(idx, sender, receiver, run, t0, deadline):
    n = 0
    while time.time() < deadline:
        n += 1
        key = f"fo-{run}-{idx}-{n}"
        body = {"from": sender, "to": receiver, "amount_minor": 1, "currency": "NGN"}
        first = time.time()
        tries = 0
        while True:
            tries += 1
            status = send(body, key)
            ok = status in (200, 201)
            with lock:
                attempts.append((time.time() - t0, ok))
            if ok:
                with lock:
                    keys_done.append((key, time.time() - first, tries))
                break
            if time.time() - first > GIVE_UP_AFTER:
                with lock:
                    keys_lost.append(key)
                break
            time.sleep(0.25)
        time.sleep(PAUSE)


def reader(account, t0, deadline):
    """Reads the account balance through the accounts service every quarter second."""
    while time.time() < deadline:
        start = time.time()
        status, _, _ = request("GET", f"/accounts/{account}")
        with lock:
            reads.append((start - t0, status == 200, time.time() - start))
        time.sleep(0.25)


def read_balance(account):
    """Final balance read; prints status and time of every try so a slow read is visible."""
    for attempt in range(1, 6):
        started = time.time()
        status, body, _ = request("GET", f"/accounts/{account}")
        print(f"  balance read try {attempt}: status {status} in {time.time() - started:.1f}s")
        if status == 200:
            return body.get("balance_minor")
        time.sleep(2)
    return None


def main():
    run = uuid.uuid4().hex[:8]
    with connect() as conn:
        treasury = str(conn.execute(
            "INSERT INTO accounts (owner_ref, currency, allow_negative) "
            "VALUES (%s, 'NGN', true) RETURNING id", (f"probe-treasury-{run}",)).fetchone()[0])
    sender, receiver = new_account(f"probe-a-{run}"), new_account(f"probe-b-{run}")
    fund(treasury, sender, 10_000_000)

    t0 = time.time()
    deadline = t0 + SECONDS
    print(f"probe running for {SECONDS}s with {WORKERS} workers, started {datetime.now(timezone.utc):%H:%M:%S} UTC")
    print("start the database failover now from the second terminal")
    sys.stdout.flush()
    threads = [threading.Thread(target=worker, args=(i, sender, receiver, run, t0, deadline)) for i in range(WORKERS)]
    threads += [threading.Thread(target=reader, args=(sender, t0, deadline)) for _ in range(2)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    total = len(attempts)
    bad = [(t, ok) for t, ok in attempts if not ok]
    print(f"\nattempts: {total}   failed attempts: {len(bad)}   transfers completed: {len(keys_done)}   given up: {len(keys_lost)}")
    if bad:
        first_bad = bad[0][0]
        last_bad = bad[-1][0]
        recovered = next((t for t, ok in sorted(attempts) if ok and t > last_bad), last_bad)
        print(f"first failed attempt at {first_bad:.1f}s, last failed attempt at {last_bad:.1f}s, "
              f"first success after that at {recovered:.1f}s")
        print(f"service disruption: {recovered - first_bad:.1f} seconds from first failure to recovery")
    else:
        print("no failed attempts: the failover was not noticed (did you start it?)")
    slowest = max(keys_done, key=lambda k: k[1]) if keys_done else None
    if slowest:
        print(f"slowest transfer took {slowest[1]:.1f}s in {slowest[2]} attempts before it went through")
    retried = sum(1 for _, _, tries in keys_done if tries > 1)
    print(f"transfers that needed a retry: {retried}")

    bad_reads = [(t, lat) for t, ok, lat in reads if not ok]
    slow_reads = max((lat for _, _, lat in reads), default=0)
    print(f"\nread path (balance lookups): {len(reads)} reads, {len(bad_reads)} failed, slowest {slow_reads:.1f}s")
    if bad_reads:
        print(f"first failed read at {bad_reads[0][0]:.1f}s, last failed read at {bad_reads[-1][0]:.1f}s")

    with connect() as conn:
        in_ledger = conn.execute(
            "SELECT count(*) FROM idempotency_keys WHERE key LIKE %s", (f"fo-{run}-%",)).fetchone()[0]
    done = len(keys_done)
    print("\n== Checks after the failover")
    expect("no transfer was given up on", not keys_lost, f"given up={len(keys_lost)}")
    expect("every completed transfer exists exactly once in the ledger", in_ledger == done, f"ledger={in_ledger} completed={done}")
    got_receiver = read_balance(receiver)
    got_sender = read_balance(sender)
    expect("receiver holds exactly one unit per transfer", got_receiver == done, f"balance={got_receiver}")
    expect("sender was debited exactly once per transfer", got_sender == 10_000_000 - done, f"balance={got_sender}")
    print("\nNO MONEY LOST OR DUPLICATED" if not PROBLEMS else f"\n{len(PROBLEMS)} CHECK(S) FAILED")
    return 1 if PROBLEMS else 0


if __name__ == "__main__":
    sys.exit(main())
