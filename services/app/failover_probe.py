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

from .guarantees import PROBLEMS, balance, connect, expect, fund, new_account
import json
import urllib.error
import urllib.request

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

    with connect() as conn:
        in_ledger = conn.execute(
            "SELECT count(*) FROM idempotency_keys WHERE key LIKE %s", (f"fo-{run}-%",)).fetchone()[0]
    done = len(keys_done)
    print("\n== Checks after the failover")
    expect("no transfer was given up on", not keys_lost, f"given up={len(keys_lost)}")
    expect("every completed transfer exists exactly once in the ledger", in_ledger == done, f"ledger={in_ledger} completed={done}")
    expect("receiver holds exactly one unit per transfer", balance(receiver) == done, f"balance={balance(receiver)}")
    expect("sender was debited exactly once per transfer", balance(sender) == 10_000_000 - done, f"balance={balance(sender)}")
    print("\nNO MONEY LOST OR DUPLICATED" if not PROBLEMS else f"\n{len(PROBLEMS)} CHECK(S) FAILED")
    return 1 if PROBLEMS else 0


if __name__ == "__main__":
    sys.exit(main())
