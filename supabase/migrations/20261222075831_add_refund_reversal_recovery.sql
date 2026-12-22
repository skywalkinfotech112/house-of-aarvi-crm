BEGIN;

-- Refund reversal & recovery workflow + CRM PIN & staff attribution enforcement
-- on safe_collect and safe_adjust_refund.
-- Uses existing CRM PIN authorization (private.has_valid_crm_pin()) with NO
-- Supabase Auth accounts. Staff name is application-provided attribution.

DO $migration$
BEGIN
  IF to_regclass('public.bookings') IS NULL
     OR to_regclass('public.payment_idempotency') IS NULL
     OR to_regclass('public.refund_idempotency') IS NULL THEN
    RAISE EXCEPTION 'Required booking or idempotency tables are missing';
  END IF;
  IF NOT EXISTS (
    SELECT 1
      FROM information_schema.columns
     WHERE table_schema = 'public'
       AND table_name = 'bookings'
       AND column_name IN (
         'id', 'price', 'advance', 'gpay_paid', 'cash_paid', 'payment_method',
         'deposit', 'deposit_refunded', 'deposit_returned',
         'deposit_returned_at', 'payment_log', 'updated_at'
       )
    HAVING count(DISTINCT column_name) = 12
  ) THEN
    RAISE EXCEPTION 'Required booking financial columns are missing';
  END IF;
  IF to_regclass('private.app_config') IS NULL
     OR to_regprocedure('private.has_valid_crm_pin()') IS NULL THEN
    RAISE EXCEPTION 'Required CRM PIN authorization objects are missing';
  END IF;
END;
$migration$;

CREATE TABLE IF NOT EXISTS private.refund_adjustment_idempotency (
  booking_id TEXT NOT NULL REFERENCES public.bookings(id) ON DELETE RESTRICT,
  key UUID NOT NULL,
  refund_log_index INTEGER NOT NULL CHECK (refund_log_index > 0),
  action_type TEXT NOT NULL CHECK (
    action_type IN ('unpaid_reversal', 'recovery')
  ),
  amount NUMERIC(12, 2) NOT NULL CHECK (amount > 0),
  reason TEXT NOT NULL CHECK (length(btrim(reason)) BETWEEN 1 AND 500),
  recovery_date DATE,
  recovery_method TEXT CHECK (
    recovery_method IS NULL OR recovery_method IN ('cash', 'gpay')
  ),
  recovery_reference TEXT,
  refund_entry JSONB NOT NULL,
  payload_json TEXT NOT NULL,
  result_json JSONB NOT NULL,
  staff_name TEXT NOT NULL CHECK (length(btrim(staff_name)) BETWEEN 1 AND 60),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  PRIMARY KEY (booking_id, key),
  CHECK (
    (action_type = 'unpaid_reversal'
      AND recovery_date IS NULL
      AND recovery_method IS NULL
      AND recovery_reference IS NULL)
    OR
    (action_type = 'recovery'
      AND recovery_date IS NOT NULL
      AND recovery_method IS NOT NULL)
  ),
  CHECK (
    recovery_method = 'gpay'
    OR recovery_reference IS NULL
  )
);

CREATE INDEX IF NOT EXISTS refund_adjustment_idempotency_target_idx
  ON private.refund_adjustment_idempotency
    (booking_id, refund_log_index, created_at);

ALTER TABLE private.refund_adjustment_idempotency ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.refund_adjustment_idempotency
  FROM PUBLIC, anon, authenticated, service_role;

-- Enforce CRM PIN and required staff attribution on safe_collect while keeping
-- the exact 5-argument signature used by PostgREST and index.html.
CREATE OR REPLACE FUNCTION public.safe_collect(
  p_booking_id TEXT,
  p_add_gpay NUMERIC,
  p_add_cash NUMERIC,
  p_idempotency_key UUID,
  p_staff TEXT DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = ''
AS $function$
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
  v_staff TEXT;
  v_payload TEXT;
  v_existing_payload TEXT;
  v_result JSONB;
  v_history_entry JSONB;
  v_operation_at TIMESTAMPTZ := NOW();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030',
      MESSAGE = 'A valid CRM PIN is required';
  END IF;

  v_staff := NULLIF(BTRIM(p_staff), '');
  IF v_staff IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031',
      MESSAGE = 'Staff name is required for every payment';
  END IF;
  IF LENGTH(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031',
      MESSAGE = 'Staff name exceeds the allowed length';
  END IF;

  IF p_booking_id IS NULL OR p_idempotency_key IS NULL
     OR p_add_gpay IS NULL OR p_add_cash IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Booking, idempotency key, and payment amounts are required';
  END IF;

  v_add_gpay := ROUND(p_add_gpay, 2);
  v_add_cash := ROUND(p_add_cash, 2);
  IF v_add_gpay < 0 OR v_add_cash < 0
     OR ROUND(v_add_gpay + v_add_cash, 2) <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Payment amounts must be non-negative and total more than zero';
  END IF;
  v_payload := jsonb_build_object(
    'add_gpay', v_add_gpay,
    'add_cash', v_add_cash
  )::TEXT;

  SELECT ROUND(COALESCE(b.price, 0), 2),
         ROUND(COALESCE(b.advance, 0), 2),
         ROUND(COALESCE(b.gpay_paid, 0), 2),
         ROUND(COALESCE(b.cash_paid, 0), 2)
    INTO v_price, v_balance, v_gpay, v_cash
    FROM public.bookings AS b
   WHERE b.id = p_booking_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015',
      MESSAGE = 'Booking was not found or is not accessible';
  END IF;

  SELECT i.payload_json, i.result_json
    INTO v_existing_payload, v_result
    FROM public.payment_idempotency AS i
   WHERE i.booking_id = p_booking_id
     AND i.key = p_idempotency_key;
  IF FOUND THEN
    IF v_existing_payload = '__legacy_unverifiable__' THEN
      RAISE EXCEPTION USING ERRCODE = 'P2014',
        MESSAGE = 'This legacy payment key has no saved payload; it cannot be retried safely';
    END IF;
    IF v_existing_payload <> v_payload THEN
      RAISE EXCEPTION USING ERRCODE = 'P2013',
        MESSAGE = 'Idempotency key was already used with a different payment payload';
    END IF;
    RETURN v_result;
  END IF;

  v_new_gpay := ROUND(v_gpay + v_add_gpay, 2);
  v_new_cash := ROUND(v_cash + v_add_cash, 2);
  v_new_balance := ROUND(v_balance + v_add_gpay + v_add_cash, 2);
  IF v_new_balance > v_price THEN
    RAISE EXCEPTION USING ERRCODE = 'P2011',
      MESSAGE = 'Payment exceeds the remaining booking balance';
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
    'gpay', v_add_gpay,
    'cash', v_add_cash,
    'method', v_entry_method,
    'type', 'balance',
    'operation_type', 'collect',
    'at', v_operation_at,
    'by', v_staff
  ));
  v_result := jsonb_build_object(
    'booking_id', p_booking_id,
    'advance', v_new_balance,
    'gpay_paid', v_new_gpay,
    'cash_paid', v_new_cash,
    'payment_method', v_new_method,
    'payment_log_entry', v_history_entry
  );

  INSERT INTO public.payment_idempotency
    (booking_id, key, operation_type, payload_json, result_json)
  VALUES
    (p_booking_id, p_idempotency_key, 'collect', v_payload, v_result);

  UPDATE public.bookings AS b
     SET advance = v_new_balance,
         gpay_paid = v_new_gpay,
         cash_paid = v_new_cash,
         payment_method = v_new_method,
         payment_log = COALESCE(b.payment_log, '[]'::JSONB)
           || jsonb_build_array(v_history_entry),
         updated_at = v_operation_at
   WHERE b.id = p_booking_id;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.safe_collect(TEXT, NUMERIC, NUMERIC, UUID, TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_collect(TEXT, NUMERIC, NUMERIC, UUID, TEXT)
  TO anon, authenticated, service_role;

-- Atomic unpaid refund reversal and actual money recovery RPC.
-- SECURITY DEFINER is strictly required only to write private.refund_adjustment_idempotency,
-- which has no direct privileges for anon/authenticated. The very first statement enforces
-- private.has_valid_crm_pin() so unauthorized callers are rejected immediately.
CREATE OR REPLACE FUNCTION public.safe_adjust_refund(
  p_booking_id TEXT,
  p_refund_log_index INTEGER,
  p_action_type TEXT,
  p_amount NUMERIC,
  p_reason TEXT,
  p_recovery_date DATE,
  p_recovery_method TEXT,
  p_recovery_reference TEXT,
  p_idempotency_key UUID,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_staff TEXT;
  v_deposit NUMERIC;
  v_refunded NUMERIC;
  v_payment_log JSONB;
  v_refund_entry JSONB;
  v_previous_refund_entry JSONB;
  v_refund_amount NUMERIC;
  v_adjusted_amount NUMERIC;
  v_remaining_amount NUMERIC;
  v_amount NUMERIC;
  v_action_type TEXT;
  v_reason TEXT;
  v_recovery_date DATE;
  v_recovery_method TEXT;
  v_recovery_reference TEXT;
  v_new_refunded NUMERIC;
  v_payload TEXT;
  v_existing_payload TEXT;
  v_result JSONB;
  v_history_entry JSONB;
  v_operation_at TIMESTAMPTZ := NOW();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030',
      MESSAGE = 'A valid CRM PIN is required';
  END IF;

  v_staff := NULLIF(BTRIM(p_staff), '');
  IF v_staff IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031',
      MESSAGE = 'Staff name is required for every refund adjustment';
  END IF;
  IF LENGTH(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031',
      MESSAGE = 'Staff name exceeds the allowed length';
  END IF;

  v_action_type := NULLIF(BTRIM(p_action_type), '');
  v_reason := NULLIF(BTRIM(p_reason), '');
  v_recovery_method := NULLIF(LOWER(BTRIM(p_recovery_method)), '');
  v_recovery_reference := NULLIF(BTRIM(p_recovery_reference), '');
  v_recovery_date := p_recovery_date;

  IF p_booking_id IS NULL OR p_refund_log_index IS NULL
     OR p_refund_log_index <= 0 OR p_idempotency_key IS NULL
     OR p_amount IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2032',
      MESSAGE = 'Booking, refund entry, amount, and idempotency key are required';
  END IF;
  v_amount := ROUND(p_amount, 2);
  IF v_action_type IS NULL
     OR v_action_type NOT IN ('unpaid_reversal', 'recovery') THEN
    RAISE EXCEPTION USING ERRCODE = 'P2033',
      MESSAGE = 'Select an unpaid reversal or an actual recovery';
  END IF;
  IF v_amount <= 0 OR v_reason IS NULL OR LENGTH(v_reason) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2034',
      MESSAGE = 'Enter a positive amount and a reason of at most 500 characters';
  END IF;
  IF LENGTH(COALESCE(v_recovery_reference, '')) > 120 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2034',
      MESSAGE = 'Recovery reference exceeds the allowed length';
  END IF;
  IF v_action_type = 'recovery' THEN
    IF v_recovery_date IS NULL
       OR v_recovery_method IS NULL
       OR v_recovery_method NOT IN ('cash', 'gpay')
       OR (v_recovery_method = 'cash' AND v_recovery_reference IS NOT NULL) THEN
      RAISE EXCEPTION USING ERRCODE = 'P2036',
        MESSAGE = 'Actual recovery requires a date and Cash or GPay method; a reference is only valid for GPay';
    END IF;
  ELSIF v_recovery_date IS NOT NULL
     OR v_recovery_method IS NOT NULL
     OR v_recovery_reference IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2036',
      MESSAGE = 'Recovery details cannot be supplied for an unpaid reversal';
  END IF;

  v_payload := jsonb_build_object(
    'refund_log_index', p_refund_log_index,
    'action_type', v_action_type,
    'amount', v_amount,
    'reason', v_reason,
    'recovery_date', v_recovery_date,
    'recovery_method', v_recovery_method,
    'recovery_reference', v_recovery_reference
  )::TEXT;

  SELECT ROUND(COALESCE(b.deposit, 0), 2),
         ROUND(COALESCE(b.deposit_refunded, 0), 2),
         COALESCE(b.payment_log, '[]'::JSONB)
    INTO v_deposit, v_refunded, v_payment_log
    FROM public.bookings AS b
   WHERE b.id = p_booking_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2032',
      MESSAGE = 'Booking was not found or is not accessible';
  END IF;

  SELECT i.payload_json, i.result_json
    INTO v_existing_payload, v_result
    FROM private.refund_adjustment_idempotency AS i
   WHERE i.booking_id = p_booking_id
     AND i.key = p_idempotency_key;
  IF FOUND THEN
    IF v_existing_payload <> v_payload THEN
      RAISE EXCEPTION USING ERRCODE = 'P2037',
        MESSAGE = 'Idempotency key was already used with a different refund adjustment payload';
    END IF;
    RETURN v_result;
  END IF;

  IF jsonb_typeof(v_payment_log) <> 'array' THEN
    RAISE EXCEPTION USING ERRCODE = 'P2032',
      MESSAGE = 'Booking refund history is not a valid array';
  END IF;
  SELECT entry.value
    INTO v_refund_entry
    FROM jsonb_array_elements(v_payment_log) WITH ORDINALITY AS entry(value, position)
   WHERE entry.position = p_refund_log_index;
  IF NOT FOUND OR v_refund_entry->>'type' <> 'refund' THEN
    RAISE EXCEPTION USING ERRCODE = 'P2032',
      MESSAGE = 'The selected refund entry is no longer available';
  END IF;
  SELECT i.refund_entry
    INTO v_previous_refund_entry
    FROM private.refund_adjustment_idempotency AS i
   WHERE i.booking_id = p_booking_id
     AND i.refund_log_index = p_refund_log_index
   ORDER BY i.created_at
   LIMIT 1;
  IF FOUND AND v_previous_refund_entry IS DISTINCT FROM v_refund_entry THEN
    RAISE EXCEPTION USING ERRCODE = 'P2032',
      MESSAGE = 'Refund history changed after an earlier adjustment; reconcile the ledger first';
  END IF;

  v_refund_amount := ROUND(
    COALESCE(
      NULLIF(v_refund_entry->>'amount', '')::NUMERIC,
      COALESCE(NULLIF(v_refund_entry->>'gpay', '')::NUMERIC, 0)
        + COALESCE(NULLIF(v_refund_entry->>'cash', '')::NUMERIC, 0)
    ),
    2
  );
  IF v_refund_amount <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2032',
      MESSAGE = 'The selected refund has no valid positive amount';
  END IF;

  SELECT ROUND(COALESCE(SUM(i.amount), 0), 2)
    INTO v_adjusted_amount
    FROM private.refund_adjustment_idempotency AS i
   WHERE i.booking_id = p_booking_id
     AND i.refund_log_index = p_refund_log_index;
  v_remaining_amount := ROUND(v_refund_amount - v_adjusted_amount, 2);
  IF v_remaining_amount <= 0 OR v_amount > v_remaining_amount THEN
    RAISE EXCEPTION USING ERRCODE = 'P2035',
      MESSAGE = 'Adjustment exceeds the remaining amount of this refund';
  END IF;
  IF v_action_type = 'unpaid_reversal'
     AND (v_adjusted_amount > 0 OR v_amount <> v_remaining_amount) THEN
    RAISE EXCEPTION USING ERRCODE = 'P2035',
      MESSAGE = 'An unpaid refund must be reversed in full before any recovery is recorded';
  END IF;
  IF v_refunded < v_amount THEN
    RAISE EXCEPTION USING ERRCODE = 'P2035',
      MESSAGE = 'Booking refund total is lower than this adjustment; reconcile the refund ledger first';
  END IF;

  v_new_refunded := ROUND(v_refunded - v_amount, 2);
  v_history_entry := jsonb_strip_nulls(jsonb_build_object(
    'type', 'refund_adjustment',
    'operation_type', CASE
      WHEN v_action_type = 'unpaid_reversal' THEN 'refund_reversal'
      ELSE 'refund_recovery'
    END,
    'refund_log_index', p_refund_log_index,
    'idempotency_key', p_idempotency_key,
    'amount', v_amount,
    'refund_amount', v_refund_amount,
    'reason', v_reason,
    'recovery_date', v_recovery_date,
    'recovery_method', v_recovery_method,
    'recovery_reference', v_recovery_reference,
    'at', v_operation_at,
    'by', v_staff
  ));
  v_result := jsonb_build_object(
    'booking_id', p_booking_id,
    'refund_log_index', p_refund_log_index,
    'adjustment_type', v_action_type,
    'adjustment_amount', v_amount,
    'deposit_refunded', v_new_refunded,
    'deposit_returned', v_new_refunded >= v_deposit,
    'payment_log_entry', v_history_entry
  );

  INSERT INTO private.refund_adjustment_idempotency
    (booking_id, key, refund_log_index, action_type, amount, reason,
     recovery_date, recovery_method, recovery_reference, refund_entry,
     payload_json, result_json, staff_name, created_at)
  VALUES
    (p_booking_id, p_idempotency_key, p_refund_log_index, v_action_type,
     v_amount, v_reason, v_recovery_date, v_recovery_method,
     v_recovery_reference, v_refund_entry, v_payload, v_result,
     v_staff, v_operation_at);

  UPDATE public.bookings AS b
     SET deposit_refunded = v_new_refunded,
         deposit_returned = (v_new_refunded >= v_deposit),
         deposit_returned_at = CASE
           WHEN v_new_refunded >= v_deposit
             THEN COALESCE(b.deposit_returned_at, v_operation_at)
           ELSE NULL
         END,
         payment_log = v_payment_log || jsonb_build_array(v_history_entry),
         updated_at = v_operation_at
   WHERE b.id = p_booking_id;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.safe_adjust_refund(
  TEXT, INTEGER, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, UUID, TEXT
) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_adjust_refund(
  TEXT, INTEGER, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, UUID, TEXT
) TO anon, authenticated, service_role;

COMMIT;
