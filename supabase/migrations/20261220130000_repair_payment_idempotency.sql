BEGIN;

ALTER TABLE public.bookings
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW();

CREATE TABLE IF NOT EXISTS public.payment_idempotency (
  booking_id TEXT NOT NULL REFERENCES public.bookings(id),
  key UUID NOT NULL,
  operation_type TEXT NOT NULL DEFAULT 'collect',
  payload_json TEXT NOT NULL DEFAULT '__legacy_unverifiable__',
  result_json JSONB NOT NULL DEFAULT '{}'::JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);
CREATE TABLE IF NOT EXISTS public.refund_idempotency (
  booking_id TEXT NOT NULL REFERENCES public.bookings(id),
  key UUID NOT NULL,
  operation_type TEXT NOT NULL DEFAULT 'refund',
  payload_json TEXT NOT NULL DEFAULT '__legacy_unverifiable__',
  result_json JSONB NOT NULL DEFAULT '{}'::JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

ALTER TABLE public.payment_idempotency
  ADD COLUMN IF NOT EXISTS operation_type TEXT,
  ADD COLUMN IF NOT EXISTS payload_json TEXT,
  ADD COLUMN IF NOT EXISTS result_json JSONB NOT NULL DEFAULT '{}'::JSONB,
  ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ NOT NULL DEFAULT NOW();
ALTER TABLE public.refund_idempotency
  ADD COLUMN IF NOT EXISTS operation_type TEXT,
  ADD COLUMN IF NOT EXISTS payload_json TEXT,
  ADD COLUMN IF NOT EXISTS result_json JSONB NOT NULL DEFAULT '{}'::JSONB,
  ADD COLUMN IF NOT EXISTS created_at TIMESTAMPTZ NOT NULL DEFAULT NOW();

UPDATE public.payment_idempotency
   SET operation_type = 'collect'
 WHERE operation_type IS NULL;
UPDATE public.refund_idempotency
   SET operation_type = 'refund'
 WHERE operation_type IS NULL;
UPDATE public.payment_idempotency
   SET payload_json = '__legacy_unverifiable__'
 WHERE payload_json IS NULL OR payload_json = '';
UPDATE public.refund_idempotency
   SET payload_json = '__legacy_unverifiable__'
 WHERE payload_json IS NULL OR payload_json = '';

ALTER TABLE public.payment_idempotency
  ALTER COLUMN booking_id SET NOT NULL,
  ALTER COLUMN key SET NOT NULL,
  ALTER COLUMN operation_type SET DEFAULT 'collect',
  ALTER COLUMN operation_type SET NOT NULL,
  ALTER COLUMN payload_json SET DEFAULT '__legacy_unverifiable__',
  ALTER COLUMN payload_json SET NOT NULL;
ALTER TABLE public.refund_idempotency
  ALTER COLUMN booking_id SET NOT NULL,
  ALTER COLUMN key SET NOT NULL,
  ALTER COLUMN operation_type SET DEFAULT 'refund',
  ALTER COLUMN operation_type SET NOT NULL,
  ALTER COLUMN payload_json SET DEFAULT '__legacy_unverifiable__',
  ALTER COLUMN payload_json SET NOT NULL;

DO $$
DECLARE
  v_table REGCLASS;
  v_booking_att SMALLINT;
  v_key_att SMALLINT;
  v_constraint RECORD;
  v_expected_pk SMALLINT[];
BEGIN
  FOREACH v_table IN ARRAY ARRAY[
    'public.payment_idempotency'::REGCLASS,
    'public.refund_idempotency'::REGCLASS
  ] LOOP
    SELECT attnum INTO v_booking_att
      FROM pg_attribute
     WHERE attrelid = v_table AND attname = 'booking_id' AND NOT attisdropped;
    SELECT attnum INTO v_key_att
      FROM pg_attribute
     WHERE attrelid = v_table AND attname = 'key' AND NOT attisdropped;

    FOR v_constraint IN
      SELECT conname, conkey
        FROM pg_constraint
       WHERE conrelid = v_table AND contype = 'f'
    LOOP
      IF v_booking_att = ANY(v_constraint.conkey) THEN
        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', v_table, v_constraint.conname);
      END IF;
    END LOOP;

    EXECUTE format('ALTER TABLE %s ALTER COLUMN booking_id TYPE TEXT USING booking_id::TEXT', v_table);
    EXECUTE format(
      'ALTER TABLE %s ADD CONSTRAINT %I FOREIGN KEY (booking_id) REFERENCES public.bookings(id)',
      v_table,
      CASE
        WHEN v_table = 'public.payment_idempotency'::REGCLASS THEN 'payment_idempotency_booking_id_fkey'
        ELSE 'refund_idempotency_booking_id_fkey'
      END
    );

    SELECT attnum INTO v_booking_att
      FROM pg_attribute
     WHERE attrelid = v_table AND attname = 'booking_id' AND NOT attisdropped;
    SELECT attnum INTO v_key_att
      FROM pg_attribute
     WHERE attrelid = v_table AND attname = 'key' AND NOT attisdropped;
    v_expected_pk := ARRAY[v_booking_att, v_key_att]::SMALLINT[];

    FOR v_constraint IN
      SELECT conname, conkey, contype
        FROM pg_constraint
       WHERE conrelid = v_table AND contype IN ('p', 'u')
    LOOP
      IF v_constraint.contype = 'p' AND v_constraint.conkey <> v_expected_pk THEN
        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', v_table, v_constraint.conname);
      ELSIF v_constraint.contype = 'u'
         AND (
           v_constraint.conkey = ARRAY[v_key_att]::SMALLINT[]
           OR v_constraint.conkey = ARRAY[v_booking_att]::SMALLINT[]
         ) THEN
        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', v_table, v_constraint.conname);
      END IF;
    END LOOP;

    IF NOT EXISTS (
      SELECT 1
        FROM pg_constraint
       WHERE conrelid = v_table AND contype = 'p' AND conkey = v_expected_pk
    ) THEN
      EXECUTE format('ALTER TABLE %s ADD PRIMARY KEY (booking_id, key)', v_table);
    END IF;
  END LOOP;
END;
$$;

ALTER TABLE public.payment_idempotency
  DROP CONSTRAINT IF EXISTS payment_idempotency_operation_type_check;
ALTER TABLE public.payment_idempotency
  ADD CONSTRAINT payment_idempotency_operation_type_check CHECK (operation_type IN ('collect', 'refund'));
ALTER TABLE public.refund_idempotency
  DROP CONSTRAINT IF EXISTS refund_idempotency_operation_type_check;
ALTER TABLE public.refund_idempotency
  ADD CONSTRAINT refund_idempotency_operation_type_check CHECK (operation_type = 'refund');

ALTER TABLE public.payment_idempotency ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.refund_idempotency ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS payment_idempotency_select_with_pin ON public.payment_idempotency;
CREATE POLICY payment_idempotency_select_with_pin
  ON public.payment_idempotency FOR SELECT TO anon, authenticated
  USING ((SELECT private.has_valid_crm_pin()));
DROP POLICY IF EXISTS payment_idempotency_insert_with_pin ON public.payment_idempotency;
CREATE POLICY payment_idempotency_insert_with_pin
  ON public.payment_idempotency FOR INSERT TO anon, authenticated
  WITH CHECK ((SELECT private.has_valid_crm_pin()));
DROP POLICY IF EXISTS refund_idempotency_select_with_pin ON public.refund_idempotency;
CREATE POLICY refund_idempotency_select_with_pin
  ON public.refund_idempotency FOR SELECT TO anon, authenticated
  USING ((SELECT private.has_valid_crm_pin()));
DROP POLICY IF EXISTS refund_idempotency_insert_with_pin ON public.refund_idempotency;
CREATE POLICY refund_idempotency_insert_with_pin
  ON public.refund_idempotency FOR INSERT TO anon, authenticated
  WITH CHECK ((SELECT private.has_valid_crm_pin()));

REVOKE ALL PRIVILEGES ON TABLE public.payment_idempotency, public.refund_idempotency
  FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT, INSERT ON TABLE public.payment_idempotency, public.refund_idempotency
  TO anon, authenticated, service_role;

DROP FUNCTION IF EXISTS public.safe_collect(UUID, NUMERIC, NUMERIC, UUID);
DROP FUNCTION IF EXISTS public.safe_refund(UUID, NUMERIC, NUMERIC, UUID);
DROP FUNCTION IF EXISTS public.safe_collect(TEXT, NUMERIC, NUMERIC, UUID);
DROP FUNCTION IF EXISTS public.safe_refund(TEXT, NUMERIC, NUMERIC, UUID);

CREATE OR REPLACE FUNCTION public.safe_collect(
  p_booking_id TEXT,
  p_add_gpay NUMERIC,
  p_add_cash NUMERIC,
  p_idempotency_key UUID,
  p_staff TEXT DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_price NUMERIC;
  v_balance NUMERIC;
  v_gpay NUMERIC;
  v_cash NUMERIC;
  v_add_gpay NUMERIC;
  v_add_cash NUMERIC;
  v_new_balance NUMERIC;
  v_new_gpay NUMERIC;
  v_new_cash NUMERIC;
  v_new_method TEXT;
  v_entry_method TEXT;
  v_payload TEXT;
  v_existing_payload TEXT;
  v_result JSONB;
  v_history_entry JSONB;
  v_operation_at TIMESTAMPTZ := NOW();
BEGIN
  IF p_booking_id IS NULL OR p_idempotency_key IS NULL
     OR p_add_gpay IS NULL OR p_add_cash IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Booking, idempotency key, and payment amounts are required';
  END IF;
  v_add_gpay := ROUND(p_add_gpay, 2);
  v_add_cash := ROUND(p_add_cash, 2);
  IF v_add_gpay < 0 OR v_add_cash < 0 OR ROUND(v_add_gpay + v_add_cash, 2) <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Payment amounts must be non-negative and total more than zero';
  END IF;
  v_payload := jsonb_build_object('add_gpay', v_add_gpay, 'add_cash', v_add_cash)::TEXT;

  SELECT ROUND(COALESCE(b.price, 0), 2),
         ROUND(COALESCE(b.advance, 0), 2),
         ROUND(COALESCE(b.gpay_paid, 0), 2),
         ROUND(COALESCE(b.cash_paid, 0), 2)
    INTO v_price, v_balance, v_gpay, v_cash
    FROM public.bookings AS b
   WHERE b.id = p_booking_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Booking was not found or is not accessible';
  END IF;

  SELECT i.payload_json, i.result_json
    INTO v_existing_payload, v_result
    FROM public.payment_idempotency AS i
   WHERE i.booking_id = p_booking_id AND i.key = p_idempotency_key;
  IF FOUND THEN
    IF v_existing_payload = '__legacy_unverifiable__' THEN
      RAISE EXCEPTION USING ERRCODE = 'P2014', MESSAGE = 'This legacy payment key has no saved payload; it cannot be retried safely';
    END IF;
    IF v_existing_payload <> v_payload THEN
      RAISE EXCEPTION USING ERRCODE = 'P2013', MESSAGE = 'Idempotency key was already used with a different payment payload';
    END IF;
    RETURN v_result;
  END IF;

  v_new_gpay := ROUND(v_gpay + v_add_gpay, 2);
  v_new_cash := ROUND(v_cash + v_add_cash, 2);
  v_new_balance := ROUND(v_balance + v_add_gpay + v_add_cash, 2);
  IF v_new_balance > v_price THEN
    RAISE EXCEPTION USING ERRCODE = 'P2011', MESSAGE = 'Payment exceeds the remaining booking balance';
  END IF;
  IF v_add_gpay > 0 AND v_add_cash > 0 THEN
    v_entry_method := 'split';
  ELSIF v_add_gpay > 0 THEN
    v_entry_method := 'gpay';
  ELSE
    v_entry_method := 'cash';
  END IF;
  IF v_new_gpay > 0 AND v_new_cash > 0 THEN
    v_new_method := 'split';
  ELSIF v_new_gpay > 0 THEN
    v_new_method := 'gpay';
  ELSE
    v_new_method := 'cash';
  END IF;

  v_history_entry := jsonb_strip_nulls(jsonb_build_object(
    'amount', ROUND(v_add_gpay + v_add_cash, 2),
    'gpay', v_add_gpay, 'cash', v_add_cash, 'method', v_entry_method,
    'type', 'balance', 'operation_type', 'collect', 'at', v_operation_at,
    'by', NULLIF(BTRIM(p_staff), '')
  ));
  v_result := jsonb_build_object(
    'booking_id', p_booking_id, 'advance', v_new_balance,
    'gpay_paid', v_new_gpay, 'cash_paid', v_new_cash,
    'payment_method', v_new_method, 'payment_log_entry', v_history_entry
  );
  INSERT INTO public.payment_idempotency
    (booking_id, key, operation_type, payload_json, result_json)
  VALUES (p_booking_id, p_idempotency_key, 'collect', v_payload, v_result);
  UPDATE public.bookings AS b
     SET advance = v_new_balance, gpay_paid = v_new_gpay,
         cash_paid = v_new_cash, payment_method = v_new_method,
         payment_log = COALESCE(b.payment_log, '[]'::JSONB) || jsonb_build_array(v_history_entry),
         updated_at = v_operation_at
   WHERE b.id = p_booking_id;
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.safe_refund(
  p_booking_id TEXT,
  p_refund_gpay NUMERIC,
  p_refund_cash NUMERIC,
  p_idempotency_key UUID,
  p_staff TEXT DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = ''
AS $$
DECLARE
  v_deposit NUMERIC;
  v_refunded NUMERIC;
  v_already_returned BOOLEAN;
  v_refund_gpay NUMERIC;
  v_refund_cash NUMERIC;
  v_new_refunded NUMERIC;
  v_entry_method TEXT;
  v_payload TEXT;
  v_existing_payload TEXT;
  v_result JSONB;
  v_history_entry JSONB;
  v_operation_at TIMESTAMPTZ := NOW();
BEGIN
  IF p_booking_id IS NULL OR p_idempotency_key IS NULL
     OR p_refund_gpay IS NULL OR p_refund_cash IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Booking, idempotency key, and refund amounts are required';
  END IF;
  v_refund_gpay := ROUND(p_refund_gpay, 2);
  v_refund_cash := ROUND(p_refund_cash, 2);
  IF v_refund_gpay < 0 OR v_refund_cash < 0
     OR ROUND(v_refund_gpay + v_refund_cash, 2) <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Refund amounts must be non-negative and total more than zero';
  END IF;
  v_payload := jsonb_build_object('refund_gpay', v_refund_gpay, 'refund_cash', v_refund_cash)::TEXT;

  SELECT ROUND(COALESCE(b.deposit, 0), 2),
         ROUND(COALESCE(b.deposit_refunded, 0), 2),
         COALESCE(b.deposit_returned, FALSE)
    INTO v_deposit, v_refunded, v_already_returned
    FROM public.bookings AS b
   WHERE b.id = p_booking_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Booking was not found or is not accessible';
  END IF;

  SELECT i.payload_json, i.result_json
    INTO v_existing_payload, v_result
    FROM public.refund_idempotency AS i
   WHERE i.booking_id = p_booking_id AND i.key = p_idempotency_key;
  IF FOUND THEN
    IF v_existing_payload = '__legacy_unverifiable__' THEN
      RAISE EXCEPTION USING ERRCODE = 'P2014', MESSAGE = 'This legacy refund key has no saved payload; it cannot be retried safely';
    END IF;
    IF v_existing_payload <> v_payload THEN
      RAISE EXCEPTION USING ERRCODE = 'P2013', MESSAGE = 'Idempotency key was already used with a different refund payload';
    END IF;
    RETURN v_result;
  END IF;

  IF v_already_returned AND v_refunded < v_deposit THEN
    RAISE EXCEPTION USING ERRCODE = 'P2012', MESSAGE = 'Deposit is already marked returned; reconcile its refund total before refunding again';
  END IF;
  v_new_refunded := ROUND(v_refunded + v_refund_gpay + v_refund_cash, 2);
  IF v_new_refunded > v_deposit THEN
    RAISE EXCEPTION USING ERRCODE = 'P2012', MESSAGE = 'Cumulative refund exceeds the remaining refundable deposit';
  END IF;
  IF v_refund_gpay > 0 AND v_refund_cash > 0 THEN
    v_entry_method := 'split';
  ELSIF v_refund_gpay > 0 THEN
    v_entry_method := 'gpay';
  ELSE
    v_entry_method := 'cash';
  END IF;

  v_history_entry := jsonb_strip_nulls(jsonb_build_object(
    'amount', ROUND(v_refund_gpay + v_refund_cash, 2),
    'gpay', v_refund_gpay, 'cash', v_refund_cash, 'method', v_entry_method,
    'type', 'refund', 'operation_type', 'refund', 'at', v_operation_at,
    'by', NULLIF(BTRIM(p_staff), '')
  ));
  v_result := jsonb_build_object(
    'booking_id', p_booking_id, 'deposit_refunded', v_new_refunded,
    'deposit_returned', v_new_refunded >= v_deposit,
    'payment_log_entry', v_history_entry
  );
  INSERT INTO public.refund_idempotency
    (booking_id, key, operation_type, payload_json, result_json)
  VALUES (p_booking_id, p_idempotency_key, 'refund', v_payload, v_result);
  UPDATE public.bookings AS b
     SET deposit_refunded = v_new_refunded,
         deposit_returned = (v_new_refunded >= v_deposit),
         deposit_returned_at = CASE
           WHEN v_new_refunded >= v_deposit THEN COALESCE(b.deposit_returned_at, v_operation_at)
           ELSE b.deposit_returned_at
         END,
         payment_log = COALESCE(b.payment_log, '[]'::JSONB) || jsonb_build_array(v_history_entry),
         updated_at = v_operation_at
   WHERE b.id = p_booking_id;
  RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.safe_collect(TEXT, NUMERIC, NUMERIC, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_collect(TEXT, NUMERIC, NUMERIC, UUID, TEXT) TO anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.safe_refund(TEXT, NUMERIC, NUMERIC, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_refund(TEXT, NUMERIC, NUMERIC, UUID, TEXT) TO anon, authenticated, service_role;

COMMIT;
