BEGIN;

-- Refund details RPC (no Supabase Auth dependency; uses existing CRM PIN gate
-- and requires application-provided staff name attribution).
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
LANGUAGE plpgsql VOLATILE SECURITY INVOKER
SET search_path = ''
AS $function$
DECLARE
  v_deposit NUMERIC;
  v_refunded NUMERIC;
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
  v_operation_at TIMESTAMPTZ := NOW();
BEGIN
  IF NOT private.has_valid_crm_pin() THEN
    RAISE EXCEPTION USING ERRCODE = 'P2030',
      MESSAGE = 'A valid CRM PIN is required';
  END IF;

  v_staff := NULLIF(BTRIM(p_staff), '');
  IF v_staff IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031',
      MESSAGE = 'Staff name is required for every refund';
  END IF;
  IF LENGTH(v_staff) > 60 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2031',
      MESSAGE = 'Staff name exceeds the allowed length';
  END IF;

  IF p_booking_id IS NULL OR p_idempotency_key IS NULL
     OR p_refund_gpay IS NULL OR p_refund_cash IS NULL
     OR p_refund_date IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Booking, idempotency key, refund amounts, and refund date are required';
  END IF;

  v_paid_to := NULLIF(BTRIM(p_paid_to), '');
  v_transaction_id := NULLIF(BTRIM(p_transaction_id), '');
  v_note := NULLIF(BTRIM(p_note), '');
  IF v_paid_to IS NULL THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Refund recipient name is required';
  END IF;
  IF LENGTH(v_paid_to) > 120
     OR LENGTH(COALESCE(v_transaction_id, '')) > 120
     OR LENGTH(COALESCE(v_note, '')) > 500 THEN
    RAISE EXCEPTION USING ERRCODE = 'P2010',
      MESSAGE = 'Refund details exceed the allowed length';
  END IF;

  v_refund_gpay := ROUND(p_refund_gpay, 2);
  v_refund_cash := ROUND(p_refund_cash, 2);
  IF v_refund_gpay < 0 OR v_refund_cash < 0
     OR (v_refund_gpay > 0 AND v_refund_cash > 0)
     OR ROUND(v_refund_gpay + v_refund_cash, 2) <= 0 THEN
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

  v_payload := jsonb_build_object(
    'refund_gpay', v_refund_gpay,
    'refund_cash', v_refund_cash,
    'refund_method', v_entry_method,
    'refund_date', p_refund_date,
    'paid_to', v_paid_to,
    'transaction_id', v_transaction_id,
    'note', v_note
  )::TEXT;

  SELECT ROUND(COALESCE(b.deposit, 0), 2),
         ROUND(COALESCE(b.deposit_refunded, 0), 2)
    INTO v_deposit, v_refunded
    FROM public.bookings AS b
   WHERE b.id = p_booking_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION USING ERRCODE = 'P2015',
      MESSAGE = 'Booking was not found or is not accessible';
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

  v_new_refunded := ROUND(v_refunded + v_refund_gpay + v_refund_cash, 2);
  IF v_new_refunded > v_deposit THEN
    RAISE EXCEPTION USING ERRCODE = 'P2012',
      MESSAGE = 'Cumulative refund exceeds the remaining refundable deposit';
  END IF;

  v_history_entry := jsonb_strip_nulls(jsonb_build_object(
    'amount', ROUND(v_refund_gpay + v_refund_cash, 2),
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
  v_result := jsonb_build_object(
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
         payment_log = COALESCE(b.payment_log, '[]'::JSONB)
           || jsonb_build_array(v_history_entry),
         updated_at = v_operation_at
   WHERE b.id = p_booking_id;

  RETURN v_result;
END;
$function$;

REVOKE ALL ON FUNCTION public.safe_refund(
  TEXT, NUMERIC, NUMERIC, UUID, TEXT, DATE, TEXT, TEXT, TEXT
) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_refund(
  TEXT, NUMERIC, NUMERIC, UUID, TEXT, DATE, TEXT, TEXT, TEXT
) TO anon, authenticated, service_role;

-- Restrict the legacy 5-argument overload so clients cannot bypass refund details.
REVOKE ALL ON FUNCTION public.safe_refund(
  TEXT, NUMERIC, NUMERIC, UUID, TEXT
) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.safe_refund(
  TEXT, NUMERIC, NUMERIC, UUID, TEXT
) TO service_role;

COMMIT;
