-- Rollback for 20261228120000_add_booking_items.sql
--
-- PROPOSED. Run only after explicit approval, and put the previous index.html back first.
-- Refuses to run if any booking has more than one design, because the old
-- schema cannot represent them. Single-rental item bookings need no conversion: their
-- design, dates, price, deposit and return status are already in public.bookings.

BEGIN;

LOCK TABLE public.bookings, public.booking_items IN ACCESS EXCLUSIVE MODE;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.booking_items GROUP BY booking_id HAVING COUNT(*) > 1) THEN
    RAISE EXCEPTION 'Rollback refused: multi-design bookings exist and would lose data. Nothing was changed.';
  END IF;
  -- The old rule blocks the return date too, and would then refuse every later change to such bookings.
  IF EXISTS (
    SELECT 1 FROM public.bookings AS a
      JOIN public.bookings AS b ON b.id > a.id AND pg_catalog.lower(b.design) = pg_catalog.lower(a.design)
     WHERE a.deleted_at IS NULL AND b.deleted_at IS NULL
       AND a.book_date <= b.return_date AND a.return_date >= b.book_date
  ) THEN
    RAISE EXCEPTION 'Rollback refused: a design is returned and booked again on the same day. Nothing was changed.';
  END IF;
END;
$$;

-- Previous versions, verbatim.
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

CREATE OR REPLACE FUNCTION public.safe_permanent_delete_record(
  p_module TEXT,
  p_record_id TEXT,
  p_reason TEXT,
  p_idempotency_key UUID,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_module TEXT;
  v_staff TEXT;
  v_reason TEXT;
  v_existing RECORD;
  v_booking public.bookings%ROWTYPE;
  v_expense public.expenses%ROWTYPE;
  v_design public.design_numbers%ROWTYPE;
  v_snapshot JSONB;
  v_cleanup_image_path TEXT := NULL;
  v_now TIMESTAMPTZ := NOW();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  IF NOT private.has_valid_admin_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2050', MESSAGE = 'Admin authorization is required for permanent deletion';
  END IF;

  v_module := NULLIF(LOWER(BTRIM(p_module)), '');
  v_staff := NULLIF(BTRIM(p_staff), '');
  v_reason := NULLIF(BTRIM(p_reason), '');
  IF v_module IS NULL OR v_module NOT IN ('bookings', 'expenses', 'design_numbers') THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Invalid module for permanent deletion';
  END IF;
  IF v_staff IS NULL OR LENGTH(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for permanent deletion';
  END IF;
  IF p_record_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Record ID and idempotency key are required';
  END IF;
  IF v_reason IS NULL OR LENGTH(v_reason) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2034', MESSAGE = 'A permanent deletion reason of at most 500 characters is required';
  END IF;

  SELECT a.record_id,
         a.occurred_at,
         CASE WHEN v_module = 'design_numbers' THEN NULLIF(BTRIM(a.snapshot_json ->> 'image_path'), '') ELSE NULL END AS image_path
    INTO v_existing
    FROM private.deletion_audit_log AS a
   WHERE a.module = v_module AND a.action = 'permanent_delete' AND a.idempotency_key = p_idempotency_key;
  IF FOUND THEN
    IF v_existing.image_path IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.design_numbers WHERE image_path = v_existing.image_path) THEN
      v_cleanup_image_path := v_existing.image_path;
    END IF;
    RETURN jsonb_build_object(
      'module', v_module,
      'record_id', v_existing.record_id,
      'deleted_at', v_existing.occurred_at,
      'image_path', v_cleanup_image_path,
      'idempotent', TRUE
    );
  END IF;

  IF v_module = 'bookings' THEN
    SELECT * INTO v_booking FROM public.bookings WHERE id = p_record_id FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Booking was not found or is not accessible';
    END IF;
    IF v_booking.deleted_at IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = 'P2051', MESSAGE = 'Move the booking to Trash before permanently deleting it';
    END IF;

    v_snapshot := jsonb_build_object(
      'booking', to_jsonb(v_booking),
      'payment_idempotency', COALESCE((
        SELECT jsonb_agg(to_jsonb(pi) ORDER BY pi.created_at, pi.key)
          FROM public.payment_idempotency AS pi
         WHERE pi.booking_id = p_record_id
      ), '[]'::jsonb),
      'refund_idempotency', COALESCE((
        SELECT jsonb_agg(to_jsonb(ri) ORDER BY ri.created_at, ri.key)
          FROM public.refund_idempotency AS ri
         WHERE ri.booking_id = p_record_id
      ), '[]'::jsonb),
      'refund_adjustment_idempotency', COALESCE((
        SELECT jsonb_agg(to_jsonb(ra) ORDER BY ra.created_at, ra.key)
          FROM private.refund_adjustment_idempotency AS ra
         WHERE ra.booking_id = p_record_id
      ), '[]'::jsonb),
      'reminders', COALESCE((
        SELECT jsonb_agg(to_jsonb(rm) ORDER BY rm.created_at, rm.id)
          FROM public.reminders AS rm
         WHERE rm.booking_id = p_record_id
      ), '[]'::jsonb)
    );

    INSERT INTO private.deletion_audit_log
      (idempotency_key, module, record_id, record_label, action, reason, staff_name, snapshot_json, occurred_at)
    VALUES
      (p_idempotency_key, 'bookings', p_record_id, v_booking.customer || ' · ' || v_booking.design, 'permanent_delete', v_reason, v_staff, v_snapshot, v_now);

    DELETE FROM private.refund_adjustment_idempotency WHERE booking_id = p_record_id;
    DELETE FROM public.refund_idempotency WHERE booking_id = p_record_id;
    DELETE FROM public.payment_idempotency WHERE booking_id = p_record_id;
    DELETE FROM public.bookings WHERE id = p_record_id;

  ELSIF v_module = 'expenses' THEN
    SELECT * INTO v_expense FROM public.expenses WHERE id = p_record_id FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Expense was not found or is not accessible';
    END IF;
    IF v_expense.deleted_at IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = 'P2051', MESSAGE = 'Move the expense to Trash before permanently deleting it';
    END IF;

    INSERT INTO private.deletion_audit_log
      (idempotency_key, module, record_id, record_label, action, reason, staff_name, snapshot_json, occurred_at)
    VALUES
      (p_idempotency_key, 'expenses', p_record_id, v_expense.title || ' · ' || v_expense.category, 'permanent_delete', v_reason, v_staff, to_jsonb(v_expense), v_now);

    DELETE FROM public.expenses WHERE id = p_record_id;

  ELSIF v_module = 'design_numbers' THEN
    SELECT * INTO v_design FROM public.design_numbers WHERE id = p_record_id::UUID FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Design number was not found or is not accessible';
    END IF;
    IF v_design.deleted_at IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = 'P2051', MESSAGE = 'Move the design number to Trash before permanently deleting it';
    END IF;

    INSERT INTO private.deletion_audit_log
      (idempotency_key, module, record_id, record_label, action, reason, staff_name, snapshot_json, occurred_at)
    VALUES
      (p_idempotency_key, 'design_numbers', p_record_id, v_design.category || ' ' || v_design.design_number, 'permanent_delete', v_reason, v_staff, to_jsonb(v_design), v_now);

    DELETE FROM public.design_numbers WHERE id = p_record_id::UUID;

    IF v_design.image_path IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.design_numbers WHERE image_path = v_design.image_path) THEN
      v_cleanup_image_path := v_design.image_path;
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'module', v_module,
    'record_id', p_record_id,
    'deleted_at', v_now,
    'deleted_by', v_staff,
    'image_path', v_cleanup_image_path
  );
END;
$function$;

DROP FUNCTION public.safe_create_booking_with_items(TEXT, TEXT, TEXT, JSONB, TEXT, NUMERIC, NUMERIC, NUMERIC, TEXT, TEXT, DATE, UUID, TEXT);
DROP FUNCTION public.safe_update_booking_with_items(TEXT, TEXT, TEXT, JSONB, TEXT, NUMERIC, TEXT, TEXT, TIMESTAMPTZ, NUMERIC, NUMERIC, NUMERIC, NUMERIC, TEXT);
DROP FUNCTION public.safe_mark_items_returned(TEXT, UUID[], DATE, TEXT, UUID, TEXT);
DROP TRIGGER trg_design_numbers_guard_renumber ON public.design_numbers;
DROP FUNCTION private.guard_design_renumber();
DROP FUNCTION private.write_booking_items(TEXT, JSONB);
DROP FUNCTION private.booking_items_summary(JSONB);
DROP FUNCTION private.resolve_booking_items(TEXT, JSONB);
DROP FUNCTION private.assert_booking_item_available(TEXT, UUID, TEXT, TEXT, DATE, DATE);
DROP FUNCTION private.booking_item_conflict(TEXT, UUID, TEXT, TEXT, DATE, DATE);
DROP FUNCTION private.rental_dates_clash(DATE, DATE, DATE, DATE);
DROP FUNCTION private.lock_booking_availability();
DROP TABLE public.booking_items;
DROP FUNCTION private.booking_item_label(TEXT, TEXT);
DROP FUNCTION private.booking_design_key(TEXT);

NOTIFY pgrst, 'reload schema';

COMMIT;
