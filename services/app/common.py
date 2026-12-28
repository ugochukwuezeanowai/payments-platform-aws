"""Shared pieces for the three services: database access, validation and error mapping."""
import hashlib
import json
import logging
import os
import re
import threading
import time
import uuid

from flask import Flask, jsonify

log = logging.getLogger("payments")
logging.basicConfig(level=os.environ.get("LOG_LEVEL", "INFO"), format="%(message)s")

CURRENCY_RE = re.compile(r"^[A-Z]{3}$")
MAX_AMOUNT_MINOR = 10**15

_pool = None
_pool_lock = threading.Lock()
_creds_cache = {"at": 0.0, "value": None}


def _credentials():
    """Database login from Secrets Manager, cached for five minutes.

    The password is rotated by AWS, so it is re-read instead of being baked into the image."""
    now = time.time()
    if _creds_cache["value"] is None or now - _creds_cache["at"] > 300:
        import boto3

        client = boto3.client("secretsmanager")
        secret = json.loads(client.get_secret_value(SecretId=os.environ["DB_SECRET_ARN"])["SecretString"])
        _creds_cache.update(at=now, value={"user": secret["username"], "password": secret["password"]})
    return _creds_cache["value"]


def get_pool():
    global _pool
    with _pool_lock:
        if _pool is None:
            import psycopg
            from psycopg_pool import ConnectionPool

            class RotatingConnection(psycopg.Connection):
                @classmethod
                def connect(cls, conninfo="", **kwargs):
                    kwargs.update(_credentials())
                    return super().connect(conninfo, **kwargs)

            _pool = ConnectionPool(
                conninfo=(
                    f"host={os.environ['DB_HOST']} port=5432 "
                    f"dbname={os.environ.get('DB_NAME', 'ledger')} sslmode=require connect_timeout=5 "
                    # Give up on a dead server in seconds instead of minutes (database failover).
                    "keepalives=1 keepalives_idle=5 keepalives_interval=2 keepalives_count=3 "
                    "tcp_user_timeout=10000"
                ),
                connection_class=RotatingConnection,
                min_size=1,
                max_size=int(os.environ.get("DB_POOL_MAX", "8")),
                max_lifetime=900,
                # Test a pooled connection before handing it out, so a connection that died
                # during a failover is replaced instead of failing a customer request.
                check=ConnectionPool.check_connection,
                timeout=10,
                open=True,
            )
        return _pool


def db():
    """A pooled connection as a context manager. Tests replace this function."""
    return get_pool().connection()


def valid_uuid(value):
    try:
        return str(uuid.UUID(str(value)))
    except (ValueError, AttributeError, TypeError):
        return None


def valid_amount(value):
    return isinstance(value, int) and not isinstance(value, bool) and 0 < value <= MAX_AMOUNT_MINOR


def valid_currency(value):
    return isinstance(value, str) and bool(CURRENCY_RE.match(value))


def request_hash(payload):
    """Stable fingerprint of a request body, used to detect a key reused for a different request."""
    return hashlib.sha256(json.dumps(payload, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def error(status, code, message):
    return jsonify({"error": code, "message": message}), status


def make_app(name):
    app = Flask(name)

    @app.get("/healthz")
    def healthz():
        # Liveness for the load balancer: the process is up. Never touches the database.
        return jsonify({"status": "ok", "service": name})

    @app.get("/readyz")
    def readyz():
        try:
            with db() as conn:
                conn.execute("SELECT 1")
            return jsonify({"status": "ready", "service": name})
        except Exception:  # noqa: BLE001 - report any failure as not ready
            log.exception("readiness check failed")
            return error(503, "not_ready", "database unavailable")

    @app.errorhandler(404)
    def not_found(_):
        return error(404, "not_found", "no such route")

    @app.errorhandler(500)
    def server_error(_):
        return error(500, "internal_error", "unexpected error")

    return app
