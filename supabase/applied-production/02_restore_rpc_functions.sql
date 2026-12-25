BEGIN;

-- Verbatim from 20261223003000_add_work_reminders.sql (existing EXECUTE grants are kept).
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

-- Same statement as 20261223020000 (M2a), line 1561.
DROP FUNCTION IF EXISTS public.safe_update_design(UUID, TEXT, TEXT, NUMERIC, NUMERIC, TEXT, BOOLEAN, TEXT, TEXT);

DO $$
DECLARE
  v_role TEXT;
BEGIN
  IF to_regprocedure('public.safe_update_design(uuid,text,text,numeric,numeric,text,boolean,text,text)') IS NOT NULL
     OR to_regprocedure('public.safe_update_design(uuid,text,text,numeric,numeric,text,text,boolean,text,text,timestamptz)') IS NULL
     OR NOT (SELECT p.prosecdef AND p.prosrc LIKE '%FROM public.reminders AS rm%'
               FROM pg_catalog.pg_proc AS p
              WHERE p.oid = to_regprocedure('public.safe_permanent_delete_record(text,text,text,uuid,text)')) THEN
    RAISE EXCEPTION 'RPC functions are not in the intended state. All changes are rolled back.';
  END IF;
  FOREACH v_role IN ARRAY ARRAY['anon', 'authenticated'] LOOP
    IF NOT has_function_privilege(v_role, 'public.safe_permanent_delete_record(text,text,text,uuid,text)', 'EXECUTE')
       OR NOT has_function_privilege(v_role, 'public.safe_update_design(uuid,text,text,numeric,numeric,text,text,boolean,text,text,timestamptz)', 'EXECUTE') THEN
      RAISE EXCEPTION 'The application would lose access to its RPC functions. All changes are rolled back.';
    END IF;
  END LOOP;
END;
$$;

NOTIFY pgrst, 'reload schema';

COMMIT;
