-- House of Aarvi CRM — M2a: RPC-Only Write Preparation, Trashed-Booking Guards,
-- M3 Durable Cleanup Queue, Admin Audit Log Viewer, App Settings & Hardening
--
-- DEPLOY SAFETY:
--   100% BACKWARD-COMPATIBLE with the currently live M0 index.html on GitHub Pages.
--   Does NOT revoke direct INSERT/UPDATE yet (that occurs strictly in M2b
--   20261223021000_m2b_revoke_direct_writes.sql AFTER the updated index.html is live).
--
-- What this forward migration implements:
--   1. Integrity CHECK constraints (verified 0 violating rows in prod before creation):
--      - public.bookings: bookings_paid_split_chk (gpay_paid + cash_paid = advance)
--      - public.bookings: tightened bookings_discount_calculation_chk (none + orig=0 => price=0)
--      - public.expenses: idempotency_key UUID UNIQUE, title <= 120, note <= 250, category <= 80
--   2. Triggers for updated_at & created_by/created_at immutability on bookings, expenses,
--      design_numbers, and reminders.
--   3. Converts safe_create_booking, safe_collect, safe_refund (9-arg), and safe_mark_returned
--      to SECURITY DEFINER (SET search_path = '', PIN check first) so M2b can revoke direct table
--      write grants safely. Adds deleted_at IS NULL guard (ERRCODE P2053) to safe_collect,
--      safe_refund, safe_adjust_refund, and safe_mark_returned, and updates bookings.updated_by
--      on safe_refund & safe_adjust_refund.
--   4. Adds new narrowly scoped SECURITY DEFINER RPCs:
--      - public.safe_update_booking(...)
--      - public.safe_create_expense(...)
--      - public.safe_update_expense(...)
--      - public.safe_update_design(..., p_expected_updated_at DEFAULT NULL)
--      - updates safe_trash_design / safe_restore_design to set updated_by & updated_at
--   5. Adds M3 durable Storage cleanup queue + Admin-gated deletion audit log viewer:
--      - private.pending_storage_cleanups + safe_enqueue/resolve/list_pending_storage_cleanups
--      - public.safe_list_deletion_audit_log (CRM PIN + Admin PIN gated)
--   6. Adds public.app_settings (CRM-PIN-gated SELECT, Admin-PIN-gated safe_save_app_setting)
--      seeded idempotently with non-secret boutique defaults.
--   7. Defense-in-depth: enables RLS on private.app_config, revokes TRUNCATE/REFERENCES/TRIGGER,
--      revokes PUBLIC execute on has_valid_crm_pin/verify_crm_pin, retargets design_numbers
--      SELECT policy to {anon, authenticated}.
--
-- Does NOT modify Staff PIN, Admin PIN, private.app_config rows, or any existing records.

BEGIN;

DO $$
BEGIN
  IF pg_catalog.to_regclass('public.bookings') IS NULL
     OR pg_catalog.to_regclass('public.expenses') IS NULL
     OR pg_catalog.to_regclass('public.design_numbers') IS NULL
     OR pg_catalog.to_regclass('public.reminders') IS NULL
     OR pg_catalog.to_regclass('public.payment_idempotency') IS NULL
     OR pg_catalog.to_regclass('public.refund_idempotency') IS NULL
     OR pg_catalog.to_regclass('private.refund_adjustment_idempotency') IS NULL
     OR pg_catalog.to_regclass('private.deletion_audit_log') IS NULL
     OR pg_catalog.to_regclass('private.app_config') IS NULL
     OR pg_catalog.to_regprocedure('private.has_valid_crm_pin()') IS NULL
     OR pg_catalog.to_regprocedure('private.has_valid_admin_pin()') IS NULL THEN
    RAISE EXCEPTION 'M2a preflight failed: required base tables or PIN helpers are missing';
  END IF;
END;
$$;

-- ============================================================================
-- 1. Schema & Integrity CHECK Hardening
-- ============================================================================

ALTER TABLE public.expenses
  ADD COLUMN IF NOT EXISTS idempotency_key UUID NULL;

CREATE UNIQUE INDEX IF NOT EXISTS expenses_idempotency_key_idx
  ON public.expenses (idempotency_key)
  WHERE idempotency_key IS NOT NULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
     WHERE conrelid = 'public.bookings'::regclass
       AND conname = 'bookings_paid_split_chk'
  ) THEN
    ALTER TABLE public.bookings
      ADD CONSTRAINT bookings_paid_split_chk
      CHECK (pg_catalog.round(COALESCE(gpay_paid, 0) + COALESCE(cash_paid, 0), 2) = pg_catalog.round(COALESCE(advance, 0), 2))
      NOT VALID;
    ALTER TABLE public.bookings
      VALIDATE CONSTRAINT bookings_paid_split_chk;
  END IF;

  -- Tighten discount_type='none' AND original_price=0 so price cannot diverge from 0.
  ALTER TABLE public.bookings DROP CONSTRAINT IF EXISTS bookings_discount_calculation_chk;
  ALTER TABLE public.bookings
    ADD CONSTRAINT bookings_discount_calculation_chk
    CHECK (
      (
        discount_type = 'none'
        AND discount_value = 0
        AND discount_amount = 0
        AND pg_catalog.round(price, 2) = pg_catalog.round(original_price, 2)
      )
      OR (
        discount_type = 'percentage'
        AND discount_value <= 100
        AND pg_catalog.round(discount_amount, 2) = pg_catalog.round(original_price * discount_value / 100, 2)
        AND pg_catalog.round(price, 2) = pg_catalog.round(original_price - discount_amount, 2)
      )
      OR (
        discount_type = 'fixed'
        AND discount_value <= original_price
        AND pg_catalog.round(discount_amount, 2) = pg_catalog.round(discount_value, 2)
        AND pg_catalog.round(price, 2) = pg_catalog.round(original_price - discount_amount, 2)
      )
      OR (
        discount_type = 'final'
        AND discount_value <= original_price
        AND pg_catalog.round(price, 2) = pg_catalog.round(discount_value, 2)
        AND pg_catalog.round(discount_amount, 2) = pg_catalog.round(original_price - price, 2)
      )
    )
    NOT VALID;
  ALTER TABLE public.bookings
    VALIDATE CONSTRAINT bookings_discount_calculation_chk;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
     WHERE conrelid = 'public.expenses'::regclass
       AND conname = 'expenses_title_len_check'
  ) THEN
    ALTER TABLE public.expenses
      ADD CONSTRAINT expenses_title_len_check
      CHECK (pg_catalog.char_length(title) <= 120)
      NOT VALID;
    ALTER TABLE public.expenses VALIDATE CONSTRAINT expenses_title_len_check;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
     WHERE conrelid = 'public.expenses'::regclass
       AND conname = 'expenses_note_len_check'
  ) THEN
    ALTER TABLE public.expenses
      ADD CONSTRAINT expenses_note_len_check
      CHECK (pg_catalog.char_length(note) <= 250)
      NOT VALID;
    ALTER TABLE public.expenses VALIDATE CONSTRAINT expenses_note_len_check;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_constraint
     WHERE conrelid = 'public.expenses'::regclass
       AND conname = 'expenses_category_len_check'
  ) THEN
    ALTER TABLE public.expenses
      ADD CONSTRAINT expenses_category_len_check
      CHECK (pg_catalog.char_length(pg_catalog.btrim(category)) BETWEEN 1 AND 80)
      NOT VALID;
    ALTER TABLE public.expenses VALIDATE CONSTRAINT expenses_category_len_check;
  END IF;
END;
$$;

-- ============================================================================
-- 2. Triggers: updated_at & created_by/created_at immutability
-- ============================================================================

CREATE OR REPLACE FUNCTION private.guard_booking_writes()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
DECLARE
  v_old_len INTEGER;
  v_new_len INTEGER;
  v_idx INTEGER;
BEGIN
  NEW.updated_at := pg_catalog.now();

  IF TG_OP = 'UPDATE' THEN
    NEW.created_at := OLD.created_at;
    IF COALESCE(pg_catalog.btrim(OLD.created_by), '') <> '' THEN
      NEW.created_by := OLD.created_by;
    END IF;

    IF OLD.payment_log IS NOT NULL AND pg_catalog.jsonb_typeof(OLD.payment_log) = 'array' THEN
      v_old_len := pg_catalog.jsonb_array_length(OLD.payment_log);
      IF v_old_len > 0 THEN
        IF NEW.payment_log IS NULL OR pg_catalog.jsonb_typeof(NEW.payment_log) <> 'array' THEN
          RAISE EXCEPTION USING ERRCODE = 'P2040',
            MESSAGE = 'Payment and refund history is append-only and cannot be erased or modified';
        END IF;
        v_new_len := pg_catalog.jsonb_array_length(NEW.payment_log);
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
         AND pg_catalog.lower(b.design) = pg_catalog.lower(NEW.design)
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

CREATE OR REPLACE FUNCTION public.touch_expense_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = ''
AS $body$
BEGIN
  NEW.updated_at := pg_catalog.now();
  IF TG_OP = 'UPDATE' THEN
    NEW.created_at := OLD.created_at;
    IF COALESCE(pg_catalog.btrim(OLD.created_by), '') <> '' THEN
      NEW.created_by := OLD.created_by;
    END IF;
  END IF;
  RETURN NEW;
END;
$body$;

REVOKE ALL ON FUNCTION public.touch_expense_updated_at() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION private.touch_row_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $body$
BEGIN
  NEW.updated_at := pg_catalog.now();
  IF TG_OP = 'UPDATE' THEN
    NEW.created_at := OLD.created_at;
    IF COALESCE(pg_catalog.btrim(OLD.created_by), '') <> '' THEN
      NEW.created_by := OLD.created_by;
    END IF;
  END IF;
  RETURN NEW;
END;
$body$;

REVOKE ALL ON FUNCTION private.touch_row_updated_at() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_design_numbers_updated_at ON public.design_numbers;
CREATE TRIGGER trg_design_numbers_updated_at
  BEFORE UPDATE ON public.design_numbers
  FOR EACH ROW
  EXECUTE FUNCTION private.touch_row_updated_at();

DROP TRIGGER IF EXISTS trg_reminders_updated_at ON public.reminders;
CREATE TRIGGER trg_reminders_updated_at
  BEFORE UPDATE ON public.reminders
  FOR EACH ROW
  EXECUTE FUNCTION private.touch_row_updated_at();

-- ============================================================================
-- 3. Hardened Booking/Financial/Return RPCs (SECURITY DEFINER + deleted_at guard + updated_by)
-- ============================================================================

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
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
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
  v_operation_at TIMESTAMPTZ := pg_catalog.now();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;

  v_staff := NULLIF(pg_catalog.btrim(p_staff), '');
  IF v_staff IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for every booking';
  END IF;
  IF pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name exceeds the allowed length';
  END IF;

  v_booking_id := NULLIF(pg_catalog.btrim(p_booking_id), '');
  v_customer := NULLIF(pg_catalog.btrim(p_customer), '');
  v_mobile := COALESCE(pg_catalog.btrim(p_mobile), '');
  v_design := NULLIF(pg_catalog.btrim(p_design), '');
  v_return_date := COALESCE(p_return_date, p_book_date);
  v_deposit_method := COALESCE(NULLIF(pg_catalog.lower(pg_catalog.btrim(p_deposit_method)), ''), 'cash');
  v_note := COALESCE(pg_catalog.btrim(p_note), '');
  v_discount_type := COALESCE(NULLIF(pg_catalog.lower(pg_catalog.btrim(p_discount_type)), ''), 'none');

  IF v_booking_id IS NULL OR v_customer IS NULL OR v_design IS NULL
     OR p_book_date IS NULL OR p_idempotency_key IS NULL
     OR p_original_price IS NULL OR p_add_gpay IS NULL OR p_add_cash IS NULL
     OR p_deposit IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Booking details, idempotency key, price, deposit, and payment amounts are required';
  END IF;
  IF v_return_date < p_book_date THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Return date cannot be before booking date';
  END IF;
  IF v_deposit_method NOT IN ('cash', 'gpay') THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Deposit method must be cash or gpay';
  END IF;

  v_original_price := pg_catalog.round(p_original_price, 2);
  v_discount_value := pg_catalog.round(COALESCE(p_discount_value, 0), 2);
  v_add_gpay := pg_catalog.round(p_add_gpay, 2);
  v_add_cash := pg_catalog.round(p_add_cash, 2);
  v_deposit := pg_catalog.round(p_deposit, 2);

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
      RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Percentage discount cannot exceed 100%';
    END IF;
    v_discount_amount := pg_catalog.round(v_original_price * v_discount_value / 100, 2);
    v_price := pg_catalog.round(v_original_price - v_discount_amount, 2);
  ELSIF v_discount_type = 'fixed' THEN
    IF v_discount_value > v_original_price THEN
      RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Fixed discount cannot exceed the original rental price';
    END IF;
    v_discount_amount := v_discount_value;
    v_price := pg_catalog.round(v_original_price - v_discount_amount, 2);
  ELSIF v_discount_type = 'final' THEN
    IF v_discount_value > v_original_price THEN
      RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Final rental price cannot exceed the original rental price';
    END IF;
    v_price := v_discount_value;
    v_discount_amount := pg_catalog.round(v_original_price - v_price, 2);
  ELSE
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Invalid discount type';
  END IF;

  v_advance := pg_catalog.round(v_add_gpay + v_add_cash, 2);
  IF v_advance > v_price THEN
    RAISE EXCEPTION USING ERRCODE = 'P2011', MESSAGE = 'Advance cannot be greater than total price';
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

  v_payload := pg_catalog.jsonb_build_object(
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
    v_history_entry := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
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
    v_payment_log := pg_catalog.jsonb_build_array(v_history_entry);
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

  v_result := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
    'booking_id', v_booking_id,
    'price', v_price,
    'advance', v_advance,
    'remaining_balance', pg_catalog.round(v_price - v_advance, 2),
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

CREATE OR REPLACE FUNCTION public.safe_update_booking(
  p_booking_id TEXT,
  p_customer TEXT,
  p_mobile TEXT,
  p_design TEXT,
  p_book_date DATE,
  p_return_date DATE,
  p_original_price NUMERIC,
  p_discount_type TEXT,
  p_discount_value NUMERIC,
  p_deposit NUMERIC,
  p_deposit_method TEXT,
  p_note TEXT,
  p_expected_updated_at TIMESTAMPTZ,
  p_expected_advance NUMERIC,
  p_expected_gpay_paid NUMERIC,
  p_expected_cash_paid NUMERIC,
  p_expected_deposit_refunded NUMERIC,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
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
  v_deposit NUMERIC;
  v_deposit_method TEXT;
  v_note TEXT;
  v_row public.bookings%ROWTYPE;
  v_updated public.bookings%ROWTYPE;
  v_now TIMESTAMPTZ := pg_catalog.now();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;

  v_staff := NULLIF(pg_catalog.btrim(p_staff), '');
  IF v_staff IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for every booking update';
  END IF;
  IF pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name exceeds the allowed length';
  END IF;

  v_booking_id := NULLIF(pg_catalog.btrim(p_booking_id), '');
  v_customer := NULLIF(pg_catalog.btrim(p_customer), '');
  v_mobile := COALESCE(pg_catalog.btrim(p_mobile), '');
  v_design := NULLIF(pg_catalog.btrim(p_design), '');
  v_return_date := COALESCE(p_return_date, p_book_date);
  v_deposit_method := COALESCE(NULLIF(pg_catalog.lower(pg_catalog.btrim(p_deposit_method)), ''), 'cash');
  v_note := COALESCE(pg_catalog.btrim(p_note), '');
  v_discount_type := COALESCE(NULLIF(pg_catalog.lower(pg_catalog.btrim(p_discount_type)), ''), 'none');

  IF v_booking_id IS NULL OR v_customer IS NULL OR v_design IS NULL
     OR p_book_date IS NULL OR p_original_price IS NULL OR p_deposit IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Booking details, price, and deposit are required';
  END IF;
  IF v_return_date < p_book_date THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Return date cannot be before booking date';
  END IF;
  IF v_deposit_method NOT IN ('cash', 'gpay') THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Deposit method must be cash or gpay';
  END IF;

  v_original_price := pg_catalog.round(p_original_price, 2);
  v_discount_value := pg_catalog.round(COALESCE(p_discount_value, 0), 2);
  v_deposit := pg_catalog.round(p_deposit, 2);
  IF v_original_price < 0 OR v_discount_value < 0 OR v_deposit < 0 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Price, discount, and deposit cannot be negative';
  END IF;

  IF v_discount_type = 'none' THEN
    v_discount_value := 0;
    v_discount_amount := 0;
    v_price := v_original_price;
  ELSIF v_discount_type = 'percentage' THEN
    IF v_discount_value > 100 THEN
      RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Percentage discount cannot exceed 100%';
    END IF;
    v_discount_amount := pg_catalog.round(v_original_price * v_discount_value / 100, 2);
    v_price := pg_catalog.round(v_original_price - v_discount_amount, 2);
  ELSIF v_discount_type = 'fixed' THEN
    IF v_discount_value > v_original_price THEN
      RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Fixed discount cannot exceed the original rental price';
    END IF;
    v_discount_amount := v_discount_value;
    v_price := pg_catalog.round(v_original_price - v_discount_amount, 2);
  ELSIF v_discount_type = 'final' THEN
    IF v_discount_value > v_original_price THEN
      RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Final rental price cannot exceed the original rental price';
    END IF;
    v_price := v_discount_value;
    v_discount_amount := pg_catalog.round(v_original_price - v_price, 2);
  ELSE
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Invalid discount type';
  END IF;

  SELECT * INTO v_row
    FROM public.bookings AS b
   WHERE b.id = v_booking_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Booking was not found or is not accessible';
  END IF;
  IF v_row.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053', MESSAGE = 'Restore this booking from Trash before editing it';
  END IF;

  IF p_expected_updated_at IS NOT NULL AND v_row.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION USING ERRCODE = 'P2076', MESSAGE = 'This booking changed while saving. Refresh and review your edits.';
  END IF;
  IF (p_expected_advance IS NOT NULL AND pg_catalog.round(COALESCE(v_row.advance, 0), 2) <> pg_catalog.round(p_expected_advance, 2))
     OR (p_expected_gpay_paid IS NOT NULL AND pg_catalog.round(COALESCE(v_row.gpay_paid, 0), 2) <> pg_catalog.round(p_expected_gpay_paid, 2))
     OR (p_expected_cash_paid IS NOT NULL AND pg_catalog.round(COALESCE(v_row.cash_paid, 0), 2) <> pg_catalog.round(p_expected_cash_paid, 2))
     OR (p_expected_deposit_refunded IS NOT NULL AND pg_catalog.round(COALESCE(v_row.deposit_refunded, 0), 2) <> pg_catalog.round(p_expected_deposit_refunded, 2)) THEN
    RAISE EXCEPTION USING ERRCODE = 'P2076', MESSAGE = 'This booking payment totals changed in another session. Refresh and review your edits.';
  END IF;

  IF pg_catalog.round(COALESCE(v_row.advance, 0), 2) > v_price THEN
    RAISE EXCEPTION USING ERRCODE = 'P2011', MESSAGE = 'Total price cannot be lower than payments already received';
  END IF;
  IF v_deposit < pg_catalog.round(COALESCE(v_row.deposit_refunded, 0), 2) THEN
    RAISE EXCEPTION USING ERRCODE = 'P2012', MESSAGE = 'Security deposit cannot be lower than the amount already refunded';
  END IF;

  -- Never modifies advance, gpay_paid, cash_paid, payment_method, payment_log,
  -- deposit_refunded, returned, returned_at, actual_return_date, created_by, or created_at.
  -- Recomputes deposit_returned atomically if deposit was raised or reduced.
  UPDATE public.bookings AS b
     SET customer = v_customer,
         mobile = v_mobile,
         design = v_design,
         book_date = p_book_date,
         return_date = v_return_date,
         price = v_price,
         original_price = v_original_price,
         discount_type = v_discount_type,
         discount_value = v_discount_value,
         discount_amount = v_discount_amount,
         deposit = v_deposit,
         deposit_method = v_deposit_method,
         deposit_returned = (v_deposit > 0 AND COALESCE(v_row.deposit_refunded, 0) >= v_deposit),
         deposit_returned_at = CASE
           WHEN v_deposit > 0 AND COALESCE(v_row.deposit_refunded, 0) >= v_deposit
             THEN COALESCE(v_row.deposit_returned_at, v_now)
           ELSE NULL
         END,
         note = v_note,
         updated_by = v_staff,
         updated_at = v_now
   WHERE b.id = v_booking_id
   RETURNING * INTO v_updated;

  RETURN pg_catalog.jsonb_build_object(
    'booking_id', v_updated.id,
    'price', v_updated.price,
    'deposit', v_updated.deposit,
    'deposit_returned', v_updated.deposit_returned,
    'updated_at', v_updated.updated_at,
    'updated_by', v_updated.updated_by
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.safe_collect(
  p_booking_id TEXT,
  p_add_gpay NUMERIC,
  p_add_cash NUMERIC,
  p_idempotency_key UUID,
  p_staff TEXT,
  p_payment_date DATE DEFAULT NULL
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_price NUMERIC;
  v_balance NUMERIC;
  v_gpay NUMERIC;
  v_cash NUMERIC;
  v_deleted_at TIMESTAMPTZ;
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
  v_operation_at TIMESTAMPTZ := pg_catalog.now();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;

  v_staff := NULLIF(pg_catalog.btrim(p_staff), '');
  IF v_staff IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for every payment';
  END IF;
  IF pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name exceeds the allowed length';
  END IF;

  IF p_booking_id IS NULL OR p_idempotency_key IS NULL
     OR p_add_gpay IS NULL OR p_add_cash IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Booking, idempotency key, and payment amounts are required';
  END IF;

  v_add_gpay := pg_catalog.round(p_add_gpay, 2);
  v_add_cash := pg_catalog.round(p_add_cash, 2);
  IF v_add_gpay < 0 OR v_add_cash < 0
     OR pg_catalog.round(v_add_gpay + v_add_cash, 2) <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Payment amounts must be non-negative and total more than zero';
  END IF;

  v_payment_date := COALESCE(p_payment_date, (v_operation_at AT TIME ZONE 'Asia/Kolkata')::DATE);
  v_payload := pg_catalog.jsonb_build_object(
    'add_gpay', v_add_gpay,
    'add_cash', v_add_cash,
    'payment_date', v_payment_date
  )::TEXT;

  SELECT pg_catalog.round(COALESCE(b.price, 0), 2),
         pg_catalog.round(COALESCE(b.advance, 0), 2),
         pg_catalog.round(COALESCE(b.gpay_paid, 0), 2),
         pg_catalog.round(COALESCE(b.cash_paid, 0), 2),
         b.deleted_at
    INTO v_price, v_balance, v_gpay, v_cash, v_deleted_at
    FROM public.bookings AS b
   WHERE b.id = p_booking_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Booking was not found or is not accessible';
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

  IF v_deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053',
      MESSAGE = 'Restore this booking from Trash before collecting a payment';
  END IF;

  v_new_gpay := pg_catalog.round(v_gpay + v_add_gpay, 2);
  v_new_cash := pg_catalog.round(v_cash + v_add_cash, 2);
  v_new_balance := pg_catalog.round(v_balance + v_add_gpay + v_add_cash, 2);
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

  v_history_entry := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
    'transaction_id', p_idempotency_key,
    'amount', pg_catalog.round(v_add_gpay + v_add_cash, 2),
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
  v_result := pg_catalog.jsonb_build_object(
    'booking_id', p_booking_id,
    'transaction_id', p_idempotency_key,
    'payment_date', v_payment_date,
    'advance', v_new_balance,
    'remaining_balance', pg_catalog.round(v_price - v_new_balance, 2),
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
         payment_log = COALESCE(b.payment_log, '[]'::JSONB) || pg_catalog.jsonb_build_array(v_history_entry),
         updated_by = v_staff,
         updated_at = v_operation_at
   WHERE b.id = p_booking_id;

  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.safe_refund(
  p_booking_id TEXT,
  p_refund_gpay NUMERIC,
  p_refund_cash NUMERIC,
  p_idempotency_key UUID,
  p_staff TEXT,
  p_refund_date DATE,
  p_paid_to TEXT,
  p_transaction_id TEXT,
  p_note TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_deposit NUMERIC;
  v_refunded NUMERIC;
  v_deleted_at TIMESTAMPTZ;
  v_refund_gpay NUMERIC;
  v_refund_cash NUMERIC;
  v_new_refunded NUMERIC;
  v_entry_method TEXT;
  v_paid_to TEXT;
  v_transaction_id TEXT;
  v_note TEXT;
  v_staff TEXT;
  v_payload TEXT;
  v_existing_payload TEXT;
  v_result JSONB;
  v_history_entry JSONB;
  v_operation_at TIMESTAMPTZ := pg_catalog.now();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;

  v_staff := NULLIF(pg_catalog.btrim(p_staff), '');
  IF v_staff IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for every refund';
  END IF;
  IF pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name exceeds the allowed length';
  END IF;

  IF p_booking_id IS NULL OR p_idempotency_key IS NULL
     OR p_refund_gpay IS NULL OR p_refund_cash IS NULL
     OR p_refund_date IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Booking, idempotency key, refund amounts, and refund date are required';
  END IF;

  v_paid_to := NULLIF(pg_catalog.btrim(p_paid_to), '');
  v_transaction_id := NULLIF(pg_catalog.btrim(p_transaction_id), '');
  v_note := NULLIF(pg_catalog.btrim(p_note), '');
  IF v_paid_to IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Refund recipient name is required';
  END IF;
  IF pg_catalog.length(v_paid_to) > 120
     OR pg_catalog.length(COALESCE(v_transaction_id, '')) > 120
     OR pg_catalog.length(COALESCE(v_note, '')) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Refund details exceed the allowed length';
  END IF;

  v_refund_gpay := pg_catalog.round(p_refund_gpay, 2);
  v_refund_cash := pg_catalog.round(p_refund_cash, 2);
  IF v_refund_gpay < 0 OR v_refund_cash < 0
     OR (v_refund_gpay > 0 AND v_refund_cash > 0)
     OR pg_catalog.round(v_refund_gpay + v_refund_cash, 2) <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Refund must use exactly one positive payment method';
  END IF;

  IF v_refund_gpay > 0 THEN
    v_entry_method := 'gpay';
  ELSE
    v_entry_method := 'cash';
  END IF;
  IF v_transaction_id IS NOT NULL AND v_entry_method <> 'gpay' THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'GPay transaction ID is only valid for a GPay refund';
  END IF;

  v_payload := pg_catalog.jsonb_build_object(
    'refund_gpay', v_refund_gpay,
    'refund_cash', v_refund_cash,
    'refund_method', v_entry_method,
    'refund_date', p_refund_date,
    'paid_to', v_paid_to,
    'transaction_id', v_transaction_id,
    'note', v_note
  )::TEXT;

  SELECT pg_catalog.round(COALESCE(b.deposit, 0), 2),
         pg_catalog.round(COALESCE(b.deposit_refunded, 0), 2),
         b.deleted_at
    INTO v_deposit, v_refunded, v_deleted_at
    FROM public.bookings AS b
   WHERE b.id = p_booking_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Booking was not found or is not accessible';
  END IF;

  SELECT i.payload_json, i.result_json
    INTO v_existing_payload, v_result
    FROM public.refund_idempotency AS i
   WHERE i.booking_id = p_booking_id
     AND i.key = p_idempotency_key;
  IF FOUND THEN
    IF v_existing_payload = '__legacy_unverifiable__' THEN
      RAISE EXCEPTION USING ERRCODE = 'P2014',
        MESSAGE = 'This legacy refund key has no saved payload; it cannot be retried safely';
    END IF;
    IF v_existing_payload <> v_payload THEN
      RAISE EXCEPTION USING ERRCODE = 'P2013',
        MESSAGE = 'Idempotency key was already used with a different refund payload';
    END IF;
    RETURN v_result;
  END IF;

  IF v_deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053',
      MESSAGE = 'Restore this booking from Trash before recording a refund';
  END IF;

  v_new_refunded := pg_catalog.round(v_refunded + v_refund_gpay + v_refund_cash, 2);
  IF v_new_refunded > v_deposit THEN
    RAISE EXCEPTION USING ERRCODE = 'P2012',
      MESSAGE = 'Cumulative refund exceeds the remaining refundable deposit';
  END IF;

  v_history_entry := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
    'amount', pg_catalog.round(v_refund_gpay + v_refund_cash, 2),
    'gpay', v_refund_gpay,
    'cash', v_refund_cash,
    'method', v_entry_method,
    'type', 'refund',
    'operation_type', 'refund',
    'refund_id', p_idempotency_key,
    'at', v_operation_at,
    'refund_date', p_refund_date,
    'paid_to', v_paid_to,
    'transaction_id', v_transaction_id,
    'note', v_note,
    'by', v_staff
  ));
  v_result := pg_catalog.jsonb_build_object(
    'booking_id', p_booking_id,
    'deposit_refunded', v_new_refunded,
    'deposit_returned', v_new_refunded >= v_deposit,
    'payment_log_entry', v_history_entry
  );

  INSERT INTO public.refund_idempotency
    (booking_id, key, operation_type, payload_json, result_json)
  VALUES
    (p_booking_id, p_idempotency_key, 'refund', v_payload, v_result);

  UPDATE public.bookings AS b
     SET deposit_refunded = v_new_refunded,
         deposit_returned = (v_new_refunded >= v_deposit),
         deposit_returned_at = CASE
           WHEN v_new_refunded >= v_deposit
             THEN COALESCE(b.deposit_returned_at, v_operation_at)
           ELSE NULL
         END,
         payment_log = COALESCE(b.payment_log, '[]'::JSONB) || pg_catalog.jsonb_build_array(v_history_entry),
         updated_by = v_staff,
         updated_at = v_operation_at
   WHERE b.id = p_booking_id;

  RETURN v_result;
END;
$function$;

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
  v_deleted_at TIMESTAMPTZ;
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
  v_operation_at TIMESTAMPTZ := pg_catalog.now();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;

  v_staff := NULLIF(pg_catalog.btrim(p_staff), '');
  IF v_staff IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for every refund adjustment';
  END IF;
  IF pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name exceeds the allowed length';
  END IF;

  v_action_type := NULLIF(pg_catalog.btrim(p_action_type), '');
  v_reason := NULLIF(pg_catalog.btrim(p_reason), '');
  v_recovery_method := NULLIF(pg_catalog.lower(pg_catalog.btrim(p_recovery_method)), '');
  v_recovery_reference := NULLIF(pg_catalog.btrim(p_recovery_reference), '');
  v_recovery_date := p_recovery_date;

  IF p_booking_id IS NULL OR p_refund_log_index IS NULL
     OR p_refund_log_index <= 0 OR p_idempotency_key IS NULL
     OR p_amount IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2032',
      MESSAGE = 'Booking, refund entry, amount, and idempotency key are required';
  END IF;
  v_amount := pg_catalog.round(p_amount, 2);
  IF v_action_type IS NULL OR v_action_type NOT IN ('unpaid_reversal', 'recovery') THEN
    RAISE EXCEPTION USING ERRCODE = 'P2033',
      MESSAGE = 'Select an unpaid reversal or an actual recovery';
  END IF;
  IF v_amount <= 0 OR v_reason IS NULL OR pg_catalog.length(v_reason) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2034',
      MESSAGE = 'Enter a positive amount and a reason of at most 500 characters';
  END IF;
  IF pg_catalog.length(COALESCE(v_recovery_reference, '')) > 120 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2034', MESSAGE = 'Recovery reference exceeds the allowed length';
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

  v_payload := pg_catalog.jsonb_build_object(
    'refund_log_index', p_refund_log_index,
    'action_type', v_action_type,
    'amount', v_amount,
    'reason', v_reason,
    'recovery_date', v_recovery_date,
    'recovery_method', v_recovery_method,
    'recovery_reference', v_recovery_reference
  )::TEXT;

  SELECT pg_catalog.round(COALESCE(b.deposit, 0), 2),
         pg_catalog.round(COALESCE(b.deposit_refunded, 0), 2),
         COALESCE(b.payment_log, '[]'::JSONB),
         b.deleted_at
    INTO v_deposit, v_refunded, v_payment_log, v_deleted_at
    FROM public.bookings AS b
   WHERE b.id = p_booking_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2032', MESSAGE = 'Booking was not found or is not accessible';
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

  IF v_deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053',
      MESSAGE = 'Restore this booking from Trash before adjusting a refund';
  END IF;

  IF pg_catalog.jsonb_typeof(v_payment_log) <> 'array' THEN
    RAISE EXCEPTION USING ERRCODE = 'P2032', MESSAGE = 'Booking refund history is not a valid array';
  END IF;
  SELECT entry.value
    INTO v_refund_entry
    FROM pg_catalog.jsonb_array_elements(v_payment_log) WITH ORDINALITY AS entry(value, position)
   WHERE entry.position = p_refund_log_index;
  IF NOT FOUND OR v_refund_entry->>'type' <> 'refund' THEN
    RAISE EXCEPTION USING ERRCODE = 'P2032', MESSAGE = 'The selected refund entry is no longer available';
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

  v_refund_amount := pg_catalog.round(
    COALESCE(
      NULLIF(v_refund_entry->>'amount', '')::NUMERIC,
      COALESCE(NULLIF(v_refund_entry->>'gpay', '')::NUMERIC, 0)
        + COALESCE(NULLIF(v_refund_entry->>'cash', '')::NUMERIC, 0)
    ),
    2
  );
  IF v_refund_amount <= 0 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2032', MESSAGE = 'The selected refund has no valid positive amount';
  END IF;

  SELECT pg_catalog.round(COALESCE(SUM(i.amount), 0), 2)
    INTO v_adjusted_amount
    FROM private.refund_adjustment_idempotency AS i
   WHERE i.booking_id = p_booking_id
     AND i.refund_log_index = p_refund_log_index;
  v_remaining_amount := pg_catalog.round(v_refund_amount - v_adjusted_amount, 2);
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

  v_new_refunded := pg_catalog.round(v_refunded - v_amount, 2);
  v_history_entry := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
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
  v_result := pg_catalog.jsonb_build_object(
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
         payment_log = v_payment_log || pg_catalog.jsonb_build_array(v_history_entry),
         updated_by = v_staff,
         updated_at = v_operation_at
   WHERE b.id = p_booking_id;

  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.safe_mark_returned(
  p_booking_id TEXT,
  p_actual_return_date DATE,
  p_note TEXT,
  p_idempotency_key UUID,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_staff TEXT;
  v_return_date DATE;
  v_note TEXT;
  v_returned BOOLEAN;
  v_returned_at TIMESTAMPTZ;
  v_deleted_at TIMESTAMPTZ;
  v_deposit NUMERIC;
  v_refunded NUMERIC;
  v_payment_log JSONB;
  v_existing_entry JSONB;
  v_history_entry JSONB;
  v_operation_type TEXT;
  v_operation_at TIMESTAMPTZ := pg_catalog.now();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;

  v_staff := NULLIF(pg_catalog.btrim(p_staff), '');
  IF v_staff IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required to mark an item returned';
  END IF;
  IF pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name exceeds the allowed length';
  END IF;

  IF p_booking_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Booking and idempotency key are required';
  END IF;

  v_note := NULLIF(pg_catalog.btrim(p_note), '');
  IF pg_catalog.length(COALESCE(v_note, '')) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Return note exceeds the allowed length';
  END IF;
  v_return_date := COALESCE(p_actual_return_date, (v_operation_at AT TIME ZONE 'Asia/Kolkata')::DATE);

  SELECT COALESCE(b.returned, FALSE),
         b.returned_at,
         pg_catalog.round(COALESCE(b.deposit, 0), 2),
         pg_catalog.round(COALESCE(b.deposit_refunded, 0), 2),
         COALESCE(b.payment_log, '[]'::JSONB),
         b.deleted_at
    INTO v_returned, v_returned_at, v_deposit, v_refunded, v_payment_log, v_deleted_at
    FROM public.bookings AS b
   WHERE b.id = p_booking_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Booking was not found or is not accessible';
  END IF;

  SELECT elem
    INTO v_existing_entry
    FROM pg_catalog.jsonb_array_elements(v_payment_log) AS elem
   WHERE elem->>'type' = 'item_returned'
     AND elem->>'transaction_id' = p_idempotency_key::TEXT
   LIMIT 1;
  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object(
      'booking_id', p_booking_id,
      'returned', TRUE,
      'actual_return_date', COALESCE(v_existing_entry->>'return_date', v_return_date::TEXT),
      'returned_at', COALESCE(v_returned_at, v_operation_at),
      'deposit_refunded', v_refunded,
      'payment_log_entry', v_existing_entry
    );
  END IF;

  IF v_deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053',
      MESSAGE = 'Restore this booking from Trash before marking an item returned';
  END IF;

  IF v_returned THEN
    RAISE EXCEPTION USING ERRCODE = 'P2041', MESSAGE = 'Booking is already marked returned';
  END IF;

  v_operation_type := CASE WHEN v_deposit > v_refunded THEN 'return_without_refund' ELSE 'item_returned' END;
  v_history_entry := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
    'transaction_id', p_idempotency_key,
    'type', 'item_returned',
    'operation_type', v_operation_type,
    'return_date', v_return_date,
    'note', v_note,
    'at', v_operation_at,
    'by', v_staff
  ));

  UPDATE public.bookings AS b
     SET returned = TRUE,
         returned_at = COALESCE(b.returned_at, v_operation_at),
         actual_return_date = v_return_date,
         payment_log = v_payment_log || pg_catalog.jsonb_build_array(v_history_entry),
         updated_by = v_staff,
         updated_at = v_operation_at
   WHERE b.id = p_booking_id;

  RETURN pg_catalog.jsonb_build_object(
    'booking_id', p_booking_id,
    'returned', TRUE,
    'actual_return_date', v_return_date,
    'returned_at', COALESCE(v_returned_at, v_operation_at),
    'deposit_refunded', v_refunded,
    'payment_log_entry', v_history_entry
  );
END;
$function$;

-- ============================================================================
-- 4. Expense RPCs (idempotent create + optimistic concurrency update)
-- ============================================================================

CREATE OR REPLACE FUNCTION public.safe_create_expense(
  p_expense_id TEXT,
  p_title TEXT,
  p_category TEXT,
  p_amount NUMERIC,
  p_payment_method TEXT,
  p_exp_date DATE,
  p_note TEXT,
  p_idempotency_key UUID,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_id TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_expense_id, '')), '');
  v_title TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_title, '')), '');
  v_cat TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_category, '')), '');
  v_method TEXT := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_payment_method, '')));
  v_note TEXT := COALESCE(pg_catalog.btrim(p_note), '');
  v_staff TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_staff, '')), '');
  v_amt NUMERIC(12,2);
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_hit public.expenses%ROWTYPE;
  v_row public.expenses%ROWTYPE;
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  IF v_staff IS NULL OR pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for every expense';
  END IF;
  IF v_id IS NULL OR v_title IS NULL OR v_cat IS NULL OR p_exp_date IS NULL OR p_idempotency_key IS NULL OR p_amount IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense details, amount, date, and idempotency key are required';
  END IF;
  IF pg_catalog.char_length(v_title) > 120 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense title must be at most 120 characters';
  END IF;
  IF pg_catalog.char_length(v_cat) > 80 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense category must be at most 80 characters';
  END IF;
  IF pg_catalog.char_length(v_note) > 250 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense note must be at most 250 characters';
  END IF;
  IF v_method NOT IN ('cash', 'gpay') THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense payment method must be cash or gpay';
  END IF;
  v_amt := pg_catalog.round(p_amount, 2);
  IF v_amt <= 0 OR v_amt > 9999999999.99 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense amount must be positive';
  END IF;

  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('safe_create_expense:' || p_idempotency_key::TEXT));

  SELECT * INTO v_hit FROM public.expenses WHERE idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_hit.title <> v_title
       OR v_hit.category <> v_cat
       OR v_hit.amount <> v_amt
       OR v_hit.payment_method <> v_method
       OR v_hit.exp_date <> p_exp_date
       OR COALESCE(v_hit.note, '') <> v_note THEN
      RAISE EXCEPTION USING ERRCODE = 'P2013', MESSAGE = 'Idempotency key was already used with a different expense payload';
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'id', v_hit.id,
      'updated_at', v_hit.updated_at,
      'idempotent', TRUE
    );
  END IF;

  IF EXISTS (SELECT 1 FROM public.expenses WHERE id = v_id) THEN
    RAISE EXCEPTION USING ERRCODE = 'P2013', MESSAGE = 'Expense ID already exists';
  END IF;

  INSERT INTO public.expenses (
    id, title, category, amount, payment_method, exp_date, note,
    idempotency_key, created_by, updated_by, created_at, updated_at
  ) VALUES (
    v_id, v_title, v_cat, v_amt, v_method, p_exp_date, v_note,
    p_idempotency_key, v_staff, v_staff, v_now, v_now
  )
  RETURNING * INTO v_row;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_row.id,
    'updated_at', v_row.updated_at
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.safe_update_expense(
  p_expense_id TEXT,
  p_title TEXT,
  p_category TEXT,
  p_amount NUMERIC,
  p_payment_method TEXT,
  p_exp_date DATE,
  p_note TEXT,
  p_expected_updated_at TIMESTAMPTZ,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_id TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_expense_id, '')), '');
  v_title TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_title, '')), '');
  v_cat TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_category, '')), '');
  v_method TEXT := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_payment_method, '')));
  v_note TEXT := COALESCE(pg_catalog.btrim(p_note), '');
  v_staff TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_staff, '')), '');
  v_amt NUMERIC(12,2);
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_row public.expenses%ROWTYPE;
  v_updated public.expenses%ROWTYPE;
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  IF v_staff IS NULL OR pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for every expense update';
  END IF;
  IF v_id IS NULL OR v_title IS NULL OR v_cat IS NULL OR p_exp_date IS NULL OR p_amount IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense details, amount, and date are required';
  END IF;
  IF pg_catalog.char_length(v_title) > 120 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense title must be at most 120 characters';
  END IF;
  IF pg_catalog.char_length(v_cat) > 80 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense category must be at most 80 characters';
  END IF;
  IF pg_catalog.char_length(v_note) > 250 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense note must be at most 250 characters';
  END IF;
  IF v_method NOT IN ('cash', 'gpay') THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense payment method must be cash or gpay';
  END IF;
  v_amt := pg_catalog.round(p_amount, 2);
  IF v_amt <= 0 OR v_amt > 9999999999.99 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense amount must be positive';
  END IF;

  SELECT * INTO v_row FROM public.expenses WHERE id = v_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Expense was not found or is not accessible';
  END IF;
  IF v_row.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053', MESSAGE = 'Restore this expense from Trash before editing it';
  END IF;
  IF p_expected_updated_at IS NOT NULL AND v_row.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION USING ERRCODE = 'P2076', MESSAGE = 'This expense was updated in another session. Refresh and try again.';
  END IF;

  UPDATE public.expenses
     SET title = v_title,
         category = v_cat,
         amount = v_amt,
         payment_method = v_method,
         exp_date = p_exp_date,
         note = v_note,
         updated_by = v_staff,
         updated_at = v_now
   WHERE id = v_id
   RETURNING * INTO v_updated;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_updated.id,
    'updated_at', v_updated.updated_at
  );
END;
$function$;

-- ============================================================================
-- 5. Design RPC Updates (optimistic concurrency + trash/restore updated_by/at)
-- ============================================================================

DROP FUNCTION IF EXISTS public.safe_update_design(UUID, TEXT, TEXT, NUMERIC, NUMERIC, TEXT, BOOLEAN, TEXT, TEXT);

CREATE OR REPLACE FUNCTION public.safe_update_design(
  p_design_id UUID,
  p_category TEXT,
  p_design_number TEXT,
  p_rent_price NUMERIC DEFAULT NULL,
  p_buy_price NUMERIC DEFAULT NULL,
  p_image_path TEXT DEFAULT NULL,
  p_clear_image BOOLEAN DEFAULT FALSE,
  p_note TEXT DEFAULT NULL,
  p_staff TEXT DEFAULT NULL,
  p_expected_updated_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_cat TEXT := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_category, '')));
  v_num TEXT := pg_catalog.btrim(COALESCE(p_design_number, ''));
  v_staff TEXT := pg_catalog.btrim(COALESCE(p_staff, ''));
  v_img_arg TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_image_path, '')), '');
  v_note TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_note, '')), '');
  v_rent NUMERIC(12,2);
  v_buy NUMERIC(12,2);
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_row public.design_numbers%ROWTYPE;
  v_dup public.design_numbers%ROWTYPE;
  v_new_img TEXT;
  v_prev_img TEXT := NULL;
  v_updated public.design_numbers%ROWTYPE;
BEGIN
  IF NOT (SELECT private.has_valid_crm_pin()) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  IF p_design_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Design ID is required';
  END IF;
  IF v_cat NOT IN ('saree', 'choli', 'navratri', 'other') THEN
    RAISE EXCEPTION USING ERRCODE = 'P2060', MESSAGE = 'Invalid design category';
  END IF;
  IF v_num = '' OR pg_catalog.length(v_num) > 50 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2060', MESSAGE = 'Design number must be 1 to 50 characters';
  END IF;
  IF v_staff = '' THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required';
  END IF;
  IF pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name exceeds the allowed length';
  END IF;
  IF v_note IS NOT NULL AND pg_catalog.length(v_note) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2065', MESSAGE = 'Note must be 500 characters or fewer';
  END IF;
  IF p_rent_price IS NOT NULL THEN
    IF p_rent_price < 0 OR p_rent_price > 9999999999.99 THEN
      RAISE EXCEPTION USING ERRCODE = 'P2061', MESSAGE = 'Rent price must be non-negative';
    END IF;
    v_rent := pg_catalog.round(p_rent_price, 2);
  END IF;
  IF p_buy_price IS NOT NULL THEN
    IF p_buy_price < 0 OR p_buy_price > 9999999999.99 THEN
      RAISE EXCEPTION USING ERRCODE = 'P2062', MESSAGE = 'Buy price must be non-negative';
    END IF;
    v_buy := pg_catalog.round(p_buy_price, 2);
  END IF;
  IF COALESCE(p_clear_image, FALSE) AND v_img_arg IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2063', MESSAGE = 'Cannot simultaneously clear and replace image';
  END IF;
  IF v_img_arg IS NOT NULL AND (
    pg_catalog.strpos(v_img_arg, '..') > 0
    OR pg_catalog.left(v_img_arg, 1) = '/'
    OR pg_catalog.strpos(v_img_arg, E'\\') > 0
    OR v_img_arg !~* '^(saree|choli|navratri|other)/[a-z0-9_-]+\.(jpg|jpeg|png|webp)$'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = 'P2063', MESSAGE = 'Invalid image storage path';
  END IF;

  SELECT * INTO v_row FROM public.design_numbers WHERE id = p_design_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Design number was not found';
  END IF;
  IF v_row.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053', MESSAGE = 'Design number is in Trash. Restore it before editing.';
  END IF;
  IF p_expected_updated_at IS NOT NULL AND v_row.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION USING ERRCODE = 'P2076', MESSAGE = 'This design was updated in another session. Refresh and try again.';
  END IF;

  IF v_row.category <> v_cat OR v_row.design_number <> v_num THEN
    SELECT * INTO v_dup
      FROM public.design_numbers
     WHERE category = v_cat AND design_number = v_num AND id <> p_design_id;
    IF FOUND THEN
      IF v_dup.deleted_at IS NOT NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'P2064', MESSAGE = 'Another design with this number is in Trash.';
      ELSE
        RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'This design number already exists in this category.';
      END IF;
    END IF;
  END IF;

  IF COALESCE(p_clear_image, FALSE) THEN
    v_new_img := NULL;
    IF v_row.image_path IS NOT NULL THEN v_prev_img := v_row.image_path; END IF;
  ELSIF v_img_arg IS NOT NULL THEN
    v_new_img := v_img_arg;
    IF v_row.image_path IS NOT NULL AND v_row.image_path <> v_img_arg THEN v_prev_img := v_row.image_path; END IF;
  ELSE
    v_new_img := v_row.image_path;
  END IF;

  UPDATE public.design_numbers
     SET category = v_cat,
         design_number = v_num,
         rent_price = v_rent,
         buy_price = v_buy,
         image_path = v_new_img,
         note = v_note,
         updated_by = v_staff,
         updated_at = v_now
   WHERE id = p_design_id
   RETURNING * INTO v_updated;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_updated.id,
    'category', v_updated.category,
    'design_number', v_updated.design_number,
    'rent_price', v_updated.rent_price,
    'buy_price', v_updated.buy_price,
    'image_path', v_updated.image_path,
    'note', v_updated.note,
    'previous_image_path', v_prev_img,
    'created_by', v_updated.created_by,
    'created_at', v_updated.created_at,
    'updated_by', v_updated.updated_by,
    'updated_at', v_updated.updated_at
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.safe_trash_design(
  p_design_id UUID,
  p_reason TEXT,
  p_idempotency_key UUID,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_staff TEXT;
  v_reason TEXT;
  v_row public.design_numbers%ROWTYPE;
  v_existing RECORD;
  v_now TIMESTAMPTZ := pg_catalog.now();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  v_staff := NULLIF(pg_catalog.btrim(p_staff), '');
  IF v_staff IS NULL OR pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for deletion';
  END IF;
  IF p_design_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Design ID and idempotency key are required';
  END IF;
  v_reason := NULLIF(pg_catalog.btrim(p_reason), '');
  IF pg_catalog.length(COALESCE(v_reason, '')) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2034', MESSAGE = 'Reason must be at most 500 characters';
  END IF;

  SELECT a.record_id, a.occurred_at INTO v_existing
    FROM private.deletion_audit_log AS a
   WHERE a.module = 'design_numbers' AND a.action = 'soft_delete' AND a.idempotency_key = p_idempotency_key;
  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object('module', 'design_numbers', 'record_id', v_existing.record_id, 'deleted_at', v_existing.occurred_at, 'idempotent', TRUE);
  END IF;

  SELECT * INTO v_row FROM public.design_numbers WHERE id = p_design_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Design number was not found or is not accessible';
  END IF;
  IF v_row.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053', MESSAGE = 'Design number is already in Trash';
  END IF;

  UPDATE public.design_numbers
     SET deleted_at = v_now,
         deleted_by = v_staff,
         deletion_reason = v_reason,
         updated_by = v_staff,
         updated_at = v_now
   WHERE id = p_design_id;

  INSERT INTO private.deletion_audit_log
    (idempotency_key, module, record_id, record_label, action, reason, staff_name, snapshot_json, occurred_at)
  VALUES
    (p_idempotency_key, 'design_numbers', p_design_id::TEXT, v_row.category || ' ' || v_row.design_number, 'soft_delete', v_reason, v_staff, NULL, v_now);

  RETURN pg_catalog.jsonb_build_object('module', 'design_numbers', 'record_id', p_design_id::TEXT, 'deleted_at', v_now, 'deleted_by', v_staff);
END;
$function$;

CREATE OR REPLACE FUNCTION public.safe_restore_design(
  p_design_id UUID,
  p_idempotency_key UUID,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_staff TEXT;
  v_row public.design_numbers%ROWTYPE;
  v_existing RECORD;
  v_now TIMESTAMPTZ := pg_catalog.now();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  v_staff := NULLIF(pg_catalog.btrim(p_staff), '');
  IF v_staff IS NULL OR pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for restoration';
  END IF;
  IF p_design_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Design ID and idempotency key are required';
  END IF;

  SELECT a.record_id, a.occurred_at INTO v_existing
    FROM private.deletion_audit_log AS a
   WHERE a.module = 'design_numbers' AND a.action = 'restore' AND a.idempotency_key = p_idempotency_key;
  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object('module', 'design_numbers', 'record_id', v_existing.record_id, 'restored_at', v_existing.occurred_at, 'idempotent', TRUE);
  END IF;

  SELECT * INTO v_row FROM public.design_numbers WHERE id = p_design_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Design number was not found or is not accessible';
  END IF;
  IF v_row.deleted_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2054', MESSAGE = 'Design number is not in Trash';
  END IF;

  UPDATE public.design_numbers
     SET deleted_at = NULL,
         deleted_by = NULL,
         deletion_reason = NULL,
         updated_by = v_staff,
         updated_at = v_now
   WHERE id = p_design_id;

  INSERT INTO private.deletion_audit_log
    (idempotency_key, module, record_id, record_label, action, reason, staff_name, snapshot_json, occurred_at)
  VALUES
    (p_idempotency_key, 'design_numbers', p_design_id::TEXT, v_row.category || ' ' || v_row.design_number, 'restore', NULL, v_staff, NULL, v_now);

  RETURN pg_catalog.jsonb_build_object('module', 'design_numbers', 'record_id', p_design_id::TEXT, 'restored_at', v_now, 'restored_by', v_staff);
END;
$function$;

-- ============================================================================
-- 6. M3 Durable Storage Cleanup Queue & Admin Deletion Audit Log Viewer
-- ============================================================================

CREATE TABLE IF NOT EXISTS private.pending_storage_cleanups (
  id UUID PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  bucket_id TEXT NOT NULL CHECK (bucket_id = 'design-images'),
  object_path TEXT NOT NULL CHECK (
    pg_catalog.length(pg_catalog.btrim(object_path)) > 0
    AND pg_catalog.strpos(object_path, '..') = 0
    AND pg_catalog.left(object_path, 1) <> '/'
    AND pg_catalog.strpos(object_path, E'\\') = 0
    AND object_path ~* '^(saree|choli|navratri|other)/[a-z0-9_-]+\.(jpg|jpeg|png|webp)$'
  ),
  record_label TEXT NOT NULL DEFAULT 'Deleted design',
  last_error TEXT NOT NULL DEFAULT '',
  attempts INTEGER NOT NULL DEFAULT 1 CHECK (attempts > 0),
  created_by TEXT NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(created_by)) BETWEEN 1 AND 60),
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  resolved_at TIMESTAMPTZ NULL,
  resolved_by TEXT NULL
);

CREATE UNIQUE INDEX IF NOT EXISTS pending_storage_cleanups_open_idx
  ON private.pending_storage_cleanups (bucket_id, object_path)
  WHERE resolved_at IS NULL;

ALTER TABLE private.pending_storage_cleanups ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.pending_storage_cleanups FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.safe_enqueue_storage_cleanup(
  p_bucket_id TEXT,
  p_object_path TEXT,
  p_label TEXT,
  p_error TEXT,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_bucket TEXT := pg_catalog.btrim(COALESCE(p_bucket_id, ''));
  v_path TEXT := pg_catalog.btrim(COALESCE(p_object_path, ''));
  v_label TEXT := pg_catalog.left(COALESCE(NULLIF(pg_catalog.btrim(p_label), ''), 'Deleted design'), 120);
  v_err TEXT := pg_catalog.left(COALESCE(NULLIF(pg_catalog.btrim(p_error), ''), 'Storage deletion failed.'), 500);
  v_staff TEXT := NULLIF(pg_catalog.btrim(p_staff), '');
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_id UUID;
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  IF v_staff IS NULL OR pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required';
  END IF;
  IF v_bucket <> 'design-images'
     OR pg_catalog.strpos(v_path, '..') > 0
     OR pg_catalog.left(v_path, 1) = '/'
     OR pg_catalog.strpos(v_path, E'\\') > 0
     OR v_path !~* '^(saree|choli|navratri|other)/[a-z0-9_-]+\.(jpg|jpeg|png|webp)$' THEN
    RAISE EXCEPTION USING ERRCODE = 'P2063', MESSAGE = 'Invalid image storage path';
  END IF;

  INSERT INTO private.pending_storage_cleanups (bucket_id, object_path, record_label, last_error, attempts, created_by, created_at, updated_at)
  VALUES (v_bucket, v_path, v_label, v_err, 1, v_staff, v_now, v_now)
  ON CONFLICT (bucket_id, object_path) WHERE resolved_at IS NULL
  DO UPDATE SET
    record_label = EXCLUDED.record_label,
    last_error = EXCLUDED.last_error,
    attempts = private.pending_storage_cleanups.attempts + 1,
    updated_at = v_now
  RETURNING id INTO v_id;

  RETURN pg_catalog.jsonb_build_object('id', v_id, 'object_path', v_path);
END;
$function$;

CREATE OR REPLACE FUNCTION public.safe_resolve_storage_cleanup(
  p_object_path TEXT,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_path TEXT := pg_catalog.btrim(COALESCE(p_object_path, ''));
  v_staff TEXT := NULLIF(pg_catalog.btrim(p_staff), '');
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_count INTEGER := 0;
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  IF v_staff IS NULL OR pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required';
  END IF;

  UPDATE private.pending_storage_cleanups
     SET resolved_at = v_now,
         resolved_by = v_staff,
         updated_at = v_now
   WHERE bucket_id = 'design-images'
     AND object_path = v_path
     AND resolved_at IS NULL;
  GET DIAGNOSTICS v_count = ROW_COUNT;

  RETURN pg_catalog.jsonb_build_object('resolved', v_count);
END;
$function$;

CREATE OR REPLACE FUNCTION public.safe_list_pending_storage_cleanups()
RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $function$
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'id', c.id,
      'bucket', c.bucket_id,
      'path', c.object_path,
      'label', c.record_label,
      'error', c.last_error,
      'attempts', c.attempts,
      'failedAt', c.updated_at
    ) ORDER BY c.updated_at DESC)
      FROM private.pending_storage_cleanups AS c
     WHERE c.resolved_at IS NULL
  ), '[]'::JSONB);
END;
$function$;

CREATE OR REPLACE FUNCTION public.safe_list_deletion_audit_log(
  p_module TEXT DEFAULT NULL,
  p_limit INTEGER DEFAULT 50,
  p_offset INTEGER DEFAULT 0
) RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_mod TEXT := NULLIF(pg_catalog.lower(pg_catalog.btrim(COALESCE(p_module, ''))), '');
  v_lim INTEGER := LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200);
  v_off INTEGER := GREATEST(COALESCE(p_offset, 0), 0);
  v_total BIGINT;
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  IF NOT private.has_valid_admin_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2050', MESSAGE = 'Admin authorization is required to view the deletion audit log';
  END IF;
  IF v_mod IS NOT NULL AND v_mod NOT IN ('bookings', 'expenses', 'design_numbers') THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Invalid module filter';
  END IF;

  SELECT COUNT(*) INTO v_total
    FROM private.deletion_audit_log AS a
   WHERE v_mod IS NULL OR a.module = v_mod;

  RETURN pg_catalog.jsonb_build_object(
    'total', v_total,
    'limit', v_lim,
    'offset', v_off,
    'rows', COALESCE((
      SELECT pg_catalog.jsonb_agg(sub.obj)
        FROM (
          SELECT pg_catalog.jsonb_build_object(
            'id', a.id,
            'module', a.module,
            'record_id', a.record_id,
            'record_label', a.record_label,
            'action', a.action,
            'reason', a.reason,
            'staff_name', a.staff_name,
            'occurred_at', a.occurred_at,
            'has_snapshot', (a.snapshot_json IS NOT NULL),
            'snapshot_summary', CASE
              WHEN a.snapshot_json IS NULL THEN NULL
              WHEN a.module = 'bookings' THEN pg_catalog.jsonb_build_object(
                'price', a.snapshot_json #>> '{booking,price}',
                'advance', a.snapshot_json #>> '{booking,advance}',
                'reminders_count', CASE WHEN pg_catalog.jsonb_typeof(a.snapshot_json -> 'reminders') = 'array' THEN pg_catalog.jsonb_array_length(a.snapshot_json -> 'reminders') ELSE 0 END
              )
              WHEN a.module = 'design_numbers' THEN pg_catalog.jsonb_build_object(
                'image_path', a.snapshot_json ->> 'image_path'
              )
              ELSE pg_catalog.jsonb_build_object('amount', a.snapshot_json ->> 'amount')
            END
          ) AS obj
            FROM private.deletion_audit_log AS a
           WHERE v_mod IS NULL OR a.module = v_mod
           ORDER BY a.occurred_at DESC, a.id DESC
           LIMIT v_lim OFFSET v_off
        ) AS sub
    ), '[]'::JSONB)
  );
END;
$function$;

-- ============================================================================
-- 7. public.app_settings (non-secret boutique config synced via Supabase)
-- ============================================================================

CREATE TABLE IF NOT EXISTS public.app_settings (
  key TEXT PRIMARY KEY CHECK (key ~ '^[a-z0-9_]{2,64}$'),
  value_json JSONB NOT NULL,
  updated_by TEXT NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(updated_by)) BETWEEN 1 AND 60),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

ALTER TABLE public.app_settings ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.app_settings FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.app_settings TO anon, authenticated;

DROP POLICY IF EXISTS app_settings_select_with_pin ON public.app_settings;
CREATE POLICY app_settings_select_with_pin
  ON public.app_settings
  FOR SELECT
  TO anon, authenticated
  USING ((SELECT private.has_valid_crm_pin()));

INSERT INTO public.app_settings (key, value_json, updated_by)
VALUES
  ('design_categories', '{"saree":"Saree","choli":"Choli","navratri":"Navratri","other":"Other"}'::JSONB, 'System'),
  ('expense_categories', '["Dry Cleaning / Laundry","Alteration / Tailoring","Purchase / Stock","Shop Rent","Electricity","Staff / Salary","Packing / Misc","Other"]'::JSONB, 'System'),
  ('shop_branding', '{"name":"HOUSE OF AARVI","slip_subtitle":"CHOLI & SAREE RENTAL SLIP","slip_prefix":"HOA-","footer_thanks":"Thank you for choosing House of Aarvi"}'::JSONB, 'System')
ON CONFLICT (key) DO NOTHING;

CREATE OR REPLACE FUNCTION public.safe_save_app_setting(
  p_key TEXT,
  p_value_json JSONB,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_key TEXT := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_key, '')));
  v_staff TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_staff, '')), '');
  v_now TIMESTAMPTZ := pg_catalog.now();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  IF NOT private.has_valid_admin_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2050', MESSAGE = 'Admin authorization is required to update app settings';
  END IF;
  IF v_staff IS NULL OR pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required';
  END IF;
  IF v_key NOT IN ('design_categories', 'expense_categories', 'shop_branding', 'whatsapp_templates') THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Unsupported app setting key';
  END IF;
  IF p_value_json IS NULL OR pg_catalog.octet_length(p_value_json::TEXT) > 16384 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Setting value is required and must be under 16 KB';
  END IF;

  INSERT INTO public.app_settings (key, value_json, updated_by, updated_at)
  VALUES (v_key, p_value_json, v_staff, v_now)
  ON CONFLICT (key) DO UPDATE SET
    value_json = EXCLUDED.value_json,
    updated_by = EXCLUDED.updated_by,
    updated_at = v_now;

  RETURN pg_catalog.jsonb_build_object('key', v_key, 'updated_at', v_now, 'updated_by', v_staff);
END;
$function$;

-- ============================================================================
-- 8. Defense-in-Depth Grants & RLS Hardening (does NOT break direct M0 writes yet)
-- ============================================================================

ALTER TABLE private.app_config ENABLE ROW LEVEL SECURITY;

REVOKE TRUNCATE, REFERENCES, TRIGGER ON TABLE
  public.bookings,
  public.expenses,
  public.design_numbers,
  public.payment_idempotency,
  public.refund_idempotency,
  public.reminders,
  public.app_settings
  FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION private.has_valid_crm_pin() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION private.has_valid_crm_pin() TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.verify_crm_pin() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.verify_crm_pin() TO anon, authenticated, service_role;

DROP POLICY IF EXISTS design_numbers_select ON public.design_numbers;
CREATE POLICY design_numbers_select
  ON public.design_numbers
  FOR SELECT
  TO anon, authenticated
  USING ((SELECT private.has_valid_crm_pin()));

-- Explicit function execution grants (revoked from PUBLIC first)
REVOKE ALL ON FUNCTION public.safe_create_booking(TEXT, TEXT, TEXT, TEXT, DATE, DATE, NUMERIC, TEXT, NUMERIC, NUMERIC, NUMERIC, NUMERIC, TEXT, TEXT, DATE, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_create_booking(TEXT, TEXT, TEXT, TEXT, DATE, DATE, NUMERIC, TEXT, NUMERIC, NUMERIC, NUMERIC, NUMERIC, TEXT, TEXT, DATE, UUID, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_update_booking(TEXT, TEXT, TEXT, TEXT, DATE, DATE, NUMERIC, TEXT, NUMERIC, NUMERIC, TEXT, TEXT, TIMESTAMPTZ, NUMERIC, NUMERIC, NUMERIC, NUMERIC, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_update_booking(TEXT, TEXT, TEXT, TEXT, DATE, DATE, NUMERIC, TEXT, NUMERIC, NUMERIC, TEXT, TEXT, TIMESTAMPTZ, NUMERIC, NUMERIC, NUMERIC, NUMERIC, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_collect(TEXT, NUMERIC, NUMERIC, UUID, TEXT, DATE) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_collect(TEXT, NUMERIC, NUMERIC, UUID, TEXT, DATE) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_refund(TEXT, NUMERIC, NUMERIC, UUID, TEXT, DATE, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_refund(TEXT, NUMERIC, NUMERIC, UUID, TEXT, DATE, TEXT, TEXT, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_adjust_refund(TEXT, INTEGER, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_adjust_refund(TEXT, INTEGER, TEXT, NUMERIC, TEXT, DATE, TEXT, TEXT, UUID, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_mark_returned(TEXT, DATE, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_mark_returned(TEXT, DATE, TEXT, UUID, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_create_expense(TEXT, TEXT, TEXT, NUMERIC, TEXT, DATE, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_create_expense(TEXT, TEXT, TEXT, NUMERIC, TEXT, DATE, TEXT, UUID, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_update_expense(TEXT, TEXT, TEXT, NUMERIC, TEXT, DATE, TEXT, TIMESTAMPTZ, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_update_expense(TEXT, TEXT, TEXT, NUMERIC, TEXT, DATE, TEXT, TIMESTAMPTZ, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_update_design(UUID, TEXT, TEXT, NUMERIC, NUMERIC, TEXT, BOOLEAN, TEXT, TEXT, TIMESTAMPTZ) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_update_design(UUID, TEXT, TEXT, NUMERIC, NUMERIC, TEXT, BOOLEAN, TEXT, TEXT, TIMESTAMPTZ) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_trash_design(UUID, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_trash_design(UUID, TEXT, UUID, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_restore_design(UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_restore_design(UUID, UUID, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_enqueue_storage_cleanup(TEXT, TEXT, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_enqueue_storage_cleanup(TEXT, TEXT, TEXT, TEXT, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_resolve_storage_cleanup(TEXT, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_resolve_storage_cleanup(TEXT, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_list_pending_storage_cleanups() FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_list_pending_storage_cleanups() TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_list_deletion_audit_log(TEXT, INTEGER, INTEGER) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_list_deletion_audit_log(TEXT, INTEGER, INTEGER) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_save_app_setting(TEXT, JSONB, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_save_app_setting(TEXT, JSONB, TEXT) TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
