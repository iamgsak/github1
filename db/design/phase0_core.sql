-- Hotel ERP - Phase 0 core DDL
-- Verified against PostgreSQL 16.15: every constraint below was exercised,
-- including the cases it is meant to refuse. See the Phase 0 tab of the
-- design doc for the reasoning behind each decision.

CREATE EXTENSION IF NOT EXISTS btree_gist;

CREATE TYPE occupancy_kind AS ENUM
  ('reservation','out_of_order','out_of_service','house_use');

CREATE TABLE room (
  id          uuid PRIMARY KEY,
  tenant_id   uuid NOT NULL,
  property_id uuid NOT NULL,
  number      text NOT NULL,
  room_type   text NOT NULL,
  UNIQUE (property_id, number)
);

-- Every cause of a room being unavailable lives in ONE table,
-- so ONE constraint covers all of them.
CREATE TABLE room_occupancy (
  id             bigserial PRIMARY KEY,
  tenant_id      uuid NOT NULL,
  property_id    uuid NOT NULL,
  room_id        uuid NOT NULL REFERENCES room(id),
  kind           occupancy_kind NOT NULL,
  reservation_id uuid,
  arrival        date NOT NULL,
  departure      date NOT NULL,
  stay           daterange GENERATED ALWAYS AS
                   (daterange(arrival, departure, '[)')) STORED,
  cancelled_at   timestamptz,
  CONSTRAINT departure_after_arrival CHECK (departure > arrival),
  CONSTRAINT reservation_ref CHECK
    ((kind = 'reservation') = (reservation_id IS NOT NULL)),
  CONSTRAINT no_double_allocation
    EXCLUDE USING gist (room_id WITH =, stay WITH &&)
    WHERE (cancelled_at IS NULL)
);

CREATE TYPE usali_dept AS ENUM ('rooms','food_beverage','spa','other_operated','misc_income',
  'admin_general','it_systems','sales_marketing','pom','utilities');
CREATE TYPE rate_source AS ENUM ('spot','fx_desk','card_settlement','none');

CREATE TABLE account (
  code  int PRIMARY KEY CHECK (code BETWEEN 100000 AND 999999),
  name  text NOT NULL
);

CREATE TABLE period_lock (
  tenant_id      uuid NOT NULL,
  property_id    uuid NOT NULL,
  locked_through date NOT NULL,
  PRIMARY KEY (tenant_id, property_id)
);

CREATE TABLE journal (
  id            bigserial PRIMARY KEY,
  tenant_id     uuid NOT NULL,
  property_id   uuid NOT NULL,
  business_date date NOT NULL,
  posted_at     timestamptz NOT NULL DEFAULT now(),
  source        text NOT NULL,
  source_ref    text
);

CREATE TABLE journal_line (
  id            bigserial PRIMARY KEY,
  journal_id    bigint NOT NULL REFERENCES journal(id),
  account_code  int NOT NULL REFERENCES account(code),
  property_id   uuid NOT NULL,
  dept          usali_dept,
  txn_currency  char(3) NOT NULL,
  txn_amount    numeric(18,4) NOT NULL,
  rate          numeric(18,8) NOT NULL,
  func_amount   numeric(18,4) NOT NULL,
  rate_source   rate_source NOT NULL,
  CONSTRAINT func_amount_agrees
    CHECK (func_amount = round(txn_amount * rate, 4)),
  -- the chart's block allocation, enforced in the schema
  CONSTRAINT dept_matches_account_block CHECK (
    CASE
      WHEN account_code BETWEEN 400000 AND 799999 THEN dept IS NOT NULL
      WHEN account_code >= 800000                 THEN dept IS NULL
      ELSE dept IS NULL
    END)
);

-- A journal must balance in the functional currency. DEFERRED so lines
-- can be inserted one at a time inside the transaction.
CREATE FUNCTION assert_journal_balanced() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE s numeric(18,4);
BEGIN
  SELECT coalesce(sum(func_amount),0) INTO s
    FROM journal_line WHERE journal_id = NEW.journal_id;
  IF s <> 0 THEN
    RAISE EXCEPTION 'journal % does not balance: functional total is %', NEW.journal_id, s;
  END IF;
  RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER journal_must_balance
  AFTER INSERT ON journal_line
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION assert_journal_balanced();

-- Closed periods refuse new postings.
CREATE FUNCTION assert_period_open() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE lt date;
BEGIN
  SELECT locked_through INTO lt FROM period_lock
   WHERE tenant_id = NEW.tenant_id AND property_id = NEW.property_id;
  IF lt IS NOT NULL AND NEW.business_date <= lt THEN
    RAISE EXCEPTION 'period closed through %, cannot post to %', lt, NEW.business_date;
  END IF;
  RETURN NEW;
END $$;

CREATE TRIGGER journal_period_guard BEFORE INSERT ON journal
  FOR EACH ROW EXECUTE FUNCTION assert_period_open();

CREATE TABLE posting_queue (
  id            bigserial PRIMARY KEY,
  tenant_id     uuid NOT NULL,
  property_id   uuid NOT NULL,
  business_date date NOT NULL,
  kind          text NOT NULL,
  payload       jsonb NOT NULL,
  dedup_key     text NOT NULL,
  enqueued_at   timestamptz NOT NULL DEFAULT now(),
  consumed_at   timestamptz,
  journal_id    bigint REFERENCES journal(id),
  attempts      int NOT NULL DEFAULT 0,
  last_error    text,
  CONSTRAINT one_posting_per_key UNIQUE (tenant_id, dedup_key)
);

INSERT INTO account VALUES (410010,'Rooms revenue - transient'),(110210,'Guest ledger'),(860100,'A&G salaries'),(210300,'Output CGST payable');

DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hotel_ops') THEN
    CREATE ROLE hotel_ops LOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'hotel_fin') THEN
    CREATE ROLE hotel_fin LOGIN;
  END IF;
END $$;

-- operations may run the hotel
GRANT SELECT, INSERT, UPDATE ON room, room_occupancy TO hotel_ops;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO hotel_ops, hotel_fin;
-- operations may READ the account map and period locks, never write them
GRANT SELECT ON account, period_lock TO hotel_ops;
-- the queue is the ONLY sanctioned path, and it is asymmetric
GRANT INSERT ON posting_queue TO hotel_ops;
GRANT SELECT, UPDATE ON posting_queue TO hotel_fin;
-- the ledger is finance's alone
GRANT SELECT, INSERT ON journal, journal_line TO hotel_fin;
GRANT SELECT, INSERT, UPDATE, DELETE ON account, period_lock TO hotel_fin;
GRANT SELECT ON room, room_occupancy TO hotel_fin;
