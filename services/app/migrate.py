"""One-off task: create the ledger tables, functions and triggers if they are not there yet.

Run with: python -m app.migrate
Safe to run twice: if the accounts table already exists it does nothing."""
import os
import pathlib
import sys

import psycopg

from .common import _credentials

SCHEMA = pathlib.Path(__file__).resolve().parent.parent / "schema.sql"


def main():
    sql = SCHEMA.read_text()
    with psycopg.connect(
        host=os.environ["DB_HOST"],
        port=5432,
        dbname=os.environ.get("DB_NAME", "ledger"),
        sslmode="require",
        connect_timeout=10,
        **_credentials(),
    ) as conn:
        if conn.execute("SELECT to_regclass('public.accounts')").fetchone()[0] is not None:
            print("schema already applied, nothing to do")
            return 0
        conn.execute(sql)
    print("schema applied")
    return 0


if __name__ == "__main__":
    sys.exit(main())
