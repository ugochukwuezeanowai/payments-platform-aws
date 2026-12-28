-- Ledger schema for the payments platform.
-- Money is stored as whole minor units (kobo, cents) in bigint. No floating point anywhere.

CREATE TABLE accounts (
    id             uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
    owner_ref      text        NOT NULL,
    currency       char(3)     NOT NULL,
    balance_minor  bigint      NOT NULL DEFAULT 0,
    allow_negative boolean     NOT NULL DEFAULT false,
    created_at     timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT balance_not_negative CHECK (allow_negative OR balance_minor >= 0)
);

CREATE TABLE transfers (
    id           uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
    from_account uuid        NOT NULL REFERENCES accounts (id),
    to_account   uuid        NOT NULL REFERENCES accounts (id),
    amount_minor bigint      NOT NULL CHECK (amount_minor > 0),
    currency     char(3)     NOT NULL,
    created_at   timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT different_accounts CHECK (from_account <> to_account)
);

-- Double entry: every transfer writes one negative and one positive entry.
CREATE TABLE ledger_entries (
    id           bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    transfer_id  uuid        NOT NULL REFERENCES transfers (id),
    account_id   uuid        NOT NULL REFERENCES accounts (id),
    amount_minor bigint      NOT NULL CHECK (amount_minor <> 0),
    created_at   timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX ledger_entries_account_idx  ON ledger_entries (account_id, id);
CREATE INDEX ledger_entries_transfer_idx ON ledger_entries (transfer_id);

-- One row per client-supplied idempotency key. The PRIMARY KEY is the guarantee that a
-- key can never be used twice, whatever the application does.
CREATE TABLE idempotency_keys (
    key          text        PRIMARY KEY,
    request_hash text        NOT NULL,
    transfer_id  uuid        NOT NULL REFERENCES transfers (id),
    created_at   timestamptz NOT NULL DEFAULT now()
);

-- Transactional outbox: the receipt message is written in the same transaction as the
-- transfer, then relayed to the queue. A crash between the two cannot lose a receipt.
CREATE TABLE outbox (
    id           bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    topic        text        NOT NULL,
    payload      jsonb       NOT NULL,
    created_at   timestamptz NOT NULL DEFAULT now(),
    published_at timestamptz
);
CREATE INDEX outbox_unpublished_idx ON outbox (id) WHERE published_at IS NULL;

-- The ledger is append-only.
CREATE FUNCTION ledger_entries_immutable() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'ledger entries cannot be changed or deleted' USING ERRCODE = 'P0405';
END;
$$;

CREATE TRIGGER ledger_entries_no_change
    BEFORE UPDATE OR DELETE ON ledger_entries
    FOR EACH ROW EXECUTE FUNCTION ledger_entries_immutable();

-- Every transfer must balance to zero. Checked when the transaction commits.
CREATE FUNCTION check_transfer_balanced() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    total bigint;
BEGIN
    SELECT COALESCE(sum(amount_minor), 0) INTO total
    FROM ledger_entries WHERE transfer_id = NEW.transfer_id;
    IF total <> 0 THEN
        RAISE EXCEPTION 'transfer % does not balance (sum %)', NEW.transfer_id, total
            USING ERRCODE = 'P0406';
    END IF;
    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER ledger_entries_balanced
    AFTER INSERT ON ledger_entries
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION check_transfer_balanced();

-- The one write path for moving money.
-- Returns the transfer id and whether this call was a replay of an earlier identical request.
--   P0402  insufficient funds
--   P0403  unknown account or currency mismatch
--   P0409  idempotency key reused with a different request
CREATE FUNCTION create_transfer(
    p_key          text,
    p_request_hash text,
    p_from         uuid,
    p_to           uuid,
    p_amount_minor bigint,
    p_currency     char(3)
) RETURNS TABLE (transfer_id uuid, replayed boolean)
LANGUAGE plpgsql AS $$
DECLARE
    v_existing_hash text;
    v_existing_id   uuid;
    v_from_cur      char(3);
    v_to_cur        char(3);
    v_transfer_id   uuid;
BEGIN
    -- Serialise concurrent requests that carry the same key.
    PERFORM pg_advisory_xact_lock(hashtextextended(p_key, 0));

    SELECT k.request_hash, k.transfer_id INTO v_existing_hash, v_existing_id
    FROM idempotency_keys k WHERE k.key = p_key;

    IF FOUND THEN
        IF v_existing_hash <> p_request_hash THEN
            RAISE EXCEPTION 'idempotency key reused with a different request' USING ERRCODE = 'P0409';
        END IF;
        RETURN QUERY SELECT v_existing_id, true;
        RETURN;
    END IF;

    -- Lock both accounts in a fixed order so two opposite transfers cannot deadlock.
    PERFORM 1 FROM accounts WHERE id IN (p_from, p_to) ORDER BY id FOR UPDATE;

    SELECT currency INTO v_from_cur FROM accounts WHERE id = p_from;
    SELECT currency INTO v_to_cur   FROM accounts WHERE id = p_to;
    IF v_from_cur IS NULL OR v_to_cur IS NULL OR v_from_cur <> p_currency OR v_to_cur <> p_currency THEN
        RAISE EXCEPTION 'unknown account or currency mismatch' USING ERRCODE = 'P0403';
    END IF;

    BEGIN
        UPDATE accounts SET balance_minor = balance_minor - p_amount_minor WHERE id = p_from;
    EXCEPTION WHEN check_violation THEN
        RAISE EXCEPTION 'insufficient funds' USING ERRCODE = 'P0402';
    END;
    UPDATE accounts SET balance_minor = balance_minor + p_amount_minor WHERE id = p_to;

    INSERT INTO transfers (from_account, to_account, amount_minor, currency)
    VALUES (p_from, p_to, p_amount_minor, p_currency)
    RETURNING id INTO v_transfer_id;

    INSERT INTO ledger_entries (transfer_id, account_id, amount_minor)
    VALUES (v_transfer_id, p_from, -p_amount_minor),
           (v_transfer_id, p_to,    p_amount_minor);

    INSERT INTO idempotency_keys (key, request_hash, transfer_id)
    VALUES (p_key, p_request_hash, v_transfer_id);

    INSERT INTO outbox (topic, payload)
    VALUES ('transfer.completed', jsonb_build_object(
        'transfer_id', v_transfer_id, 'from', p_from, 'to', p_to,
        'amount_minor', p_amount_minor, 'currency', p_currency));

    RETURN QUERY SELECT v_transfer_id, false;
END;
$$;
