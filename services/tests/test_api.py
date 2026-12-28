"""HTTP contract tests. The database is replaced by a stub, so these check validation,
status codes and error mapping. The money guarantees are tested in db/tests."""
import contextlib
import datetime
import uuid

import pytest

from app import accounts, common, statements, transfers

A, B = str(uuid.uuid4()), str(uuid.uuid4())


class DbError(Exception):
    def __init__(self, sqlstate):
        self.sqlstate = sqlstate


class FakeResult:
    def __init__(self, rows):
        self.rows = rows

    def fetchone(self):
        return self.rows[0] if self.rows else None

    def fetchall(self):
        return self.rows


class FakeConn:
    def __init__(self, script):
        self.script, self.calls = script, []

    def execute(self, sql, params=()):
        self.calls.append((sql, params))
        out = self.script(sql, params)
        if isinstance(out, Exception):
            raise out
        return FakeResult(out)


@pytest.fixture
def fake_db(monkeypatch):
    holder = {}

    def install(script):
        conn = FakeConn(script)
        holder["conn"] = conn

        @contextlib.contextmanager
        def fake():
            yield conn

        for mod in (accounts, statements, transfers, common):
            monkeypatch.setattr(mod, "db", fake, raising=False)
        return conn

    return install


def post_transfer(client, body, key="key-12345678"):
    headers = {"Idempotency-Key": key} if key is not None else {}
    return client.post("/transfers", json=body, headers=headers)


GOOD = {"from": A, "to": B, "amount_minor": 2500, "currency": "NGN"}


def test_transfer_created(fake_db):
    tid = uuid.uuid4()
    conn = fake_db(lambda s, p: [(tid, False)])
    r = post_transfer(transfers.app.test_client(), GOOD)
    assert r.status_code == 201 and r.json["transfer_id"] == str(tid) and r.json["replayed"] is False
    assert conn.calls[0][1][0] == "key-12345678" and conn.calls[0][1][4] == 2500


def test_transfer_replay_is_200_with_header(fake_db):
    fake_db(lambda s, p: [(uuid.uuid4(), True)])
    r = post_transfer(transfers.app.test_client(), GOOD)
    assert r.status_code == 200 and r.headers["Idempotent-Replayed"] == "true"


def test_same_body_gives_same_fingerprint_regardless_of_field_order(fake_db):
    conn = fake_db(lambda s, p: [(uuid.uuid4(), False)])
    c = transfers.app.test_client()
    post_transfer(c, GOOD)
    post_transfer(c, dict(reversed(list(GOOD.items()))))
    assert conn.calls[0][1][1] == conn.calls[1][1][1]


@pytest.mark.parametrize("sqlstate,status,code", [
    ("P0402", 422, "insufficient_funds"),
    ("P0403", 404, "unknown_account"),
    ("P0409", 409, "idempotency_key_reused"),
])
def test_database_errors_map_to_http(fake_db, sqlstate, status, code):
    fake_db(lambda s, p: DbError(sqlstate))
    r = post_transfer(transfers.app.test_client(), GOOD)
    assert r.status_code == status and r.json["error"] == code


def test_unknown_database_error_is_not_swallowed(fake_db):
    fake_db(lambda s, p: DbError("XX000"))
    transfers.app.config["PROPAGATE_EXCEPTIONS"] = False
    r = post_transfer(transfers.app.test_client(), GOOD)
    assert r.status_code == 500


@pytest.mark.parametrize("key", [None, "short", "x" * 129])
def test_idempotency_key_required(fake_db, key):
    fake_db(lambda s, p: [(uuid.uuid4(), False)])
    assert post_transfer(transfers.app.test_client(), GOOD, key=key).status_code == 400


@pytest.mark.parametrize("patch", [
    {"amount_minor": 0}, {"amount_minor": -5}, {"amount_minor": 10.5}, {"amount_minor": "100"},
    {"amount_minor": True}, {"amount_minor": 10**16}, {"currency": "ngn"}, {"currency": "NAIRA"},
    {"from": "not-a-uuid"}, {"to": A},
])
def test_invalid_bodies_rejected_before_database(fake_db, patch):
    conn = fake_db(lambda s, p: [(uuid.uuid4(), False)])
    r = post_transfer(transfers.app.test_client(), {**GOOD, **patch})
    assert r.status_code == 400 and conn.calls == []


def test_create_account(fake_db):
    aid = uuid.uuid4()
    fake_db(lambda s, p: [(aid, "alice", "NGN", 0)])
    r = accounts.app.test_client().post("/accounts", json={"owner_ref": "alice", "currency": "NGN"})
    assert r.status_code == 201 and r.json == {"id": str(aid), "owner_ref": "alice", "currency": "NGN", "balance_minor": 0}


def test_create_account_validation(fake_db):
    fake_db(lambda s, p: [])
    c = accounts.app.test_client()
    assert c.post("/accounts", json={"owner_ref": "", "currency": "NGN"}).status_code == 400
    assert c.post("/accounts", json={"owner_ref": "a", "currency": "ngn"}).status_code == 400


def test_get_account_not_found_and_bad_id(fake_db):
    fake_db(lambda s, p: [])
    c = accounts.app.test_client()
    assert c.get(f"/accounts/{A}").status_code == 404
    assert c.get("/accounts/nope").status_code == 400


def test_statement(fake_db):
    now = datetime.datetime(2026, 1, 1, tzinfo=datetime.timezone.utc)

    def script(sql, params):
        return [(500,)] if "FROM accounts" in sql else [(7, uuid.uuid4(), -250, now)]

    fake_db(script)
    r = statements.app.test_client().get(f"/accounts/{A}/statement?limit=1000")
    assert r.status_code == 200 and r.json["balance_minor"] == 500 and r.json["entries"][0]["amount_minor"] == -250


def test_health_does_not_need_the_database():
    for mod in (accounts, statements, transfers):
        assert mod.app.test_client().get("/healthz").json["status"] == "ok"


def test_ready_reports_unavailable_database(monkeypatch):
    @contextlib.contextmanager
    def broken():
        raise RuntimeError("down")
        yield

    monkeypatch.setattr(common, "db", broken)
    r = transfers.app.test_client().get("/readyz")
    assert r.status_code == 503
