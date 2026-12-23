-- Remove reminder_time from public.reminders and reminder RPCs

DROP INDEX IF EXISTS public.reminders_pending_due_idx;

ALTER TABLE public.reminders
  DROP CONSTRAINT IF EXISTS reminders_time_check;

ALTER TABLE public.reminders
  DROP COLUMN IF EXISTS reminder_time;

CREATE INDEX IF NOT EXISTS reminders_pending_due_idx
  ON public.reminders (reminder_date)
  WHERE status = 'pending';

DROP FUNCTION IF EXISTS public.safe_save_reminder(UUID, TEXT, DATE, TIME, TEXT, UUID, TEXT, TIMESTAMPTZ);

CREATE OR REPLACE FUNCTION public.safe_save_reminder(
  p_reminder_id UUID DEFAULT NULL,
  p_booking_id TEXT DEFAULT NULL,
  p_reminder_date DATE DEFAULT NULL,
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
  IF p_reminder_date IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2070', MESSAGE = 'Reminder date is required';
  END IF;
  IF v_note = '' OR pg_catalog.length(v_note) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2071', MESSAGE = 'Reminder note must be 1 to 500 characters';
  END IF;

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
           OR v_idem_hit.note <> v_note THEN
          RAISE EXCEPTION USING ERRCODE = 'P2013', MESSAGE = 'Idempotency key was already used with a different reminder payload';
        END IF;
        RETURN pg_catalog.jsonb_build_object(
          'id', v_idem_hit.id,
          'booking_id', v_idem_hit.booking_id,
          'reminder_date', v_idem_hit.reminder_date,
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

      PERFORM 1
         FROM public.reminders
        WHERE booking_id = v_booking_id
          AND status = 'pending';
      IF FOUND THEN
        RAISE EXCEPTION USING ERRCODE = 'P2073', MESSAGE = 'Another pending reminder already exists for this booking';
      END IF;

      INSERT INTO public.reminders (
        booking_id, reminder_date, note, status,
        idempotency_key, created_by, updated_by, created_at, updated_at
      ) VALUES (
        v_booking_id, p_reminder_date, v_note, 'pending',
        p_idempotency_key, v_staff, v_staff, v_now, v_now
      )
      RETURNING * INTO v_row;
    ELSE
      INSERT INTO public.reminders (
        booking_id, reminder_date, note, status,
        idempotency_key, created_by, updated_by, created_at, updated_at
      ) VALUES (
        NULL, p_reminder_date, v_note, 'pending',
        p_idempotency_key, v_staff, v_staff, v_now, v_now
      )
      RETURNING * INTO v_row;
    END IF;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_row.id,
    'booking_id', v_row.booking_id,
    'reminder_date', v_row.reminder_date,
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

REVOKE ALL ON FUNCTION public.safe_save_reminder(UUID, TEXT, DATE, TEXT, UUID, TEXT, TIMESTAMPTZ)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_save_reminder(UUID, TEXT, DATE, TEXT, UUID, TEXT, TIMESTAMPTZ)
  TO anon, authenticated, service_role;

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

REVOKE ALL ON FUNCTION public.safe_set_reminder_status(UUID, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_set_reminder_status(UUID, TEXT, TEXT)
  TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';
