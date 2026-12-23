BEGIN;

-- Centralized Trash / Recycle Bin (soft delete, restore, audited admin-only permanent delete).
-- Additive migration; preserves existing financial tables, append-only payment_log trigger,
-- booking overlap protection, CRM PIN gate, and existing records.
-- Eligible modules: public.bookings, public.expenses, public.design_numbers.
-- Non-eligible/protected tables: payment_idempotency, refund_idempotency,
-- refund_adjustment_idempotency, app_config, deletion_audit_log.

DO $migration$
BEGIN
  IF to_regclass('public.bookings') IS NULL
     OR to_regclass('public.expenses') IS NULL
     OR to_regclass('public.design_numbers') IS NULL
     OR to_regclass('private.app_config') IS NULL
     OR to_regprocedure('private.has_valid_crm_pin()') IS NULL THEN
    RAISE EXCEPTION 'Required CRM tables or PIN authorization objects are missing';
  END IF;
END;
$migration$;

-- 1. Soft-delete metadata columns (additive, nullable).
ALTER TABLE public.bookings
  ADD COLUMN IF NOT EXISTS deleted_by TEXT,
  ADD COLUMN IF NOT EXISTS deletion_reason TEXT;

ALTER TABLE public.expenses
  ADD COLUMN IF NOT EXISTS deleted_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS deleted_by TEXT,
  ADD COLUMN IF NOT EXISTS deletion_reason TEXT;

ALTER TABLE public.design_numbers
  ADD COLUMN IF NOT EXISTS deleted_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS deleted_by TEXT,
  ADD COLUMN IF NOT EXISTS deletion_reason TEXT;

CREATE INDEX IF NOT EXISTS expenses_trash_deleted_at_idx
  ON public.expenses (deleted_at DESC)
  WHERE deleted_at IS NOT NULL;

CREATE INDEX IF NOT EXISTS design_numbers_trash_deleted_at_idx
  ON public.design_numbers (deleted_at DESC)
  WHERE deleted_at IS NOT NULL;

-- 2. Private append-only deletion & restoration audit log.
CREATE TABLE IF NOT EXISTS private.deletion_audit_log (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  idempotency_key UUID,
  module TEXT NOT NULL CHECK (module IN ('bookings', 'expenses', 'design_numbers')),
  record_id TEXT NOT NULL,
  record_label TEXT NOT NULL,
  action TEXT NOT NULL CHECK (action IN ('soft_delete', 'restore', 'permanent_delete')),
  reason TEXT,
  staff_name TEXT NOT NULL CHECK (length(btrim(staff_name)) BETWEEN 1 AND 60),
  snapshot_json JSONB,
  occurred_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE UNIQUE INDEX IF NOT EXISTS deletion_audit_log_idempotency_key_idx
  ON private.deletion_audit_log (module, action, idempotency_key)
  WHERE idempotency_key IS NOT NULL;

CREATE INDEX IF NOT EXISTS deletion_audit_log_record_idx
  ON private.deletion_audit_log (module, record_id, occurred_at DESC);

ALTER TABLE private.deletion_audit_log ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE private.deletion_audit_log
  FROM PUBLIC, anon, authenticated, service_role;

-- 3. Fail-closed server-side admin PIN verification for Permanent Delete.
-- Reads both 'crm_admin_pin_salt' and 'crm_admin_pin_hash' from private.app_config.
-- Returns FALSE when not configured out-of-band (never hardcodes secrets or salts).
CREATE OR REPLACE FUNCTION private.has_valid_admin_pin()
RETURNS BOOLEAN
LANGUAGE SQL STABLE SECURITY DEFINER
SET search_path = ''
AS $function$
  SELECT EXISTS (
    SELECT 1
      FROM private.app_config AS h
      JOIN private.app_config AS s
        ON s.key = 'crm_admin_pin_salt'
     WHERE h.key = 'crm_admin_pin_hash'
       AND NULLIF(pg_catalog.btrim(s.value_hash), '') IS NOT NULL
       AND NULLIF(pg_catalog.btrim(h.value_hash), '') IS NOT NULL
       AND NULLIF(pg_catalog.btrim(COALESCE(
         (NULLIF(pg_catalog.current_setting('request.headers', true), '')::jsonb ->> 'x-crm-admin-pin'),
         ''
       )), '') IS NOT NULL
       AND h.value_hash = pg_catalog.encode(
         pg_catalog.sha256(
           (s.value_hash || ':' || pg_catalog.btrim(
             NULLIF(pg_catalog.current_setting('request.headers', true), '')::jsonb ->> 'x-crm-admin-pin'
           ))::bytea
         ),
         'hex'
       )
  );
$function$;

REVOKE ALL ON FUNCTION private.has_valid_admin_pin()
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION private.has_valid_admin_pin()
  TO anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.verify_admin_pin()
RETURNS BOOLEAN
LANGUAGE SQL STABLE SECURITY INVOKER
SET search_path = ''
AS $function$
  SELECT private.has_valid_crm_pin() AND private.has_valid_admin_pin();
$function$;

REVOKE ALL ON FUNCTION public.verify_admin_pin()
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.verify_admin_pin()
  TO anon, authenticated, service_role;

-- 4. Block direct browser DELETEs; all deletions/restorations must flow through RPCs.
REVOKE DELETE ON TABLE public.bookings, public.expenses, public.design_numbers
  FROM PUBLIC, anon, authenticated;

DROP POLICY IF EXISTS bookings_delete_with_pin ON public.bookings;
DROP POLICY IF EXISTS expenses_delete_with_pin ON public.expenses;
DROP POLICY IF EXISTS design_numbers_delete ON public.design_numbers;

-- 5. Table-specific Soft Delete & Restore RPCs.
CREATE OR REPLACE FUNCTION public.safe_trash_booking(
  p_booking_id TEXT,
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
  v_row public.bookings%ROWTYPE;
  v_existing RECORD;
  v_now TIMESTAMPTZ := NOW();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  v_staff := NULLIF(BTRIM(p_staff), '');
  IF v_staff IS NULL OR LENGTH(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for deletion';
  END IF;
  IF p_booking_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Booking ID and idempotency key are required';
  END IF;
  v_reason := NULLIF(BTRIM(p_reason), '');
  IF LENGTH(COALESCE(v_reason, '')) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2034', MESSAGE = 'Reason must be at most 500 characters';
  END IF;

  SELECT a.record_id, a.occurred_at INTO v_existing
    FROM private.deletion_audit_log AS a
   WHERE a.module = 'bookings' AND a.action = 'soft_delete' AND a.idempotency_key = p_idempotency_key;
  IF FOUND THEN
    RETURN jsonb_build_object('module', 'bookings', 'record_id', v_existing.record_id, 'deleted_at', v_existing.occurred_at, 'idempotent', TRUE);
  END IF;

  SELECT * INTO v_row FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Booking was not found or is not accessible';
  END IF;
  IF v_row.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053', MESSAGE = 'Booking is already in Trash';
  END IF;

  UPDATE public.bookings
     SET deleted_at = v_now,
         deleted_by = v_staff,
         deletion_reason = v_reason,
         updated_by = v_staff,
         updated_at = v_now
   WHERE id = p_booking_id;

  INSERT INTO private.deletion_audit_log
    (idempotency_key, module, record_id, record_label, action, reason, staff_name, snapshot_json, occurred_at)
  VALUES
    (p_idempotency_key, 'bookings', p_booking_id, v_row.customer || ' · ' || v_row.design, 'soft_delete', v_reason, v_staff, NULL, v_now);

  RETURN jsonb_build_object('module', 'bookings', 'record_id', p_booking_id, 'deleted_at', v_now, 'deleted_by', v_staff);
END;
$function$;

CREATE OR REPLACE FUNCTION public.safe_restore_booking(
  p_booking_id TEXT,
  p_idempotency_key UUID,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_staff TEXT;
  v_row public.bookings%ROWTYPE;
  v_existing RECORD;
  v_now TIMESTAMPTZ := NOW();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  v_staff := NULLIF(BTRIM(p_staff), '');
  IF v_staff IS NULL OR LENGTH(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for restoration';
  END IF;
  IF p_booking_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Booking ID and idempotency key are required';
  END IF;

  SELECT a.record_id, a.occurred_at INTO v_existing
    FROM private.deletion_audit_log AS a
   WHERE a.module = 'bookings' AND a.action = 'restore' AND a.idempotency_key = p_idempotency_key;
  IF FOUND THEN
    RETURN jsonb_build_object('module', 'bookings', 'record_id', v_existing.record_id, 'restored_at', v_existing.occurred_at, 'idempotent', TRUE);
  END IF;

  SELECT * INTO v_row FROM public.bookings WHERE id = p_booking_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Booking was not found or is not accessible';
  END IF;
  IF v_row.deleted_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2054', MESSAGE = 'Booking is not in Trash';
  END IF;

  -- Overlap protection runs automatically inside trg_guard_booking_writes (ERRCODE 23P01).
  UPDATE public.bookings
     SET deleted_at = NULL,
         deleted_by = NULL,
         deletion_reason = NULL,
         updated_by = v_staff,
         updated_at = v_now
   WHERE id = p_booking_id;

  INSERT INTO private.deletion_audit_log
    (idempotency_key, module, record_id, record_label, action, reason, staff_name, snapshot_json, occurred_at)
  VALUES
    (p_idempotency_key, 'bookings', p_booking_id, v_row.customer || ' · ' || v_row.design, 'restore', NULL, v_staff, NULL, v_now);

  RETURN jsonb_build_object('module', 'bookings', 'record_id', p_booking_id, 'restored_at', v_now, 'restored_by', v_staff);
END;
$function$;

CREATE OR REPLACE FUNCTION public.safe_trash_expense(
  p_expense_id TEXT,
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
  v_row public.expenses%ROWTYPE;
  v_existing RECORD;
  v_now TIMESTAMPTZ := NOW();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  v_staff := NULLIF(BTRIM(p_staff), '');
  IF v_staff IS NULL OR LENGTH(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for deletion';
  END IF;
  IF p_expense_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense ID and idempotency key are required';
  END IF;
  v_reason := NULLIF(BTRIM(p_reason), '');
  IF LENGTH(COALESCE(v_reason, '')) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2034', MESSAGE = 'Reason must be at most 500 characters';
  END IF;

  SELECT a.record_id, a.occurred_at INTO v_existing
    FROM private.deletion_audit_log AS a
   WHERE a.module = 'expenses' AND a.action = 'soft_delete' AND a.idempotency_key = p_idempotency_key;
  IF FOUND THEN
    RETURN jsonb_build_object('module', 'expenses', 'record_id', v_existing.record_id, 'deleted_at', v_existing.occurred_at, 'idempotent', TRUE);
  END IF;

  SELECT * INTO v_row FROM public.expenses WHERE id = p_expense_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Expense was not found or is not accessible';
  END IF;
  IF v_row.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053', MESSAGE = 'Expense is already in Trash';
  END IF;

  UPDATE public.expenses
     SET deleted_at = v_now,
         deleted_by = v_staff,
         deletion_reason = v_reason,
         updated_by = v_staff,
         updated_at = v_now
   WHERE id = p_expense_id;

  INSERT INTO private.deletion_audit_log
    (idempotency_key, module, record_id, record_label, action, reason, staff_name, snapshot_json, occurred_at)
  VALUES
    (p_idempotency_key, 'expenses', p_expense_id, v_row.title || ' · ' || v_row.category, 'soft_delete', v_reason, v_staff, NULL, v_now);

  RETURN jsonb_build_object('module', 'expenses', 'record_id', p_expense_id, 'deleted_at', v_now, 'deleted_by', v_staff);
END;
$function$;

CREATE OR REPLACE FUNCTION public.safe_restore_expense(
  p_expense_id TEXT,
  p_idempotency_key UUID,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_staff TEXT;
  v_row public.expenses%ROWTYPE;
  v_existing RECORD;
  v_now TIMESTAMPTZ := NOW();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  v_staff := NULLIF(BTRIM(p_staff), '');
  IF v_staff IS NULL OR LENGTH(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for restoration';
  END IF;
  IF p_expense_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Expense ID and idempotency key are required';
  END IF;

  SELECT a.record_id, a.occurred_at INTO v_existing
    FROM private.deletion_audit_log AS a
   WHERE a.module = 'expenses' AND a.action = 'restore' AND a.idempotency_key = p_idempotency_key;
  IF FOUND THEN
    RETURN jsonb_build_object('module', 'expenses', 'record_id', v_existing.record_id, 'restored_at', v_existing.occurred_at, 'idempotent', TRUE);
  END IF;

  SELECT * INTO v_row FROM public.expenses WHERE id = p_expense_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Expense was not found or is not accessible';
  END IF;
  IF v_row.deleted_at IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2054', MESSAGE = 'Expense is not in Trash';
  END IF;

  UPDATE public.expenses
     SET deleted_at = NULL,
         deleted_by = NULL,
         deletion_reason = NULL,
         updated_by = v_staff,
         updated_at = v_now
   WHERE id = p_expense_id;

  INSERT INTO private.deletion_audit_log
    (idempotency_key, module, record_id, record_label, action, reason, staff_name, snapshot_json, occurred_at)
  VALUES
    (p_idempotency_key, 'expenses', p_expense_id, v_row.title || ' · ' || v_row.category, 'restore', NULL, v_staff, NULL, v_now);

  RETURN jsonb_build_object('module', 'expenses', 'record_id', p_expense_id, 'restored_at', v_now, 'restored_by', v_staff);
END;
$function$;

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
  v_now TIMESTAMPTZ := NOW();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  v_staff := NULLIF(BTRIM(p_staff), '');
  IF v_staff IS NULL OR LENGTH(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for deletion';
  END IF;
  IF p_design_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Design ID and idempotency key are required';
  END IF;
  v_reason := NULLIF(BTRIM(p_reason), '');
  IF LENGTH(COALESCE(v_reason, '')) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2034', MESSAGE = 'Reason must be at most 500 characters';
  END IF;

  SELECT a.record_id, a.occurred_at INTO v_existing
    FROM private.deletion_audit_log AS a
   WHERE a.module = 'design_numbers' AND a.action = 'soft_delete' AND a.idempotency_key = p_idempotency_key;
  IF FOUND THEN
    RETURN jsonb_build_object('module', 'design_numbers', 'record_id', v_existing.record_id, 'deleted_at', v_existing.occurred_at, 'idempotent', TRUE);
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
         deletion_reason = v_reason
   WHERE id = p_design_id;

  INSERT INTO private.deletion_audit_log
    (idempotency_key, module, record_id, record_label, action, reason, staff_name, snapshot_json, occurred_at)
  VALUES
    (p_idempotency_key, 'design_numbers', p_design_id::TEXT, v_row.category || ' ' || v_row.design_number, 'soft_delete', v_reason, v_staff, NULL, v_now);

  RETURN jsonb_build_object('module', 'design_numbers', 'record_id', p_design_id::TEXT, 'deleted_at', v_now, 'deleted_by', v_staff);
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
  v_now TIMESTAMPTZ := NOW();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  v_staff := NULLIF(BTRIM(p_staff), '');
  IF v_staff IS NULL OR LENGTH(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required for restoration';
  END IF;
  IF p_design_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Design ID and idempotency key are required';
  END IF;

  SELECT a.record_id, a.occurred_at INTO v_existing
    FROM private.deletion_audit_log AS a
   WHERE a.module = 'design_numbers' AND a.action = 'restore' AND a.idempotency_key = p_idempotency_key;
  IF FOUND THEN
    RETURN jsonb_build_object('module', 'design_numbers', 'record_id', v_existing.record_id, 'restored_at', v_existing.occurred_at, 'idempotent', TRUE);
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
         deletion_reason = NULL
   WHERE id = p_design_id;

  INSERT INTO private.deletion_audit_log
    (idempotency_key, module, record_id, record_label, action, reason, staff_name, snapshot_json, occurred_at)
  VALUES
    (p_idempotency_key, 'design_numbers', p_design_id::TEXT, v_row.category || ' ' || v_row.design_number, 'restore', NULL, v_staff, NULL, v_now);

  RETURN jsonb_build_object('module', 'design_numbers', 'record_id', p_design_id::TEXT, 'restored_at', v_now, 'restored_by', v_staff);
END;
$function$;

-- 6. Restricted Admin-Only Permanent Delete (hard-blocks bookings with any financial history).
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
  v_has_fin_log BOOLEAN;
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

  SELECT a.record_id, a.occurred_at INTO v_existing
    FROM private.deletion_audit_log AS a
   WHERE a.module = v_module AND a.action = 'permanent_delete' AND a.idempotency_key = p_idempotency_key;
  IF FOUND THEN
    RETURN jsonb_build_object('module', v_module, 'record_id', v_existing.record_id, 'deleted_at', v_existing.occurred_at, 'idempotent', TRUE);
  END IF;

  IF v_module = 'bookings' THEN
    SELECT * INTO v_booking FROM public.bookings WHERE id = p_record_id FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Booking was not found or is not accessible';
    END IF;
    IF v_booking.deleted_at IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = 'P2051', MESSAGE = 'Move the booking to Trash before permanently deleting it';
    END IF;

    SELECT EXISTS (
      SELECT 1
        FROM jsonb_array_elements(COALESCE(v_booking.payment_log, '[]'::jsonb)) AS elem
       WHERE elem->>'type' IN ('advance', 'balance', 'refund', 'refund_adjustment')
    ) INTO v_has_fin_log;

    IF v_has_fin_log
       OR COALESCE(v_booking.advance, 0) > 0
       OR COALESCE(v_booking.gpay_paid, 0) > 0
       OR COALESCE(v_booking.cash_paid, 0) > 0
       OR COALESCE(v_booking.deposit_refunded, 0) > 0
       OR EXISTS (SELECT 1 FROM public.refund_idempotency WHERE booking_id = p_record_id)
       OR EXISTS (SELECT 1 FROM private.refund_adjustment_idempotency WHERE booking_id = p_record_id)
       OR EXISTS (
         SELECT 1 FROM public.payment_idempotency
          WHERE booking_id = p_record_id
            AND operation_type IN ('advance', 'collect', 'refund')
       ) THEN
      RAISE EXCEPTION USING ERRCODE = 'P2052',
        MESSAGE = 'Bookings with payment or refund history cannot be permanently deleted. Keep them in Trash to preserve financial audit records.';
    END IF;

    INSERT INTO private.deletion_audit_log
      (idempotency_key, module, record_id, record_label, action, reason, staff_name, snapshot_json, occurred_at)
    VALUES
      (p_idempotency_key, 'bookings', p_record_id, v_booking.customer || ' · ' || v_booking.design, 'permanent_delete', v_reason, v_staff, to_jsonb(v_booking), v_now);

    -- Remove only non-financial creation-idempotency stub so FK allows deleting an empty mistake booking.
    DELETE FROM public.payment_idempotency
     WHERE booking_id = p_record_id
       AND operation_type = 'booking';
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
  END IF;

  RETURN jsonb_build_object('module', v_module, 'record_id', p_record_id, 'deleted_at', v_now, 'deleted_by', v_staff);
END;
$function$;

-- 7. Function execution grants (revoked from PUBLIC first).
REVOKE ALL ON FUNCTION public.safe_trash_booking(TEXT, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_trash_booking(TEXT, TEXT, UUID, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_restore_booking(TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_restore_booking(TEXT, UUID, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_trash_expense(TEXT, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_trash_expense(TEXT, TEXT, UUID, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_restore_expense(TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_restore_expense(TEXT, UUID, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_trash_design(UUID, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_trash_design(UUID, TEXT, UUID, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_restore_design(UUID, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_restore_design(UUID, UUID, TEXT) TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_permanent_delete_record(TEXT, TEXT, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_permanent_delete_record(TEXT, TEXT, TEXT, UUID, TEXT) TO anon, authenticated, service_role;

COMMIT;
