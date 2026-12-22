BEGIN;

-- Fresh append-only payment & return history:
-- 1. Adds bookings.actual_return_date to keep actual item return date separate
--    from scheduled return_date and deposit refund status.
-- 2. Widens payment_idempotency.operation_type to include 'booking' and 'advance'.
-- 3. Enforces append-only payment_log at the trigger level in private.guard_booking_writes().
-- 4. Adds atomic, server-timestamped, idempotent public.safe_create_booking().
-- 5. Updates public.safe_collect() to record payment_date, payment_type, and transaction_id.
-- 6. Adds atomic public.safe_mark_returned() that never alters deposit_refunded/deposit_returned.

ALTER TABLE public.bookings
  ADD COLUMN IF NOT EXISTS actual_return_date DATE;

ALTER TABLE public.payment_idempotency
  DROP CONSTRAINT IF EXISTS payment_idempotency_operation_type_check;
ALTER TABLE public.payment_idempotency
  ADD CONSTRAINT payment_idempotency_operation_type_check
  CHECK (operation_type IN ('booking', 'advance', 'collect', 'refund'));

CREATE OR REPLACE FUNCTION private.guard_booking_writes()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO ''
AS $function$
DECLARE
  v_old_len INTEGER;
  v_new_len INTEGER;
  v_idx INTEGER;
BEGIN
  NEW.updated_at := NOW();

  -- Enforce append-only payment & refund history on UPDATE.
  IF TG_OP = 'UPDATE' THEN
    IF OLD.payment_log IS NOT NULL AND jsonb_typeof(OLD.payment_log) = 'array' THEN
      v_old_len := jsonb_array_length(OLD.payment_log);
      IF v_old_len > 0 THEN
        IF NEW.payment_log IS NULL OR jsonb_typeof(NEW.payment_log) <> 'array' THEN
          RAISE EXCEPTION USING ERRCODE = 'P2040',
            MESSAGE = 'Payment and refund history is append-only and cannot be erased or modified';
        END IF;
        v_new_len := jsonb_array_length(NEW.payment_log);
        IF v_new_len < v_old_len THEN
          RAISE EXCEPTION USING ERRCODE = 'P2040',
            MESSAGE = 'Payment and refund history is append-only and cannot be erased or modified';
        END IF;
        FOR v_idx IN 0..(v_old_len - 1) LOOP
          IF (NEW.payment_log -> v_idx) IS DISTINCT FROM (OLD.payment_log -> v_idx) THEN
            RAISE EXCEPTION USING ERRCODE = 'P2040',
              MESSAGE = 'Payment and refund history is append-only and cannot be erased or modified';
          END IF;
        END LOOP;
      END IF;
    END IF;
  END IF;

  IF NEW.deleted_at IS NULL THEN
    IF EXISTS (
      SELECT 1
        FROM public.bookings b
       WHERE b.id <> NEW.id
         AND b.deleted_at IS NULL
         AND LOWER(b.design) = LOWER(NEW.design)
         AND b.book_date <= NEW.return_date
         AND b.return_date >= NEW.book_date
    ) THEN
      RAISE EXCEPTION 'This design is already booked for the selected date range.'
        USING ERRCODE = '23P01';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

-- Drop previous 5-arg signature so PostgREST sees a single unambiguous function
-- (p_payment_date defaults to NULL so both 5-arg and 6-arg RPC calls still work).
DROP FUNCTION IF EXISTS public.safe_collect(TEXT, NUMERIC, NUMERIC, UUID, TEXT);

CREATE OR REPLACE FUNCTION public.safe_collect(
  p_booking_id TEXT,
  p_add_gpay NUMERIC,
  p_add_cash NUMERIC,
  p_idempotency_key UUID,
  p_staff TEXT,
  p_payment_date DATE DEFAULT NULL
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
  v_payment_date DATE;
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

  v_payment_date := COALESCE(p_payment_date, (v_operation_at AT TIME ZONE 'Asia/Kolkata')::DATE);
  v_payload := jsonb_build_object(
    'add_gpay', v_add_gpay,
    'add_cash', v_add_cash,
    'payment_date', v_payment_date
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
      -- Also allow matching pre-date legacy retry shape if only payment_date differed wasn't stored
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
    'transaction_id', p_idempotency_key,
    'amount', ROUND(v_add_gpay + v_add_cash, 2),
    'gpay', v_add_gpay,
    'cash', v_add_cash,
    'method', v_entry_method,
    'type', 'balance',
    'payment_type', 'balance',
    'operation_type', 'collect',
    'payment_date', v_payment_date,
    'at', v_operation_at,
    'by', v_staff
  ));
  v_result := jsonb_build_object(
    'booking_id', p_booking_id,
    'transaction_id', p_idempotency_key,
    'payment_date', v_payment_date,
    'advance', v_new_balance,
    'remaining_balance', ROUND(v_price - v_new_balance, 2),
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
         updated_by = v_staff,
         updated_at = v_operation_at
   WHERE b.id = p_booking_id;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.safe_collect(TEXT, NUMERIC, NUMERIC, UUID, TEXT, DATE)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_collect(TEXT, NUMERIC, NUMERIC, UUID, TEXT, DATE)
  TO anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.safe_create_booking(
  p_booking_id TEXT,
  p_customer TEXT,
  p_mobile TEXT,
  p_design TEXT,
  p_book_date DATE,
  p_return_date DATE,
  p_original_price NUMERIC,
  p_discount_type TEXT,
  p_discount_value NUMERIC,
  p_add_gpay NUMERIC,
  p_add_cash NUMERIC,
  p_deposit NUMERIC,
  p_deposit_method TEXT,
  p_note TEXT,
  p_payment_date DATE,
  p_idempotency_key UUID,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = ''
AS $function$
DECLARE
  v_staff TEXT;
  v_booking_id TEXT;
  v_customer TEXT;
  v_mobile TEXT;
  v_design TEXT;
  v_return_date DATE;
  v_discount_type TEXT;
  v_original_price NUMERIC;
  v_discount_value NUMERIC;
  v_discount_amount NUMERIC;
  v_price NUMERIC;
  v_add_gpay NUMERIC;
  v_add_cash NUMERIC;
  v_advance NUMERIC;
  v_deposit NUMERIC;
  v_deposit_method TEXT;
  v_note TEXT;
  v_payment_date DATE;
  v_payment_method TEXT;
  v_payload TEXT;
  v_existing_payload TEXT;
  v_result JSONB;
  v_history_entry JSONB := NULL;
  v_payment_log JSONB := '[]'::JSONB;
  v_operation_at TIMESTAMPTZ := NOW();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030',
      MESSAGE = 'A valid CRM PIN is required';
  END IF;

  v_staff := NULLIF(BTRIM(p_staff), '');
  IF v_staff IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031',
      MESSAGE = 'Staff name is required for every booking';
  END IF;
  IF LENGTH(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031',
      MESSAGE = 'Staff name exceeds the allowed length';
  END IF;

  v_booking_id := NULLIF(BTRIM(p_booking_id), '');
  v_customer := NULLIF(BTRIM(p_customer), '');
  v_mobile := COALESCE(BTRIM(p_mobile), '');
  v_design := NULLIF(BTRIM(p_design), '');
  v_return_date := COALESCE(p_return_date, p_book_date);
  v_deposit_method := COALESCE(NULLIF(LOWER(BTRIM(p_deposit_method)), ''), 'cash');
  v_note := COALESCE(BTRIM(p_note), '');
  v_discount_type := COALESCE(NULLIF(LOWER(BTRIM(p_discount_type)), ''), 'none');

  IF v_booking_id IS NULL OR v_customer IS NULL OR v_design IS NULL
     OR p_book_date IS NULL OR p_idempotency_key IS NULL
     OR p_original_price IS NULL OR p_add_gpay IS NULL OR p_add_cash IS NULL
     OR p_deposit IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Booking details, idempotency key, price, deposit, and payment amounts are required';
  END IF;
  IF v_return_date < p_book_date THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Return date cannot be before booking date';
  END IF;
  IF v_deposit_method NOT IN ('cash', 'gpay') THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Deposit method must be cash or gpay';
  END IF;

  v_original_price := ROUND(p_original_price, 2);
  v_discount_value := ROUND(COALESCE(p_discount_value, 0), 2);
  v_add_gpay := ROUND(p_add_gpay, 2);
  v_add_cash := ROUND(p_add_cash, 2);
  v_deposit := ROUND(p_deposit, 2);

  IF v_original_price < 0 OR v_discount_value < 0 OR v_deposit < 0
     OR v_add_gpay < 0 OR v_add_cash < 0 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Price, discount, deposit, and payment amounts cannot be negative';
  END IF;

  IF v_discount_type = 'none' THEN
    v_discount_value := 0;
    v_discount_amount := 0;
    v_price := v_original_price;
  ELSIF v_discount_type = 'percentage' THEN
    IF v_discount_value > 100 THEN
      RAISE EXCEPTION USING ERRCODE = 'P2010',
        MESSAGE = 'Percentage discount cannot exceed 100%';
    END IF;
    v_discount_amount := ROUND(v_original_price * v_discount_value / 100, 2);
    v_price := ROUND(v_original_price - v_discount_amount, 2);
  ELSIF v_discount_type = 'fixed' THEN
    IF v_discount_value > v_original_price THEN
      RAISE EXCEPTION USING ERRCODE = 'P2010',
        MESSAGE = 'Fixed discount cannot exceed the original rental price';
    END IF;
    v_discount_amount := v_discount_value;
    v_price := ROUND(v_original_price - v_discount_amount, 2);
  ELSIF v_discount_type = 'final' THEN
    IF v_discount_value > v_original_price THEN
      RAISE EXCEPTION USING ERRCODE = 'P2010',
        MESSAGE = 'Final rental price cannot exceed the original rental price';
    END IF;
    v_price := v_discount_value;
    v_discount_amount := ROUND(v_original_price - v_price, 2);
  ELSE
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Invalid discount type';
  END IF;

  v_advance := ROUND(v_add_gpay + v_add_cash, 2);
  IF v_advance > v_price THEN
    RAISE EXCEPTION USING ERRCODE = 'P2011',
      MESSAGE = 'Advance cannot be greater than total price';
  END IF;

  v_payment_date := COALESCE(p_payment_date, p_book_date, (v_operation_at AT TIME ZONE 'Asia/Kolkata')::DATE);
  IF v_add_gpay > 0 AND v_add_cash > 0 THEN
    v_payment_method := 'split';
  ELSIF v_add_gpay > 0 THEN
    v_payment_method := 'gpay';
  ELSIF v_add_cash > 0 THEN
    v_payment_method := 'cash';
  ELSE
    v_payment_method := 'gpay';
  END IF;

  v_payload := jsonb_build_object(
    'customer', v_customer,
    'mobile', v_mobile,
    'design', v_design,
    'book_date', p_book_date,
    'return_date', v_return_date,
    'original_price', v_original_price,
    'discount_type', v_discount_type,
    'discount_value', v_discount_value,
    'add_gpay', v_add_gpay,
    'add_cash', v_add_cash,
    'deposit', v_deposit,
    'deposit_method', v_deposit_method,
    'note', v_note,
    'payment_date', v_payment_date
  )::TEXT;

  -- Serialize retries of the same booking ID within this transaction.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('safe_create_booking:' || v_booking_id));

  SELECT i.payload_json, i.result_json
    INTO v_existing_payload, v_result
    FROM public.payment_idempotency AS i
   WHERE i.booking_id = v_booking_id
     AND i.key = p_idempotency_key;
  IF FOUND THEN
    IF v_existing_payload <> v_payload THEN
      RAISE EXCEPTION USING ERRCODE = 'P2013',
        MESSAGE = 'Idempotency key was already used with a different booking payload';
    END IF;
    RETURN v_result;
  END IF;

  IF EXISTS (SELECT 1 FROM public.bookings AS b WHERE b.id = v_booking_id) THEN
    RAISE EXCEPTION USING ERRCODE = 'P2013',
      MESSAGE = 'Booking ID already exists with a different idempotency key';
  END IF;

  IF v_advance > 0 THEN
    v_history_entry := jsonb_strip_nulls(jsonb_build_object(
      'transaction_id', p_idempotency_key,
      'amount', v_advance,
      'gpay', v_add_gpay,
      'cash', v_add_cash,
      'method', v_payment_method,
      'type', 'advance',
      'payment_type', 'advance',
      'operation_type', 'advance',
      'payment_date', v_payment_date,
      'at', v_operation_at,
      'by', v_staff
    ));
    v_payment_log := jsonb_build_array(v_history_entry);
  END IF;

  INSERT INTO public.bookings (
    id, customer, mobile, design, book_date, return_date,
    price, original_price, discount_type, discount_value, discount_amount,
    advance, gpay_paid, cash_paid, payment_method, payment_log,
    deposit, deposit_method, deposit_refunded, deposit_returned, deposit_returned_at,
    created_by, updated_by, note, returned, returned_at, actual_return_date,
    deleted_at, created_at, updated_at
  ) VALUES (
    v_booking_id, v_customer, v_mobile, v_design, p_book_date, v_return_date,
    v_price, v_original_price, v_discount_type, v_discount_value, v_discount_amount,
    v_advance, v_add_gpay, v_add_cash, v_payment_method, v_payment_log,
    v_deposit, v_deposit_method, 0, FALSE, NULL,
    v_staff, v_staff, v_note, FALSE, NULL, NULL,
    NULL, v_operation_at, v_operation_at
  );

  v_result := jsonb_strip_nulls(jsonb_build_object(
    'booking_id', v_booking_id,
    'price', v_price,
    'advance', v_advance,
    'remaining_balance', ROUND(v_price - v_advance, 2),
    'gpay_paid', v_add_gpay,
    'cash_paid', v_add_cash,
    'payment_method', v_payment_method,
    'transaction_id', CASE WHEN v_advance > 0 THEN p_idempotency_key ELSE NULL END,
    'payment_log_entry', v_history_entry
  ));

  INSERT INTO public.payment_idempotency
    (booking_id, key, operation_type, payload_json, result_json)
  VALUES (
    v_booking_id,
    p_idempotency_key,
    CASE WHEN v_advance > 0 THEN 'advance' ELSE 'booking' END,
    v_payload,
    v_result
  );

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.safe_create_booking(
  TEXT, TEXT, TEXT, TEXT, DATE, DATE, NUMERIC, TEXT, NUMERIC, NUMERIC, NUMERIC, NUMERIC, TEXT, TEXT, DATE, UUID, TEXT
) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_create_booking(
  TEXT, TEXT, TEXT, TEXT, DATE, DATE, NUMERIC, TEXT, NUMERIC, NUMERIC, NUMERIC, NUMERIC, TEXT, TEXT, DATE, UUID, TEXT
) TO anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.safe_mark_returned(
  p_booking_id TEXT,
  p_actual_return_date DATE,
  p_note TEXT,
  p_idempotency_key UUID,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = ''
AS $function$
DECLARE
  v_staff TEXT;
  v_return_date DATE;
  v_note TEXT;
  v_returned BOOLEAN;
  v_returned_at TIMESTAMPTZ;
  v_deposit NUMERIC;
  v_refunded NUMERIC;
  v_payment_log JSONB;
  v_existing_entry JSONB;
  v_history_entry JSONB;
  v_operation_type TEXT;
  v_operation_at TIMESTAMPTZ := NOW();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030',
      MESSAGE = 'A valid CRM PIN is required';
  END IF;

  v_staff := NULLIF(BTRIM(p_staff), '');
  IF v_staff IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031',
      MESSAGE = 'Staff name is required to mark an item returned';
  END IF;
  IF LENGTH(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031',
      MESSAGE = 'Staff name exceeds the allowed length';
  END IF;

  IF p_booking_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Booking and idempotency key are required';
  END IF;

  v_note := NULLIF(BTRIM(p_note), '');
  IF LENGTH(COALESCE(v_note, '')) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Return note exceeds the allowed length';
  END IF;
  v_return_date := COALESCE(p_actual_return_date, (v_operation_at AT TIME ZONE 'Asia/Kolkata')::DATE);

  SELECT COALESCE(b.returned, FALSE),
         b.returned_at,
         ROUND(COALESCE(b.deposit, 0), 2),
         ROUND(COALESCE(b.deposit_refunded, 0), 2),
         COALESCE(b.payment_log, '[]'::JSONB)
    INTO v_returned, v_returned_at, v_deposit, v_refunded, v_payment_log
    FROM public.bookings AS b
   WHERE b.id = p_booking_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015',
      MESSAGE = 'Booking was not found or is not accessible';
  END IF;

  SELECT elem
    INTO v_existing_entry
    FROM jsonb_array_elements(v_payment_log) AS elem
   WHERE elem->>'type' = 'item_returned'
     AND elem->>'transaction_id' = p_idempotency_key::TEXT
   LIMIT 1;
  IF FOUND THEN
    RETURN jsonb_build_object(
      'booking_id', p_booking_id,
      'returned', TRUE,
      'actual_return_date', COALESCE(v_existing_entry->>'return_date', v_return_date::TEXT),
      'returned_at', COALESCE(v_returned_at, v_operation_at),
      'deposit_refunded', v_refunded,
      'payment_log_entry', v_existing_entry
    );
  END IF;

  IF v_returned THEN
    RAISE EXCEPTION USING ERRCODE = 'P2041',
      MESSAGE = 'Booking is already marked returned';
  END IF;

  v_operation_type := CASE
    WHEN v_deposit > v_refunded THEN 'return_without_refund'
    ELSE 'item_returned'
  END;
  v_history_entry := jsonb_strip_nulls(jsonb_build_object(
    'transaction_id', p_idempotency_key,
    'type', 'item_returned',
    'operation_type', v_operation_type,
    'return_date', v_return_date,
    'note', v_note,
    'at', v_operation_at,
    'by', v_staff
  ));

  -- Intentionally does NOT modify deposit_refunded, deposit_returned, or deposit_returned_at.
  UPDATE public.bookings AS b
     SET returned = TRUE,
         returned_at = COALESCE(b.returned_at, v_operation_at),
         actual_return_date = v_return_date,
         payment_log = v_payment_log || jsonb_build_array(v_history_entry),
         updated_by = v_staff,
         updated_at = v_operation_at
   WHERE b.id = p_booking_id;

  RETURN jsonb_build_object(
    'booking_id', p_booking_id,
    'returned', TRUE,
    'actual_return_date', v_return_date,
    'returned_at', COALESCE(v_returned_at, v_operation_at),
    'deposit_refunded', v_refunded,
    'payment_log_entry', v_history_entry
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.safe_mark_returned(TEXT, DATE, TEXT, UUID, TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_mark_returned(TEXT, DATE, TEXT, UUID, TEXT)
  TO anon, authenticated, service_role;

COMMIT;
