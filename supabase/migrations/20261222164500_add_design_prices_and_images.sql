-- House of Aarvi CRM — Design Management Prices & Images (Phase 1 Local Draft)
-- STATUS: LOCAL DRAFT ONLY — DO NOT APPLY TO PRODUCTION WITHOUT EXPLICIT OWNER APPROVAL.
--
-- Scope:
--   1. Adds nullable rent_price, buy_price, image_path, note, updated_by, updated_at to public.design_numbers.
--   2. Adds non-negative price CHECK constraints, safe image_path CHECK, and note length CHECK.
--   3. Creates private Storage bucket 'design-images' (public = FALSE, 5 MB limit, JPEG/PNG/WebP).
--   4. Adds CRM-PIN-gated RLS policies on storage.objects scoped strictly to bucket_id = 'design-images'.
--   5. Adds PIN-gated SECURITY DEFINER RPCs public.safe_create_design() and public.safe_update_design().
--   6. Preserves all existing design records, Trash/Restore RPCs, and bookings/payments untouched.
--
-- Direct table UPDATE policy is intentionally NOT added; updates happen strictly via safe_update_design().
-- Direct DELETE remains revoked from anon/authenticated (Trash/Restore workflow preserved).

BEGIN;

DO $$
BEGIN
  IF to_regclass('public.design_numbers') IS NULL THEN
    RAISE EXCEPTION 'Required table public.design_numbers does not exist';
  END IF;
  IF to_regprocedure('private.has_valid_crm_pin()') IS NULL THEN
    RAISE EXCEPTION 'Required helper function private.has_valid_crm_pin() does not exist';
  END IF;
  IF to_regclass('storage.buckets') IS NULL OR to_regclass('storage.objects') IS NULL THEN
    RAISE EXCEPTION 'Required Supabase Storage tables (storage.buckets / storage.objects) do not exist';
  END IF;
  IF to_regprocedure('private.has_valid_admin_pin()') IS NULL THEN
    RAISE EXCEPTION 'Required helper function private.has_valid_admin_pin() does not exist';
  END IF;
  IF to_regclass('private.deletion_audit_log') IS NULL THEN
    RAISE EXCEPTION 'Required table private.deletion_audit_log does not exist';
  END IF;
  IF to_regprocedure('public.safe_permanent_delete_record(text,text,text,uuid,text)') IS NULL THEN
    RAISE EXCEPTION 'Required function public.safe_permanent_delete_record(text,text,text,uuid,text) does not exist';
  END IF;
END;
$$;

-- 1. Add nullable columns (existing rows remain untouched with NULL values)
ALTER TABLE public.design_numbers
  ADD COLUMN IF NOT EXISTS rent_price NUMERIC(12,2),
  ADD COLUMN IF NOT EXISTS buy_price NUMERIC(12,2),
  ADD COLUMN IF NOT EXISTS image_path TEXT,
  ADD COLUMN IF NOT EXISTS note TEXT,
  ADD COLUMN IF NOT EXISTS updated_by TEXT,
  ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ;

-- 2. Non-negative price & safe storage path constraints (idempotent)
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.design_numbers'::regclass
       AND conname = 'design_numbers_rent_price_check'
  ) THEN
    ALTER TABLE public.design_numbers
      ADD CONSTRAINT design_numbers_rent_price_check
      CHECK (rent_price IS NULL OR rent_price >= 0);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.design_numbers'::regclass
       AND conname = 'design_numbers_buy_price_check'
  ) THEN
    ALTER TABLE public.design_numbers
      ADD CONSTRAINT design_numbers_buy_price_check
      CHECK (buy_price IS NULL OR buy_price >= 0);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.design_numbers'::regclass
       AND conname = 'design_numbers_image_path_check'
  ) THEN
    ALTER TABLE public.design_numbers
      ADD CONSTRAINT design_numbers_image_path_check
      CHECK (
        image_path IS NULL
        OR (
          pg_catalog.length(pg_catalog.btrim(image_path)) > 0
          AND pg_catalog.strpos(image_path, '..') = 0
          AND pg_catalog.left(image_path, 1) <> '/'
          AND pg_catalog.strpos(image_path, E'\\') = 0
          AND image_path ~* '^(saree|choli|navratri|other)/[a-z0-9_-]+\.(jpg|jpeg|png|webp)$'
        )
      );
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.design_numbers'::regclass
       AND conname = 'design_numbers_note_length_check'
  ) THEN
    ALTER TABLE public.design_numbers
      ADD CONSTRAINT design_numbers_note_length_check
      CHECK (note IS NULL OR pg_catalog.length(note) <= 500);
  END IF;
END;
$$;

-- 3. Private Storage bucket for outfit images (unauthenticated public access blocked)
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
  'design-images',
  'design-images',
  FALSE,
  5242880,
  ARRAY['image/jpeg', 'image/png', 'image/webp']
)
ON CONFLICT (id) DO UPDATE
SET public = EXCLUDED.public,
    file_size_limit = EXCLUDED.file_size_limit,
    allowed_mime_types = EXCLUDED.allowed_mime_types;

-- 4. CRM-PIN-gated storage.objects policies scoped strictly to bucket_id = 'design-images'
DROP POLICY IF EXISTS design_images_select ON storage.objects;
CREATE POLICY design_images_select
  ON storage.objects
  FOR SELECT
  TO anon, authenticated
  USING (
    bucket_id = 'design-images'
    AND (SELECT private.has_valid_crm_pin())
  );

DROP POLICY IF EXISTS design_images_insert ON storage.objects;
CREATE POLICY design_images_insert
  ON storage.objects
  FOR INSERT
  TO anon, authenticated
  WITH CHECK (
    bucket_id = 'design-images'
    AND (SELECT private.has_valid_crm_pin())
    AND name ~* '^(saree|choli|navratri|other)/[a-z0-9_-]+\.(jpg|jpeg|png|webp)$'
  );

DROP POLICY IF EXISTS design_images_update ON storage.objects;
CREATE POLICY design_images_update
  ON storage.objects
  FOR UPDATE
  TO anon, authenticated
  USING (
    bucket_id = 'design-images'
    AND (SELECT private.has_valid_crm_pin())
    AND NOT EXISTS (
      SELECT 1
        FROM public.design_numbers AS d
       WHERE d.image_path = storage.objects.name
    )
  )
  WITH CHECK (
    bucket_id = 'design-images'
    AND (SELECT private.has_valid_crm_pin())
    AND name ~* '^(saree|choli|navratri|other)/[a-z0-9_-]+\.(jpg|jpeg|png|webp)$'
    AND NOT EXISTS (
      SELECT 1
        FROM public.design_numbers AS d
       WHERE d.image_path = storage.objects.name
    )
  );

DROP POLICY IF EXISTS design_images_delete ON storage.objects;
CREATE POLICY design_images_delete
  ON storage.objects
  FOR DELETE
  TO anon, authenticated
  USING (
    bucket_id = 'design-images'
    AND (SELECT private.has_valid_crm_pin())
    AND NOT EXISTS (
      SELECT 1
        FROM public.design_numbers AS d
       WHERE d.image_path = storage.objects.name
    )
  );

-- 5. Secure create design RPC (keeps existing PIN/attribution architecture)
CREATE OR REPLACE FUNCTION public.safe_create_design(
  p_category TEXT,
  p_design_number TEXT,
  p_rent_price NUMERIC DEFAULT NULL,
  p_buy_price NUMERIC DEFAULT NULL,
  p_image_path TEXT DEFAULT NULL,
  p_note TEXT DEFAULT NULL,
  p_staff TEXT DEFAULT NULL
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
  v_img TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_image_path, '')), '');
  v_note TEXT := NULLIF(pg_catalog.btrim(COALESCE(p_note, '')), '');
  v_rent NUMERIC(12,2);
  v_buy NUMERIC(12,2);
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_dup public.design_numbers%ROWTYPE;
  v_row public.design_numbers%ROWTYPE;
BEGIN
  IF NOT (SELECT private.has_valid_crm_pin()) THEN
    RAISE EXCEPTION USING ERRCODE = '42501', MESSAGE = 'A valid CRM PIN is required';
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
  IF v_img IS NOT NULL AND (
    pg_catalog.strpos(v_img, '..') > 0
    OR pg_catalog.left(v_img, 1) = '/'
    OR pg_catalog.strpos(v_img, E'\\') > 0
    OR v_img !~* '^(saree|choli|navratri|other)/[a-z0-9_-]+\.(jpg|jpeg|png|webp)$'
  ) THEN
    RAISE EXCEPTION USING ERRCODE = 'P2063', MESSAGE = 'Invalid image storage path';
  END IF;

  SELECT * INTO v_dup
    FROM public.design_numbers
   WHERE category = v_cat AND design_number = v_num;
  IF FOUND THEN
    IF v_dup.deleted_at IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE = 'P2064', MESSAGE = 'This design number is currently in Trash. Restore it instead.';
    ELSE
      RAISE EXCEPTION USING ERRCODE = '23505', MESSAGE = 'This design number already exists in this category.';
    END IF;
  END IF;

  INSERT INTO public.design_numbers (
    category, design_number, rent_price, buy_price, image_path, note,
    created_by, created_at, updated_by, updated_at
  ) VALUES (
    v_cat, v_num, v_rent, v_buy, v_img, v_note,
    v_staff, v_now, v_staff, v_now
  )
  RETURNING * INTO v_row;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_row.id,
    'category', v_row.category,
    'design_number', v_row.design_number,
    'rent_price', v_row.rent_price,
    'buy_price', v_row.buy_price,
    'image_path', v_row.image_path,
    'note', v_row.note,
    'created_by', v_row.created_by,
    'created_at', v_row.created_at,
    'updated_by', v_row.updated_by,
    'updated_at', v_row.updated_at
  );
END;
$$;

-- 6. Secure update design RPC (returns previous_image_path for safe post-commit cleanup)
CREATE OR REPLACE FUNCTION public.safe_update_design(
  p_design_id UUID,
  p_category TEXT,
  p_design_number TEXT,
  p_rent_price NUMERIC DEFAULT NULL,
  p_buy_price NUMERIC DEFAULT NULL,
  p_image_path TEXT DEFAULT NULL,
  p_clear_image BOOLEAN DEFAULT FALSE,
  p_note TEXT DEFAULT NULL,
  p_staff TEXT DEFAULT NULL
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

  SELECT * INTO v_row
    FROM public.design_numbers
   WHERE id = p_design_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Design number was not found';
  END IF;
  IF v_row.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053', MESSAGE = 'Design number is in Trash. Restore it before editing.';
  END IF;

  IF v_row.category <> v_cat OR v_row.design_number <> v_num THEN
    SELECT * INTO v_dup
      FROM public.design_numbers
     WHERE category = v_cat
       AND design_number = v_num
       AND id <> p_design_id;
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
    IF v_row.image_path IS NOT NULL THEN
      v_prev_img := v_row.image_path;
    END IF;
  ELSIF v_img_arg IS NOT NULL THEN
    v_new_img := v_img_arg;
    IF v_row.image_path IS NOT NULL AND v_row.image_path <> v_img_arg THEN
      v_prev_img := v_row.image_path;
    END IF;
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

REVOKE ALL ON FUNCTION public.safe_create_design(TEXT, TEXT, NUMERIC, NUMERIC, TEXT, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_create_design(TEXT, TEXT, NUMERIC, NUMERIC, TEXT, TEXT, TEXT)
  TO anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.safe_update_design(UUID, TEXT, TEXT, NUMERIC, NUMERIC, TEXT, BOOLEAN, TEXT, TEXT)
  FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_update_design(UUID, TEXT, TEXT, NUMERIC, NUMERIC, TEXT, BOOLEAN, TEXT, TEXT)
  TO anon, authenticated, service_role;

-- 7. Update permanent delete RPC to return unreferenced design image_path for post-commit
--    Storage API cleanup (preserves Admin PIN verification, CRM PIN check, idempotency,
--    full immutable audit snapshot including image_path, and bookings/expenses logic verbatim).
--    Storage objects are never deleted inside SQL (respects storage.protect_delete() and
--    guarantees trashed design images are never lost if permanent deletion fails).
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
