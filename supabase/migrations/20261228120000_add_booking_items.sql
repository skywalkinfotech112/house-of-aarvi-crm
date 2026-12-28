-- House of Aarvi CRM — Multiple rented designs per booking
--
-- PROPOSED. Apply to production only after explicit approval, as a single file.
-- NEVER use `supabase db push` on this project (see applied-production/README.md).
--
-- What it adds:
--   * public.booking_items: one row per design in a booking (PIN-gated SELECT, no direct writes).
--   * safe_create_booking_with_items / safe_update_booking_with_items / safe_mark_items_returned.
--     The first two call the existing safe_create_booking / safe_update_booking, so PIN checks,
--     discount and payment rules, idempotency and append-only history stay in one place.
--   * a guard on design_numbers: the number/category cannot change while an open single-design
--     booking uses it.
-- What it replaces:
--   * private.guard_booking_writes: a design may be booked again on its return date (it was blocked
--     through that date before); also checks booking_items, limits refunds to the deposit of
--     returned designs, and stops the single-design RPCs
--     from changing a booking that has items.
--   * public.safe_permanent_delete_record: also saves the items in the audit snapshot.
-- What it does NOT touch: existing booking rows. A booking without booking_items rows is a
-- single-design rental and keeps working through the existing RPCs.
--
-- Deploy order: this file first, then index.html. The current index.html keeps working after it.
-- Rollback: ROLLBACK_20261228120000_add_booking_items.sql

BEGIN;

-- Abort before changing anything if the live functions differ from the reviewed versions.
DO $$
DECLARE
  v_check RECORD;
  v_hash TEXT;
BEGIN
  IF pg_catalog.to_regclass('public.booking_items') IS NOT NULL THEN
    RAISE EXCEPTION 'public.booking_items already exists. Nothing was changed.';
  END IF;
  FOR v_check IN
    SELECT * FROM (VALUES
      ('private.guard_booking_writes()', 'd4eb23e29868564550b3e8bf75723f58'),
      ('public.safe_permanent_delete_record(text,text,text,uuid,text)', '61302f4d17983739268f6ca15933f7c9'),
      ('public.safe_create_booking(text,text,text,text,date,date,numeric,text,numeric,numeric,numeric,numeric,text,text,date,uuid,text)', 'adf066e9d642ebffa9edd31830999e91'),
      ('public.safe_update_booking(text,text,text,text,date,date,numeric,text,numeric,numeric,text,text,timestamptz,numeric,numeric,numeric,numeric,text)', '401fcc1db369ddc27a1c67d8c7263b4d')
    ) AS t(signature, expected)
  LOOP
    SELECT pg_catalog.md5(pg_catalog.regexp_replace(p.prosrc, '\s+', '', 'g')) INTO v_hash
      FROM pg_catalog.pg_proc AS p
     WHERE p.oid = pg_catalog.to_regprocedure(v_check.signature);
    IF v_hash IS DISTINCT FROM v_check.expected THEN
      RAISE EXCEPTION 'Preflight failed: % is missing or differs from the reviewed version. Nothing was changed.', v_check.signature;
    END IF;
  END LOOP;
END;
$$;

-- ============================================================================
-- 1. Table
-- ============================================================================
CREATE TABLE public.booking_items (
  id UUID PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  booking_id TEXT NOT NULL REFERENCES public.bookings (id) ON DELETE CASCADE,
  position INTEGER NOT NULL,
  design_id UUID NULL REFERENCES public.design_numbers (id) ON DELETE SET NULL,
  -- Snapshot of the catalog design, so old bookings stay readable if the design changes.
  category TEXT NOT NULL CHECK (category IN ('saree', 'choli', 'navratri', 'other')),
  design_number TEXT NOT NULL CHECK (pg_catalog.length(pg_catalog.btrim(design_number)) > 0),
  price NUMERIC(12,2) NOT NULL CHECK (price >= 0),
  pickup_date DATE NOT NULL,
  return_date DATE NOT NULL,
  deposit NUMERIC(12,2) NOT NULL DEFAULT 0 CHECK (deposit >= 0),
  returned BOOLEAN NOT NULL DEFAULT FALSE,
  returned_at TIMESTAMPTZ NULL,
  actual_return_date DATE NULL,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now(),
  CONSTRAINT booking_items_dates_chk CHECK (return_date >= pickup_date)
);
CREATE INDEX booking_items_booking_idx ON public.booking_items (booking_id, position);
CREATE INDEX booking_items_design_idx ON public.booking_items (design_id);

ALTER TABLE public.booking_items ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.booking_items FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.booking_items TO anon, authenticated;
CREATE POLICY booking_items_select_with_pin ON public.booking_items
  FOR SELECT TO anon, authenticated
  USING ((SELECT private.has_valid_crm_pin()));

-- ============================================================================
-- 2. Availability helpers
-- ============================================================================
-- Design labels are stored in bookings.design as "Saree 205", or just "008" for Other.
CREATE FUNCTION private.booking_design_key(p_label TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE SET search_path = ''
AS $function$
  SELECT pg_catalog.btrim(pg_catalog.regexp_replace(
    pg_catalog.lower(pg_catalog.regexp_replace(pg_catalog.btrim(p_label), '\s+', ' ', 'g')),
    '^(navratri) choli |^other ', '\1 '));
$function$;

CREATE FUNCTION private.booking_item_label(p_category TEXT, p_design_number TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE SET search_path = ''
AS $function$
  SELECT CASE WHEN p_category = 'other' THEN p_design_number
              ELSE pg_catalog.initcap(p_category) || ' ' || p_design_number END;
$function$;

-- One lock for all availability checks, so two sessions cannot book the same design at once.
CREATE FUNCTION private.lock_booking_availability()
RETURNS VOID LANGUAGE sql VOLATILE SET search_path = ''
AS $function$
  SELECT pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('hoa:booking_availability'));
$function$;

-- A rental holds its design from pickup until the day before return, because the design comes back
-- on the return date and may go out again that day. A same-day rental holds that one day.
CREATE FUNCTION private.rental_dates_clash(p_from_a DATE, p_to_a DATE, p_from_b DATE, p_to_b DATE)
RETURNS BOOLEAN LANGUAGE sql IMMUTABLE SET search_path = ''
AS $function$
  SELECT p_from_a <= GREATEST(p_from_b, p_to_b - 1) AND p_from_b <= GREATEST(p_from_a, p_to_a - 1);
$function$;

-- TRUE when another active booking holds the design on any of the dates.
CREATE FUNCTION private.booking_item_conflict(
  p_booking_id TEXT, p_design_id UUID, p_category TEXT, p_design_number TEXT, p_from DATE, p_to DATE
) RETURNS BOOLEAN
LANGUAGE sql VOLATILE SET search_path = ''
AS $function$
  WITH wanted AS (
    SELECT private.booking_design_key(private.booking_item_label(p_category, p_design_number)) AS k
  ), used AS (
    SELECT i.pickup_date AS d_from, i.return_date AS d_to
      FROM public.booking_items AS i
      JOIN public.bookings AS b ON b.id = i.booking_id
     WHERE b.deleted_at IS NULL AND b.id <> p_booking_id
       AND CASE WHEN i.design_id IS NOT NULL AND p_design_id IS NOT NULL
                THEN i.design_id = p_design_id
                ELSE private.booking_design_key(private.booking_item_label(i.category, i.design_number))
                     = (SELECT k FROM wanted) END
    UNION ALL
    SELECT b.book_date, b.return_date
      FROM public.bookings AS b
     WHERE b.deleted_at IS NULL AND b.id <> p_booking_id
       AND private.booking_design_key(b.design) = (SELECT k FROM wanted)
       AND NOT EXISTS (SELECT 1 FROM public.booking_items AS x WHERE x.booking_id = b.id)
  )
  SELECT EXISTS (SELECT 1 FROM used AS u WHERE private.rental_dates_clash(u.d_from, u.d_to, p_from, p_to));
$function$;

CREATE FUNCTION private.assert_booking_item_available(
  p_booking_id TEXT, p_design_id UUID, p_category TEXT, p_design_number TEXT, p_from DATE, p_to DATE
) RETURNS VOID
LANGUAGE plpgsql VOLATILE SET search_path = ''
AS $function$
BEGIN
  IF private.booking_item_conflict(p_booking_id, p_design_id, p_category, p_design_number, p_from, p_to) THEN
    RAISE EXCEPTION USING ERRCODE = '23P01',
      MESSAGE = private.booking_item_label(p_category, p_design_number) || ' is already booked for the selected date range.';
  END IF;
END;
$function$;

-- ============================================================================
-- 3. Booking guard (existing trigger function, extended for booking_items)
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
  -- Set only inside the *_with_items / safe_mark_items_returned RPCs, for their transaction.
  v_items_rpc BOOLEAN := COALESCE(pg_catalog.current_setting('hoa.booking_items_rpc', TRUE), '') = 'on';
  v_has_items BOOLEAN := FALSE;
  v_dates_changed BOOLEAN := TRUE;
  v_item RECORD;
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

    v_has_items := EXISTS (SELECT 1 FROM public.booking_items AS i WHERE i.booking_id = NEW.id);
    v_dates_changed := (NEW.design, NEW.book_date, NEW.return_date) IS DISTINCT FROM (OLD.design, OLD.book_date, OLD.return_date)
      OR (OLD.deleted_at IS NOT NULL AND NEW.deleted_at IS NULL);

    -- An older open page must not overwrite an itemised booking as if it had one design.
    IF v_has_items AND NOT v_items_rpc
       AND (NEW.design, NEW.book_date, NEW.return_date, NEW.price, NEW.original_price, NEW.discount_type,
            NEW.discount_value, NEW.discount_amount, NEW.deposit, NEW.returned, NEW.actual_return_date)
           IS DISTINCT FROM
           (OLD.design, OLD.book_date, OLD.return_date, OLD.price, OLD.original_price, OLD.discount_type,
            OLD.discount_value, OLD.discount_amount, OLD.deposit, OLD.returned, OLD.actual_return_date) THEN
      RAISE EXCEPTION USING ERRCODE = 'P2080',
        MESSAGE = 'This booking has itemised designs. Reload the CRM page and try again.';
    END IF;

    -- Only the deposit of designs that are back may be refunded, whichever client asks.
    IF v_has_items AND NEW.deposit_refunded > OLD.deposit_refunded
       AND NEW.deposit_refunded > (SELECT COALESCE(SUM(i.deposit), 0) FROM public.booking_items AS i
                                    WHERE i.booking_id = NEW.id AND i.returned) THEN
      RAISE EXCEPTION USING ERRCODE = 'P2084',
        MESSAGE = 'Refund cannot exceed the deposit of the returned designs';
    END IF;
  END IF;

  IF NEW.deleted_at IS NULL AND NOT v_items_rpc THEN
    IF v_dates_changed THEN
      PERFORM private.lock_booking_availability();
    END IF;

    IF v_has_items THEN
      IF v_dates_changed THEN -- restored from Trash
        FOR v_item IN
          SELECT * FROM public.booking_items AS i WHERE i.booking_id = NEW.id AND NOT i.returned ORDER BY i.position
        LOOP
          PERFORM private.assert_booking_item_available(NEW.id, v_item.design_id, v_item.category, v_item.design_number,
            v_item.pickup_date, v_item.return_date);
        END LOOP;
      END IF;
    ELSE
      IF EXISTS (
        SELECT 1
          FROM public.bookings b
         WHERE b.id <> NEW.id
           AND b.deleted_at IS NULL
           AND pg_catalog.lower(b.design) = pg_catalog.lower(NEW.design)
           AND private.rental_dates_clash(b.book_date, b.return_date, NEW.book_date, NEW.return_date)
           AND NOT EXISTS (SELECT 1 FROM public.booking_items AS x WHERE x.booking_id = b.id)
      ) THEN
        RAISE EXCEPTION 'This design is already booked for the selected date range.'
          USING ERRCODE = '23P01';
      END IF;

      IF v_dates_changed AND NOT NEW.returned AND EXISTS (
        SELECT 1
          FROM public.booking_items AS i
          JOIN public.bookings AS b ON b.id = i.booking_id
         WHERE b.id <> NEW.id
           AND b.deleted_at IS NULL
           AND private.booking_design_key(private.booking_item_label(i.category, i.design_number)) = private.booking_design_key(NEW.design)
           AND private.rental_dates_clash(i.pickup_date, i.return_date, NEW.book_date, NEW.return_date)
      ) THEN
        RAISE EXCEPTION 'This design is already booked for the selected date range.'
          USING ERRCODE = '23P01';
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;

-- Single-design bookings know their design only by its number, so renumbering a design would cut that
-- link and let it be booked twice. Refuse it while such a booking is still open. Booking records are
-- never rewritten. Bookings in booking_items are linked by id and are not affected.
CREATE FUNCTION private.guard_design_renumber()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $function$
DECLARE
  v_old_key TEXT := private.booking_design_key(private.booking_item_label(OLD.category, OLD.design_number));
  v_booking RECORD;
BEGIN
  IF v_old_key = private.booking_design_key(private.booking_item_label(NEW.category, NEW.design_number)) THEN
    RETURN NEW;
  END IF;
  PERFORM private.lock_booking_availability();
  SELECT b.customer, b.return_date INTO v_booking
    FROM public.bookings AS b
   WHERE b.deleted_at IS NULL AND NOT b.returned
     AND private.booking_design_key(b.design) = v_old_key
     AND NOT EXISTS (SELECT 1 FROM public.booking_items AS i WHERE i.booking_id = b.id)
   ORDER BY b.return_date DESC
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2083',
      MESSAGE = 'This design has an open booking (' || v_booking.customer || ', return '
        || pg_catalog.to_char(v_booking.return_date, 'DD Mon YYYY') || '). Change its number or category after it is marked returned.';
  END IF;
  RETURN NEW;
END;
$function$;
CREATE TRIGGER trg_design_numbers_guard_renumber
  BEFORE UPDATE OF category, design_number ON public.design_numbers
  FOR EACH ROW EXECUTE FUNCTION private.guard_design_renumber();

-- ============================================================================
-- 4. Item validation shared by create and update
-- ============================================================================
-- Input element: {id?, legacy?, design_id, price, pickup_date, return_date, deposit}
-- Returns the validated items in order. The caller must hold the availability lock.
CREATE FUNCTION private.resolve_booking_items(p_booking_id TEXT, p_items JSONB)
RETURNS JSONB
LANGUAGE plpgsql VOLATILE SET search_path = ''
AS $function$
DECLARE
  v_booking public.bookings%ROWTYPE;
  v_is_legacy BOOLEAN;
  v_in RECORD;
  v_old public.booking_items%ROWTYPE;
  v_design public.design_numbers%ROWTYPE;
  v_same BOOLEAN;
  v_item_legacy BOOLEAN;
  v_category TEXT;
  v_number TEXT;
  v_design_id UUID;
  v_price NUMERIC;
  v_catalog NUMERIC;
  v_expected NUMERIC;
  v_deposit NUMERIC;
  v_return DATE;
  v_key TEXT;
  v_keys TEXT[] := '{}';
  v_kept UUID[] := '{}';
  v_legacy_kept BOOLEAN := FALSE;
  v_match TEXT[];
  v_out JSONB := '[]'::JSONB;
BEGIN
  IF p_items IS NULL OR pg_catalog.jsonb_typeof(p_items) <> 'array' OR pg_catalog.jsonb_array_length(p_items) = 0 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2081', MESSAGE = 'Select at least one design';
  END IF;
  IF pg_catalog.jsonb_array_length(p_items) > 50 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2081', MESSAGE = 'A booking can have at most 50 designs';
  END IF;

  SELECT * INTO v_booking FROM public.bookings AS b WHERE b.id = p_booking_id;
  v_is_legacy := FOUND AND NOT EXISTS (SELECT 1 FROM public.booking_items AS i WHERE i.booking_id = p_booking_id);

  FOR v_in IN
    SELECT t.ord::INTEGER AS position, x.*
      FROM pg_catalog.jsonb_array_elements(p_items) WITH ORDINALITY AS t(elem, ord)
      CROSS JOIN LATERAL pg_catalog.jsonb_to_record(t.elem) AS x(
        id UUID, legacy BOOLEAN, design_id UUID, price NUMERIC,
        pickup_date DATE, return_date DATE, deposit NUMERIC)
     ORDER BY t.ord
  LOOP
    v_old := NULL;
    v_design := NULL;
    -- The one design of an existing single-design booking that is being converted.
    v_item_legacy := v_is_legacy AND COALESCE(v_in.legacy, FALSE) AND NOT v_legacy_kept;
    v_legacy_kept := v_legacy_kept OR v_item_legacy;

    IF v_in.id IS NOT NULL THEN
      SELECT * INTO v_old FROM public.booking_items AS i WHERE i.id = v_in.id AND i.booking_id = p_booking_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION USING ERRCODE = 'P2076', MESSAGE = 'This booking changed while saving. Refresh and review your edits.';
      END IF;
      v_kept := v_kept || v_old.id;
    END IF;

    IF v_in.design_id IS NOT NULL THEN
      SELECT * INTO v_design FROM public.design_numbers AS d WHERE d.id = v_in.design_id;
    END IF;
    v_same := v_old.id IS NOT NULL AND v_old.design_id IS NOT DISTINCT FROM v_in.design_id;

    IF v_same THEN
      v_design_id := v_old.design_id;
      v_category := v_old.category;
      v_number := v_old.design_number;
    ELSIF v_item_legacy THEN
      -- Keep the wording of the original booking; link it to the catalog when the design exists.
      v_match := pg_catalog.regexp_match(pg_catalog.btrim(v_booking.design), '^(saree|choli|navratri choli|navratri)\s+(.+)$', 'i');
      IF v_design.id IS NOT NULL AND v_match IS NULL THEN
        v_category := v_design.category;
        v_number := v_design.design_number;
      ELSE
        v_category := COALESCE(pg_catalog.replace(pg_catalog.lower(v_match[1]), 'navratri choli', 'navratri'), 'other');
        v_number := COALESCE(v_match[2], pg_catalog.btrim(v_booking.design));
      END IF;
      SELECT d.id INTO v_design_id FROM public.design_numbers AS d
       WHERE d.category = v_category AND pg_catalog.lower(d.design_number) = pg_catalog.lower(v_number) LIMIT 1;
    ELSE
      IF v_design.id IS NULL OR v_design.deleted_at IS NOT NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Design number was not found';
      END IF;
      v_design_id := v_design.id;
      v_category := v_design.category;
      v_number := v_design.design_number;
    END IF;

    v_key := private.booking_design_key(private.booking_item_label(v_category, v_number));
    IF v_key = ANY (v_keys) THEN
      RAISE EXCEPTION USING ERRCODE = 'P2081', MESSAGE = 'The same design cannot be added twice';
    END IF;
    v_keys := v_keys || v_key;

    -- Dates and deposit
    IF v_in.pickup_date IS NULL OR v_in.return_date IS NULL THEN
      RAISE EXCEPTION USING ERRCODE = 'P2081', MESSAGE = 'Pickup and return dates are required for every rental';
    END IF;
    v_return := v_in.return_date;
    IF v_return < v_in.pickup_date THEN
      RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Return date cannot be before booking date';
    END IF;
    v_deposit := pg_catalog.round(COALESCE(v_in.deposit, 0), 2);
    IF v_deposit < 0 THEN
      RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Price, discount, and deposit cannot be negative';
    END IF;

    IF v_old.returned AND NOT (v_same AND v_old.pickup_date = v_in.pickup_date AND v_old.return_date = v_return) THEN
      RAISE EXCEPTION USING ERRCODE = 'P2081', MESSAGE = 'Returned items cannot be removed or changed';
    END IF;

    -- Price: the saved price for an unchanged item, otherwise the catalog rent price.
    -- A typed price is accepted only for the original legacy item or when the catalog has no price.
    v_price := pg_catalog.round(v_in.price, 2);
    v_catalog := pg_catalog.round(v_design.rent_price, 2);
    v_expected := CASE
      WHEN v_item_legacy THEN NULL
      WHEN v_same AND v_catalog IS NOT NULL THEN v_old.price
      ELSE v_catalog END;
    IF v_price IS NULL OR v_price < 0 THEN
      RAISE EXCEPTION USING ERRCODE = 'P2081', MESSAGE = 'Enter a price for every design';
    END IF;
    IF v_expected IS NOT NULL AND v_price <> v_expected THEN
      RAISE EXCEPTION USING ERRCODE = 'P2082', MESSAGE = 'A design price changed. Refresh and review the booking.';
    END IF;

    IF NOT COALESCE(v_old.returned, FALSE) AND NOT (v_item_legacy AND v_booking.returned) THEN
      PERFORM private.assert_booking_item_available(p_booking_id, v_design_id, v_category, v_number,
        v_in.pickup_date, v_return);
    END IF;

    v_out := v_out || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'id', COALESCE(v_old.id, pg_catalog.gen_random_uuid()),
      'position', v_in.position,
      'design_id', v_design_id,
      'category', v_category,
      'design_number', v_number,
      'price', v_price,
      'pickup_date', v_in.pickup_date,
      'return_date', v_return,
      'deposit', v_deposit,
      'returned', CASE WHEN v_item_legacy THEN v_booking.returned ELSE COALESCE(v_old.returned, FALSE) END,
      'returned_at', CASE WHEN v_item_legacy THEN v_booking.returned_at ELSE v_old.returned_at END,
      'actual_return_date', CASE WHEN v_item_legacy THEN v_booking.actual_return_date ELSE v_old.actual_return_date END
    ));
  END LOOP;

  IF (v_is_legacy AND v_booking.returned AND NOT v_legacy_kept)
     OR EXISTS (SELECT 1 FROM public.booking_items AS i
                 WHERE i.booking_id = p_booking_id AND i.returned AND i.id <> ALL (v_kept)) THEN
    RAISE EXCEPTION USING ERRCODE = 'P2081', MESSAGE = 'Returned items cannot be removed or changed';
  END IF;
  RETURN v_out;
END;
$function$;

-- Booking-level values derived from the items. The label is only a short display summary;
-- the designs themselves live in booking_items.
CREATE FUNCTION private.booking_items_summary(p_items JSONB)
RETURNS TABLE (label TEXT, first_date DATE, last_date DATE, total NUMERIC, deposit NUMERIC)
LANGUAGE sql IMMUTABLE SET search_path = ''
AS $function$
  SELECT private.booking_item_label(p_items -> 0 ->> 'category', p_items -> 0 ->> 'design_number')
           || CASE WHEN COUNT(*) > 1 THEN ' + ' || (COUNT(*) - 1) || ' more' ELSE '' END,
         MIN(x.pickup_date), MAX(x.return_date), SUM(x.price),
         SUM(x.deposit)
    FROM pg_catalog.jsonb_to_recordset(p_items)
      AS x(price NUMERIC, pickup_date DATE, return_date DATE, deposit NUMERIC);
$function$;

CREATE FUNCTION private.write_booking_items(p_booking_id TEXT, p_items JSONB)
RETURNS VOID
LANGUAGE sql VOLATILE SET search_path = ''
AS $function$
  DELETE FROM public.booking_items AS i
   WHERE i.booking_id = p_booking_id
     AND i.id NOT IN (SELECT (e ->> 'id')::UUID FROM pg_catalog.jsonb_array_elements(p_items) AS e);
  INSERT INTO public.booking_items AS i (
    id, booking_id, position, design_id, category, design_number, price,
    pickup_date, return_date, deposit, returned, returned_at, actual_return_date)
  SELECT x.id, p_booking_id, x.position, x.design_id, x.category, x.design_number, x.price,
         x.pickup_date, x.return_date, x.deposit, x.returned, x.returned_at, x.actual_return_date
    FROM pg_catalog.jsonb_to_recordset(p_items) AS x(
      id UUID, position INTEGER, design_id UUID, category TEXT, design_number TEXT, price NUMERIC,
      pickup_date DATE, return_date DATE, deposit NUMERIC, returned BOOLEAN, returned_at TIMESTAMPTZ, actual_return_date DATE)
  ON CONFLICT (id) DO UPDATE SET
    position = EXCLUDED.position, design_id = EXCLUDED.design_id, category = EXCLUDED.category,
    design_number = EXCLUDED.design_number, price = EXCLUDED.price,
    pickup_date = EXCLUDED.pickup_date, return_date = EXCLUDED.return_date, deposit = EXCLUDED.deposit,
    updated_at = pg_catalog.now();
$function$;

-- ============================================================================
-- 5. RPCs
-- ============================================================================
CREATE FUNCTION public.safe_create_booking_with_items(
  p_booking_id TEXT,
  p_customer TEXT,
  p_mobile TEXT,
  p_items JSONB,
  p_discount_type TEXT,
  p_discount_value NUMERIC,
  p_add_gpay NUMERIC,
  p_add_cash NUMERIC,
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
  v_booking_id TEXT := NULLIF(pg_catalog.btrim(p_booking_id), '');
  v_payload TEXT;
  v_existing_payload TEXT;
  v_result JSONB;
  v_items JSONB;
  v_sum RECORD;
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  IF v_booking_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Booking ID and idempotency key are required';
  END IF;

  v_payload := pg_catalog.jsonb_build_object(
    'items', p_items, 'customer', p_customer, 'mobile', p_mobile, 'discount_type', p_discount_type,
    'discount_value', p_discount_value, 'add_gpay', p_add_gpay, 'add_cash', p_add_cash,
    'deposit_method', p_deposit_method, 'note', p_note, 'payment_date', p_payment_date)::TEXT;

  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('safe_create_booking:' || v_booking_id));
  SELECT i.payload_json, i.result_json INTO v_existing_payload, v_result
    FROM public.payment_idempotency AS i
   WHERE i.booking_id = v_booking_id AND i.key = p_idempotency_key;
  IF FOUND THEN
    IF v_existing_payload <> v_payload THEN
      RAISE EXCEPTION USING ERRCODE = 'P2013', MESSAGE = 'Idempotency key was already used with a different booking payload';
    END IF;
    RETURN v_result;
  END IF;
  IF EXISTS (SELECT 1 FROM public.bookings AS b WHERE b.id = v_booking_id) THEN
    RAISE EXCEPTION USING ERRCODE = 'P2013', MESSAGE = 'Booking ID already exists';
  END IF;

  PERFORM private.lock_booking_availability();
  v_items := private.resolve_booking_items(v_booking_id, p_items);
  SELECT * INTO v_sum FROM private.booking_items_summary(v_items);

  PERFORM pg_catalog.set_config('hoa.booking_items_rpc', 'on', TRUE);
  v_result := public.safe_create_booking(
    v_booking_id, p_customer, p_mobile, v_sum.label, v_sum.first_date, v_sum.last_date,
    v_sum.total, p_discount_type, p_discount_value, p_add_gpay, p_add_cash,
    v_sum.deposit, p_deposit_method, p_note, p_payment_date, p_idempotency_key, p_staff);
  PERFORM private.write_booking_items(v_booking_id, v_items);
  PERFORM pg_catalog.set_config('hoa.booking_items_rpc', '', TRUE);

  v_result := v_result || pg_catalog.jsonb_build_object(
    'item_count', pg_catalog.jsonb_array_length(v_items));
  -- Retries are compared with the full request, including the items.
  UPDATE public.payment_idempotency AS i
     SET payload_json = v_payload, result_json = v_result
   WHERE i.booking_id = v_booking_id AND i.key = p_idempotency_key;
  RETURN v_result;
END;
$function$;

CREATE FUNCTION public.safe_update_booking_with_items(
  p_booking_id TEXT,
  p_customer TEXT,
  p_mobile TEXT,
  p_items JSONB,
  p_discount_type TEXT,
  p_discount_value NUMERIC,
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
  v_booking_id TEXT := NULLIF(pg_catalog.btrim(p_booking_id), '');
  v_row public.bookings%ROWTYPE;
  v_items JSONB;
  v_sum RECORD;
  v_result JSONB;
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  SELECT * INTO v_row FROM public.bookings AS b WHERE b.id = v_booking_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Booking was not found or is not accessible';
  END IF;
  IF v_row.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053', MESSAGE = 'Restore this booking from Trash before editing it';
  END IF;
  IF p_expected_updated_at IS NOT NULL AND v_row.updated_at IS DISTINCT FROM p_expected_updated_at THEN
    RAISE EXCEPTION USING ERRCODE = 'P2076', MESSAGE = 'This booking changed while saving. Refresh and review your edits.';
  END IF;

  PERFORM private.lock_booking_availability();
  v_items := private.resolve_booking_items(v_booking_id, p_items);
  SELECT * INTO v_sum FROM private.booking_items_summary(v_items);

  PERFORM pg_catalog.set_config('hoa.booking_items_rpc', 'on', TRUE);
  v_result := public.safe_update_booking(
    v_booking_id, p_customer, p_mobile, v_sum.label, v_sum.first_date, v_sum.last_date,
    v_sum.total, p_discount_type, p_discount_value, v_sum.deposit, p_deposit_method, p_note,
    p_expected_updated_at, p_expected_advance, p_expected_gpay_paid, p_expected_cash_paid,
    p_expected_deposit_refunded, p_staff);
  PERFORM private.write_booking_items(v_booking_id, v_items);

  -- The booking is returned when it has rentals and all of them are back.
  UPDATE public.bookings AS b
     SET returned = s.all_back,
         returned_at = CASE WHEN s.all_back THEN COALESCE(b.returned_at, s.last_at) END,
         actual_return_date = CASE WHEN s.all_back THEN s.last_date END
    FROM (SELECT COUNT(*) > 0 AND pg_catalog.bool_and(i.returned) AS all_back,
                 MAX(i.returned_at) AS last_at, MAX(i.actual_return_date) AS last_date
            FROM public.booking_items AS i
           WHERE i.booking_id = v_booking_id) AS s
   WHERE b.id = v_booking_id
     AND (b.returned IS DISTINCT FROM COALESCE(s.all_back, FALSE)
          OR b.actual_return_date IS DISTINCT FROM CASE WHEN s.all_back THEN s.last_date END);
  PERFORM pg_catalog.set_config('hoa.booking_items_rpc', '', TRUE);

  RETURN v_result || pg_catalog.jsonb_build_object(
    'item_count', pg_catalog.jsonb_array_length(v_items));
END;
$function$;

CREATE FUNCTION public.safe_mark_items_returned(
  p_booking_id TEXT,
  p_item_ids UUID[],
  p_actual_return_date DATE,
  p_note TEXT,
  p_idempotency_key UUID,
  p_staff TEXT
) RETURNS JSONB
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_staff TEXT := NULLIF(pg_catalog.btrim(p_staff), '');
  v_note TEXT := NULLIF(pg_catalog.btrim(p_note), '');
  v_now TIMESTAMPTZ := pg_catalog.now();
  v_date DATE := COALESCE(p_actual_return_date, (pg_catalog.now() AT TIME ZONE 'Asia/Kolkata')::DATE);
  v_row public.bookings%ROWTYPE;
  v_entry JSONB;
  v_wanted INTEGER;
  v_found INTEGER;
  v_done INTEGER;
  v_labels JSONB;
  v_all_back BOOLEAN;
  v_last_date DATE;
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030', MESSAGE = 'A valid CRM PIN is required';
  END IF;
  IF v_staff IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name is required to mark an item returned';
  END IF;
  IF pg_catalog.length(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031', MESSAGE = 'Staff name exceeds the allowed length';
  END IF;
  IF p_booking_id IS NULL OR p_idempotency_key IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Booking and idempotency key are required';
  END IF;
  IF pg_catalog.length(COALESCE(v_note, '')) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010', MESSAGE = 'Return note exceeds the allowed length';
  END IF;

  SELECT * INTO v_row FROM public.bookings AS b WHERE b.id = p_booking_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015', MESSAGE = 'Booking was not found or is not accessible';
  END IF;

  SELECT e INTO v_entry
    FROM pg_catalog.jsonb_array_elements(COALESCE(v_row.payment_log, '[]'::JSONB)) AS e
   WHERE e ->> 'type' = 'item_returned' AND e ->> 'transaction_id' = p_idempotency_key::TEXT
   LIMIT 1;
  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object('booking_id', p_booking_id, 'returned', v_row.returned, 'payment_log_entry', v_entry);
  END IF;

  IF v_row.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2053', MESSAGE = 'Restore this booking from Trash before marking an item returned';
  END IF;

  SELECT COUNT(DISTINCT w) INTO v_wanted FROM pg_catalog.unnest(p_item_ids) AS w;
  SELECT COUNT(*), COUNT(*) FILTER (WHERE i.returned),
         pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', i.id,
           'label', private.booking_item_label(i.category, i.design_number)) ORDER BY i.position)
    INTO v_found, v_done, v_labels
    FROM public.booking_items AS i
   WHERE i.booking_id = p_booking_id AND i.id = ANY (p_item_ids);
  IF v_wanted = 0 OR v_found <> v_wanted THEN
    RAISE EXCEPTION USING ERRCODE = 'P2081', MESSAGE = 'Select rental items from this booking';
  END IF;
  IF v_done > 0 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2041', MESSAGE = 'A selected item is already marked returned';
  END IF;

  UPDATE public.booking_items AS i
     SET returned = TRUE, returned_at = v_now, actual_return_date = v_date, updated_at = v_now
   WHERE i.booking_id = p_booking_id AND i.id = ANY (p_item_ids);
  SELECT pg_catalog.bool_and(i.returned), MAX(i.actual_return_date) INTO v_all_back, v_last_date
    FROM public.booking_items AS i
   WHERE i.booking_id = p_booking_id;

  v_entry := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
    'transaction_id', p_idempotency_key,
    'type', 'item_returned',
    'operation_type', CASE WHEN v_row.deposit > v_row.deposit_refunded THEN 'return_without_refund' ELSE 'item_returned' END,
    'return_date', v_date,
    'items', v_labels,
    'note', v_note,
    'at', v_now,
    'by', v_staff));

  PERFORM pg_catalog.set_config('hoa.booking_items_rpc', 'on', TRUE);
  UPDATE public.bookings AS b
     SET returned = v_all_back,
         returned_at = CASE WHEN v_all_back THEN v_now END,
         actual_return_date = CASE WHEN v_all_back THEN v_last_date END,
         payment_log = COALESCE(b.payment_log, '[]'::JSONB) || pg_catalog.jsonb_build_array(v_entry),
         updated_by = v_staff,
         updated_at = v_now
   WHERE b.id = p_booking_id;
  PERFORM pg_catalog.set_config('hoa.booking_items_rpc', '', TRUE);

  RETURN pg_catalog.jsonb_build_object('booking_id', p_booking_id, 'returned', v_all_back, 'payment_log_entry', v_entry);
END;
$function$;

-- ============================================================================
-- 6. Permanent delete: existing function, with the items added to the audit snapshot
-- ============================================================================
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
      'booking_items', COALESCE((
        SELECT jsonb_agg(to_jsonb(bi) ORDER BY bi.position)
          FROM public.booking_items AS bi
         WHERE bi.booking_id = p_record_id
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

-- ============================================================================
-- 7. Grants
-- ============================================================================
REVOKE ALL ON FUNCTION private.booking_design_key(TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.booking_item_label(TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.lock_booking_availability() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.guard_design_renumber() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.rental_dates_clash(DATE, DATE, DATE, DATE) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.booking_item_conflict(TEXT, UUID, TEXT, TEXT, DATE, DATE) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.assert_booking_item_available(TEXT, UUID, TEXT, TEXT, DATE, DATE) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.resolve_booking_items(TEXT, JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.booking_items_summary(JSONB) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION private.write_booking_items(TEXT, JSONB) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.safe_create_booking_with_items(TEXT, TEXT, TEXT, JSONB, TEXT, NUMERIC, NUMERIC, NUMERIC, TEXT, TEXT, DATE, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_create_booking_with_items(TEXT, TEXT, TEXT, JSONB, TEXT, NUMERIC, NUMERIC, NUMERIC, TEXT, TEXT, DATE, UUID, TEXT) TO anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.safe_update_booking_with_items(TEXT, TEXT, TEXT, JSONB, TEXT, NUMERIC, TEXT, TEXT, TIMESTAMPTZ, NUMERIC, NUMERIC, NUMERIC, NUMERIC, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_update_booking_with_items(TEXT, TEXT, TEXT, JSONB, TEXT, NUMERIC, TEXT, TEXT, TIMESTAMPTZ, NUMERIC, NUMERIC, NUMERIC, NUMERIC, TEXT) TO anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.safe_mark_items_returned(TEXT, UUID[], DATE, TEXT, UUID, TEXT) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_mark_items_returned(TEXT, UUID[], DATE, TEXT, UUID, TEXT) TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
