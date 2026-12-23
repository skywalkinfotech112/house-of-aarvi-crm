-- House of Aarvi CRM — Work Reminders (Today's Work & Booking Entry Integration)
-- STATUS: LOCAL DRAFT ONLY — DO NOT APPLY TO PRODUCTION WITHOUT EXPLICIT OWNER APPROVAL.
--
-- Scope:
--   1. Adds public.reminders for standalone and booking-linked staff reminders
--      (independent from Return Reminders, which remain derived from bookings.return_date).
--   2. Enables RLS with CRM-PIN-gated SELECT only; direct INSERT/UPDATE/DELETE are revoked.
--   3. Adds partial unique index enforcing at most ONE pending reminder per booking
--      so repeated saves or retries cannot create duplicate active booking reminders.
--   4. Adds PIN-gated SECURITY DEFINER RPCs:
--      - public.safe_save_reminder()
--      - public.safe_set_reminder_status()
--   5. Keeps all existing bookings, payments, refunds, expenses, designs, and Trash untouched.

BEGIN;

DO $$
BEGIN
  IF to_regclass('public.bookings') IS NULL THEN
    RAISE EXCEPTION 'Required table public.bookings does not exist';
  END IF;
  IF to_regprocedure('private.has_valid_crm_pin()') IS NULL THEN
    RAISE EXCEPTION 'Required helper function private.has_valid_crm_pin() does not exist';
  END IF;
END;
$$;

-- 1. Shared reminders table (booking_id NULL = standalone; non-null = linked to booking)
CREATE TABLE IF NOT EXISTS public.reminders (
  id UUID PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  booking_id TEXT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  reminder_date DATE NOT NULL,
  reminder_time TIME NOT NULL,
  note TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'pending',
  idempotency_key UUID NULL UNIQUE,
  created_by TEXT NOT NULL,
  updated_by TEXT NOT NULL,
  completed_by TEXT NULL,
  completed_at TIMESTAMPTZ NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT reminders_note_check CHECK (
    pg_catalog.length(pg_catalog.btrim(note)) > 0
    AND pg_catalog.length(note) <= 500
  ),
  CONSTRAINT reminders_status_check CHECK (
    status IN ('pending', 'completed', 'cancelled')
  ),
  CONSTRAINT reminders_time_check CHECK (
    reminder_time < TIME '24:00:00'
  ),
  CONSTRAINT reminders_created_by_check CHECK (
    pg_catalog.length(pg_catalog.btrim(created_by)) > 0
    AND pg_catalog.length(created_by) <= 80
  ),
  CONSTRAINT reminders_updated_by_check CHECK (
    pg_catalog.length(pg_catalog.btrim(updated_by)) > 0
    AND pg_catalog.length(updated_by) <= 80
  )
);

-- Ensure time upper-bound constraint exists when re-running on an already-created local table
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.reminders'::regclass
       AND conname = 'reminders_time_check'
  ) THEN
    ALTER TABLE public.reminders
      ADD CONSTRAINT reminders_time_check CHECK (reminder_time < TIME '24:00:00');
  END IF;
END;
$$;

-- At most one active pending reminder per booking (prevents duplicates on repeated saves)
CREATE UNIQUE INDEX IF NOT EXISTS reminders_one_pending_per_booking_idx
  ON public.reminders (booking_id)
  WHERE booking_id IS NOT NULL AND status = 'pending';

-- Fast lookup for Today's Work (pending overdue + today reminders)
CREATE INDEX IF NOT EXISTS reminders_pending_due_idx
  ON public.reminders (reminder_date, reminder_time)
  WHERE status = 'pending';

-- Fast lookup for Booking Entry panel
CREATE INDEX IF NOT EXISTS reminders_booking_id_idx
  ON public.reminders (booking_id, created_at DESC)
  WHERE booking_id IS NOT NULL;

-- 2. Strict RLS: CRM-PIN-gated SELECT only; writes exclusively via RPCs
ALTER TABLE public.reminders ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.reminders FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.reminders TO anon, authenticated;

DROP POLICY IF EXISTS reminders_select_with_pin ON public.reminders;
CREATE POLICY reminders_select_with_pin
  ON public.reminders
  FOR SELECT
  TO anon, authenticated
  USING ((SELECT private.has_valid_crm_pin()));

-- Drop previous 7-arg signature so PostgREST sees a single unambiguous function
-- (p_expected_updated_at defaults to NULL so both 7-arg and 8-arg RPC calls work).
DROP FUNCTION IF EXISTS public.safe_save_reminder(UUID, TEXT, DATE, TIME, TEXT, UUID, TEXT);

-- 3. Create or update a standalone / booking-linked reminder
CREATE OR REPLACE FUNCTION public.safe_save_reminder(
  p_reminder_id UUID DEFAULT NULL,
  p_booking_id TEXT DEFAULT NULL,
  p_reminder_date DATE DEFAULT NULL,
  p_reminder_time TIME DEFAULT NULL,
  p_note TEXT DEFAULT NULL,
  p_idempotency_key UUID DEFAULT NULL,
  p_staff TEXT DEFAULT NULL,
  p_expected_updated_at TIMESTAMPTZ DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_booking_id TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_booking_id, '')), '');
  v_note TEXT := pg_catalog.btrim(COALESCE(p_note, ''));
  v_staff TEXT := pg_catalog.btrim(COALESCE(p_staff, ''));
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_bk_id TEXT;
  v_booking public.bookings%ROWTYPE;
  v_row public.reminders%ROWTYPE;
  v_idem_hit public.reminders%ROWTYPE;
BEGIN
  IF NOT (SELECT private.has_valid_crm_pin()) THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  IF v_staff = '' THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required';
  END IF;
  IF pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name exceeds the allowed length';
  END IF;
  IF p_reminder_date IS NULL OR p_reminder_time IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2070', MESSAGE = 'Reminder date and time are required';
  END IF;
  IF p_reminder_time >= TIME '24:00:00' THEN
    RAISE EXCEPTION USING ERRCODE = 'P2070', MESSAGE = 'Reminder time must be between 00:00 and 23:59';
  END IF;
  IF v_note = '' OR pg_catalog.length(v_note) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2071', MESSAGE = 'Reminder note must be 1 to 500 characters';
  END IF;

  -- Consistent lock order across all reminder RPCs:
  -- 1) idempotency-key advisory lock, 2) parent bookings row, 3) reminders row.
  IF p_reminder_id IS NULL AND p_idempotency_key IS NOT NULL THEN
    PERFORM pg_catalog.pg_advisory_xact_lock(
      pg_catalog.hashtext('safe_save_reminder_key:' || p_idempotency_key::TEXT)
    );
  END IF;

  IF p_reminder_id IS NOT NULL THEN
    SELECT booking_id INTO v_bk_id
      FROM public.reminders
     WHERE id = p_reminder_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Reminder was not found';
    END IF;
    IF v_bk_id IS NOT NULL THEN
      SELECT * INTO v_booking
        FROM public.bookings
       WHERE id = v_bk_id
       FOR UPDATE;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Linked booking was not found';
      END IF;
      IF v_booking.deleted_at IS NOT NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'P2053', MESSAGE = 'Restore this booking from Trash before editing its reminder';
      END IF;
    END IF;

    SELECT * INTO v_row
      FROM public.reminders
     WHERE id = p_reminder_id
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Reminder was not found';
    END IF;
    IF v_booking_id IS NOT NULL AND v_row.booking_id IS DISTINCT FROM v_booking_id THEN
      RAISE EXCEPTION USING ERRCODE = 'P2074', MESSAGE = 'Cannot relink an existing reminder to a different booking';
    END IF;
    IF v_row.status <> 'pending' THEN
      RAISE EXCEPTION USING ERRCODE = 'P2075', MESSAGE = 'Only pending reminders can be edited';
    END IF;
    IF p_expected_updated_at IS NOT NULL AND v_row.updated_at IS DISTINCT FROM p_expected_updated_at THEN
      RAISE EXCEPTION USING ERRCODE = 'P2076', MESSAGE = 'This reminder was updated in another session. Refresh and try again.';
    END IF;

    UPDATE public.reminders
       SET reminder_date = p_reminder_date,
           reminder_time = p_reminder_time,
           note = v_note,
           updated_by = v_staff,
           updated_at = v_now
     WHERE id = p_reminder_id
     RETURNING * INTO v_row;
  ELSE
    IF v_booking_id IS NOT NULL THEN
      SELECT * INTO v_booking
        FROM public.bookings
       WHERE id = v_booking_id
       FOR UPDATE;
    END IF;

    IF p_idempotency_key IS NOT NULL THEN
      SELECT * INTO v_idem_hit
        FROM public.reminders
       WHERE idempotency_key = p_idempotency_key;
      IF FOUND THEN
        IF v_idem_hit.booking_id IS DISTINCT FROM v_booking_id
           OR v_idem_hit.reminder_date <> p_reminder_date
           OR v_idem_hit.reminder_time <> p_reminder_time
           OR v_idem_hit.note <> v_note THEN
          RAISE EXCEPTION USING ERRCODE = 'P2013', MESSAGE = 'Idempotency key was already used with a different reminder payload';
        END IF;
        RETURN pg_catalog.jsonb_build_object(
          'id', v_idem_hit.id,
          'booking_id', v_idem_hit.booking_id,
          'reminder_date', v_idem_hit.reminder_date,
          'reminder_time', pg_catalog.to_char(v_idem_hit.reminder_time, 'HH24:MI'),
          'note', v_idem_hit.note,
          'status', v_idem_hit.status,
          'created_by', v_idem_hit.created_by,
          'updated_by', v_idem_hit.updated_by,
          'completed_by', v_idem_hit.completed_by,
          'completed_at', v_idem_hit.completed_at,
          'created_at', v_idem_hit.created_at,
          'updated_at', v_idem_hit.updated_at,
          'idempotent', TRUE
        );
      END IF;
    END IF;

    IF v_booking_id IS NOT NULL THEN
      IF v_booking.id IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Linked booking was not found';
      END IF;
      IF v_booking.deleted_at IS NOT NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'P2053', MESSAGE = 'Restore this booking from Trash before adding a reminder';
      END IF;

      -- Fail cleanly instead of silently overwriting another active pending reminder
      PERFORM 1
         FROM public.reminders
        WHERE booking_id = v_booking_id
          AND status = 'pending';
      IF FOUND THEN
        RAISE EXCEPTION USING ERRCODE = 'P2073', MESSAGE = 'Another pending reminder already exists for this booking';
      END IF;

      INSERT INTO public.reminders (
        booking_id, reminder_date, reminder_time, note, status,
        idempotency_key, created_by, updated_by, created_at, updated_at
      ) VALUES (
        v_booking_id, p_reminder_date, p_reminder_time, v_note, 'pending',
        p_idempotency_key, v_staff, v_staff, v_now, v_now
      )
      RETURNING * INTO v_row;
    ELSE
      INSERT INTO public.reminders (
        booking_id, reminder_date, reminder_time, note, status,
        idempotency_key, created_by, updated_by, created_at, updated_at
      ) VALUES (
        NULL, p_reminder_date, p_reminder_time, v_note, 'pending',
        p_idempotency_key, v_staff, v_staff, v_now, v_now
      )
      RETURNING * INTO v_row;
    END IF;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_row.id,
    'booking_id', v_row.booking_id,
    'reminder_date', v_row.reminder_date,
    'reminder_time', pg_catalog.to_char(v_row.reminder_time, 'HH24:MI'),
    'note', v_row.note,
    'status', v_row.status,
    'created_by', v_row.created_by,
    'updated_by', v_row.updated_by,
    'completed_by', v_row.completed_by,
    'completed_at', v_row.completed_at,
    'created_at', v_row.created_at,
    'updated_at', v_row.updated_at
  );
END;
$$;

-- 4. Change reminder status (pending / completed / cancelled)
CREATE OR REPLACE FUNCTION public.safe_set_reminder_status(
  p_reminder_id UUID,
  p_status TEXT,
  p_staff TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_status TEXT := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_status, '')));
  v_staff TEXT := pg_catalog.btrim(COALESCE(p_staff, ''));
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_bk_id TEXT;
  v_booking public.bookings%ROWTYPE;
  v_row public.reminders%ROWTYPE;
BEGIN
  IF NOT (SELECT private.has_valid_crm_pin()) THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  IF v_staff = '' THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required';
  END IF;
  IF pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name exceeds the allowed length';
  END IF;
  IF p_reminder_id IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Reminder ID is required';
  END IF;
  IF v_status NOT IN ('pending', 'completed', 'cancelled') THEN
    RAISE EXCEPTION USING ERRCODE = 'P2072', MESSAGE = 'Invalid reminder status';
  END IF;

  -- Same lock order as safe_save_reminder(): parent booking row, then reminder row.
  SELECT booking_id INTO v_bk_id
    FROM public.reminders
   WHERE id = p_reminder_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Reminder was not found';
  END IF;
  IF v_bk_id IS NOT NULL THEN
    SELECT * INTO v_booking
      FROM public.bookings
     WHERE id = v_bk_id
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Linked booking was not found';
    END IF;
    IF v_booking.deleted_at IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE = 'P2053', MESSAGE = 'Restore this booking from Trash before updating its reminder';
    END IF;
  END IF;

  SELECT * INTO v_row
    FROM public.reminders
   WHERE id = p_reminder_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Reminder was not found';
  END IF;

  IF v_row.status = v_status THEN
    RETURN pg_catalog.jsonb_build_object(
      'id', v_row.id,
      'booking_id', v_row.booking_id,
      'reminder_date', v_row.reminder_date,
      'reminder_time', pg_catalog.to_char(v_row.reminder_time, 'HH24:MI'),
      'note', v_row.note,
      'status', v_row.status,
      'created_by', v_row.created_by,
      'updated_by', v_row.updated_by,
      'completed_by', v_row.completed_by,
      'completed_at', v_row.completed_at,
      'created_at', v_row.created_at,
      'updated_at', v_row.updated_at,
      'idempotent', TRUE
    );
  END IF;

  IF v_status = 'pending' AND v_row.booking_id IS NOT NULL AND v_row.status <> 'pending' THEN
    PERFORM 1
       FROM public.reminders
      WHERE booking_id = v_row.booking_id
        AND status = 'pending'
        AND id <> p_reminder_id;
    IF FOUND THEN
      RAISE EXCEPTION USING ERRCODE = 'P2073', MESSAGE = 'Another pending reminder already exists for this booking';
    END IF;
  END IF;

  UPDATE public.reminders
     SET status = v_status,
         updated_by = v_staff,
         updated_at = v_now,
         completed_by = CASE WHEN v_status = 'completed' THEN v_staff ELSE NULL END,
         completed_at = CASE WHEN v_status = 'completed' THEN v_now ELSE NULL END
   WHERE id = p_reminder_id
   RETURNING * INTO v_row;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_row.id,
    'booking_id', v_row.booking_id,
    'reminder_date', v_row.reminder_date,
    'reminder_time', pg_catalog.to_char(v_row.reminder_time, 'HH24:MI'),
    'note', v_row.note,
    'status', v_row.status,
    'created_by', v_row.created_by,
    'updated_by', v_row.updated_by,
    'completed_by', v_row.completed_by,
    'completed_at', v_row.completed_at,
    'created_at', v_row.created_at,
    'updated_at', v_row.updated_at
  );
END;
$$;

REVOKE ALL ON FUNCTION public.safe_save_reminder(UUID, TEXT, DATE, TIME, TEXT, UUID, TEXT, TIMESTAMPTZ)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_save_reminder(UUID, TEXT, DATE, TIME, TEXT, UUID, TEXT, TIMESTAMPTZ)
  TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_set_reminder_status(UUID, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_set_reminder_status(UUID, TEXT, TEXT)
  TO anon, authenticated, service_role;

-- 5. Preserve linked reminder rows inside private.deletion_audit_log before ON DELETE CASCADE
--    removes them on permanent booking deletion (preserves design_numbers image_path cleanup verbatim).
DO $$
BEGIN
  IF to_regprocedure('private.has_valid_admin_pin()') IS NULL THEN
    RAISE EXCEPTION 'Required helper function private.has_valid_admin_pin() does not exist';
  END IF;
  IF to_regclass('private.deletion_audit_log') IS NULL THEN
    RAISE EXCEPTION 'Required table private.deletion_audit_log does not exist';
  END IF;
  IF NOT EXISTS (
    SELECT 1
      FROM information_schema.columns
     WHERE table_schema = 'public'
       AND table_name = 'design_numbers'
       AND column_name = 'image_path'
  ) THEN
    RAISE EXCEPTION 'Required column public.design_numbers.image_path is missing. Apply 20261222164500_add_design_prices_and_images before 20261223003000_add_work_reminders.';
  END IF;
END;
$$;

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

REVOKE ALL ON FUNCTION public.safe_permanent_delete_record(TEXT, TEXT, TEXT, UUID, TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_permanent_delete_record(TEXT, TEXT, TEXT, UUID, TEXT)
  TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
