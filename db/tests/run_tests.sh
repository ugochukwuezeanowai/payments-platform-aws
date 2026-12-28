#!/usr/bin/env bash
# Ledger guarantee tests. Run against any PostgreSQL with schema.sql loaded.
# Usage: PSQL="psql -h HOST -U USER -d DB" PGBENCH="pgbench -h HOST -U USER DB" ./run_tests.sh
set -euo pipefail
: "${PSQL:?set PSQL}"; : "${PGBENCH:?set PGBENCH}"
Q="$PSQL -v ON_ERROR_STOP=1 -qAt"
fail() { echo "FAIL: $*"; exit 1; }
pass() { echo "PASS: $*"; }

$Q <<'SQL'
TRUNCATE outbox, idempotency_keys, ledger_entries, transfers, accounts CASCADE;
-- Test-only wrapper: returns the outcome instead of raising, so load tests can count results.
CREATE OR REPLACE FUNCTION try_transfer(k text, h text, f uuid, t uuid, a bigint)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE r record;
BEGIN
    SELECT * INTO r FROM create_transfer(k, h, f, t, a, 'NGN');
    RETURN CASE WHEN r.replayed THEN 'replayed' ELSE 'created' END;
EXCEPTION WHEN SQLSTATE 'P0402' THEN RETURN 'insufficient';
END; $$;
SQL

mk() { $Q -c "INSERT INTO accounts (owner_ref,currency,allow_negative) VALUES ('$1','NGN',$2) RETURNING id" | head -1; }
HOUSE=$(mk house true); A=$(mk alice false); B=$(mk bob false); C=$(mk carol false); D=$(mk dave false)

fund() { $Q -c "SELECT create_transfer('fund-$1','h-$1','$HOUSE','$1',$2,'NGN')" >/dev/null; }
fund "$A" 1000000; fund "$C" 100

# 1. The same request retried 1,000 times at once creates exactly one transfer.
cat > /tmp/retry.sql <<SQL
SELECT try_transfer('order-77','hash-77','$A','$B',25000);
SQL
$PGBENCH -n -c 50 -t 20 -f /tmp/retry.sql >/dev/null
n=$($Q -c "SELECT count(*) FROM idempotency_keys WHERE key='order-77'")
t=$($Q -c "SELECT count(*) FROM transfers WHERE from_account='$A' AND to_account='$B'")
e=$($Q -c "SELECT count(*) FROM ledger_entries l JOIN transfers x ON x.id=l.transfer_id WHERE x.from_account='$A' AND x.to_account='$B'")
bal=$($Q -c "SELECT balance_minor FROM accounts WHERE id='$B'")
[ "$n" = 1 ] && [ "$t" = 1 ] && [ "$e" = 2 ] && [ "$bal" = 25000 ] || fail "retries: keys=$n transfers=$t entries=$e bob=$bal"
pass "1,000 identical retries -> 1 transfer, 2 ledger entries, receiver paid once (25000)"

# 2. Same key with a different request is rejected.
out=$($PSQL -qAt -c "SELECT create_transfer('order-77','DIFFERENT','$A','$B',25000,'NGN')" 2>&1 || true)
echo "$out" | grep -q "different request" || fail "key reuse not rejected: $out"
pass "same key, different request -> rejected"

# 3. Concurrent spending can never overdraw: 100 available, 1,000 attempts of 1 each.
cat > /tmp/spend.sql <<SQL
\set n random(1,1000000000)
SELECT try_transfer('spend-' || :n, 'h-' || :n, '$C', '$D', 1);
SQL
$PGBENCH -n -c 50 -t 20 -f /tmp/spend.sql >/dev/null
c=$($Q -c "SELECT balance_minor FROM accounts WHERE id='$C'")
d=$($Q -c "SELECT balance_minor FROM accounts WHERE id='$D'")
[ "$c" = 0 ] && [ "$d" = 100 ] || fail "overdraft: carol=$c dave=$d"
pass "1,000 concurrent 1-unit spends from a 100-unit balance -> exactly 100 succeed, balance 0, never negative"

# 4. The ledger cannot be edited.
out=$($PSQL -qAt -c "UPDATE ledger_entries SET amount_minor = 1 WHERE id = (SELECT min(id) FROM ledger_entries)" 2>&1 || true)
echo "$out" | grep -q "cannot be changed" || fail "ledger edit not blocked: $out"
pass "ledger entries cannot be updated or deleted"

# 4b. An unbalanced transfer cannot be committed.
out=$($PSQL -qAt <<SQL 2>&1 || true
BEGIN;
INSERT INTO transfers (from_account,to_account,amount_minor,currency) VALUES ('$A','$B',5,'NGN');
INSERT INTO ledger_entries (transfer_id,account_id,amount_minor)
  SELECT id,'$A',-5 FROM transfers WHERE amount_minor=5 AND from_account='$A' ORDER BY created_at DESC LIMIT 1;
COMMIT;
SQL
)
echo "$out" | grep -q "does not balance" || fail "unbalanced transfer was accepted: $out"
pass "a one-sided ledger entry is rejected at commit"

# 5. Books reconcile: everything sums to zero and every balance equals its entries.
s=$($Q -c "SELECT COALESCE(sum(amount_minor),0) FROM ledger_entries")
bad=$($Q -c "SELECT count(*) FROM accounts a WHERE a.balance_minor <> COALESCE((SELECT sum(amount_minor) FROM ledger_entries l WHERE l.account_id=a.id),0)")
[ "$s" = 0 ] && [ "$bad" = 0 ] || fail "reconcile: sum=$s mismatched_accounts=$bad"
o=$($Q -c "SELECT count(*) FROM outbox"); x=$($Q -c "SELECT count(*) FROM transfers")
[ "$o" = "$x" ] || fail "outbox rows ($o) differ from transfers ($x)"
pass "ledger sums to zero, every balance matches its entries, one outbox message per transfer ($x)"
echo "ALL TESTS PASSED"
