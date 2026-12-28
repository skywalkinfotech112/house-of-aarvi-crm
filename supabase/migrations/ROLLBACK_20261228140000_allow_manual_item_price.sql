-- Rollback for 20261228140000_allow_manual_item_price.sql
-- PROPOSED. Run only after explicit approval, and put the previous index.html back first.
-- Bookings already saved with a typed price keep it and stay editable.

BEGIN;

DO $preflight$
DECLARE
  v_hash TEXT;
BEGIN
  SELECT pg_catalog.md5(pg_catalog.regexp_replace(p.prosrc, '\s+', '', 'g')) INTO v_hash
    FROM pg_catalog.pg_proc AS p
   WHERE p.oid = pg_catalog.to_regprocedure('private.resolve_booking_items(text,jsonb)');
  IF v_hash IS DISTINCT FROM '436ea61567983723db28faba0b7bece4' THEN
    RAISE EXCEPTION 'Preflight failed: private.resolve_booking_items is missing or differs from the reviewed version. Nothing was changed.';
  END IF;
END;
$preflight$;

CREATE OR REPLACE FUNCTION private.resolve_booking_items(p_booking_id TEXT, p_items JSONB)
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

COMMIT;
