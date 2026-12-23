-- House of Aarvi CRM — M2b: Enforce Strict RPC-Only Writes (Revoke Direct REST Writes)
--
-- CRITICAL DEPLOY-ORDER GATE:
--   DO NOT apply this migration to production until AFTER the updated index.html
--   (using safe_update_booking, safe_create_expense, safe_update_expense, etc.)
--   is deployed and live on https://skywalkinfotech112.github.io/house-of-aarvi-crm/!
--   Applying M2b while the older M0 index.html is live will break Edit Booking and Expenses.
--
-- Requires M2a (20261223020000_m2a_rpcs_guards_and_hardening.sql) applied first.

BEGIN;

DO $$
DECLARE
  v_fn REGPROCEDURE;
  v_secdef BOOLEAN;
  v_required REGPROCEDURE[] := ARRAY[
    'public.safe_create_booking(text,text,text,text,date,date,numeric,text,numeric,numeric,numeric,numeric,text,text,date,uuid,text)',
    'public.safe_update_booking(text,text,text,text,date,date,numeric,text,numeric,numeric,text,text,timestamptz,numeric,numeric,numeric,numeric,text)',
    'public.safe_collect(text,numeric,numeric,uuid,text,date)',
    'public.safe_refund(text,numeric,numeric,uuid,text,date,text,text,text)',
    'public.safe_adjust_refund(text,integer,text,numeric,text,date,text,text,uuid,text)',
    'public.safe_mark_returned(text,date,text,uuid,text)',
    'public.safe_create_expense(text,text,text,numeric,text,date,text,uuid,text)',
    'public.safe_update_expense(text,text,text,numeric,text,date,text,timestamptz,text)',
    'public.safe_create_design(text,text,numeric,numeric,text,text,text)',
    'public.safe_update_design(uuid,text,text,numeric,numeric,text,boolean,text,text,timestamptz)',
    'public.safe_trash_booking(text,text,uuid,text)',
    'public.safe_restore_booking(text,uuid,text)',
    'public.safe_trash_expense(text,text,uuid,text)',
    'public.safe_restore_expense(text,uuid,text)',
    'public.safe_trash_design(uuid,text,uuid,text)',
    'public.safe_restore_design(uuid,uuid,text)',
    'public.safe_permanent_delete_record(text,text,text,uuid,text)',
    'public.safe_save_reminder(uuid,text,date,time,text,uuid,text,timestamptz)',
    'public.safe_set_reminder_status(uuid,text,text)',
    'public.safe_save_app_setting(text,jsonb,text)'
  ];
BEGIN
  FOREACH v_fn IN ARRAY v_required LOOP
    IF v_fn IS NULL THEN
      RAISE EXCEPTION 'M2b preflight failed: required RPC is missing';
    END IF;
    SELECT p.prosecdef INTO v_secdef FROM pg_catalog.pg_proc p WHERE p.oid = v_fn;
    IF NOT COALESCE(v_secdef, FALSE) THEN
      RAISE EXCEPTION 'M2b preflight failed: % must be SECURITY DEFINER before revoking direct table writes', v_fn;
    END IF;
  END LOOP;
END;
$$;

-- Drop direct REST write policies (keep CRM-PIN-gated SELECT policies intact)
DROP POLICY IF EXISTS bookings_insert_with_pin ON public.bookings;
DROP POLICY IF EXISTS bookings_update_with_pin ON public.bookings;
DROP POLICY IF EXISTS bookings_delete_with_pin ON public.bookings;

DROP POLICY IF EXISTS expenses_insert_with_pin ON public.expenses;
DROP POLICY IF EXISTS expenses_update_with_pin ON public.expenses;
DROP POLICY IF EXISTS expenses_delete_with_pin ON public.expenses;

DROP POLICY IF EXISTS design_numbers_insert ON public.design_numbers;
DROP POLICY IF EXISTS design_numbers_update ON public.design_numbers;
DROP POLICY IF EXISTS design_numbers_delete ON public.design_numbers;

DROP POLICY IF EXISTS payment_idempotency_insert_with_pin ON public.payment_idempotency;
DROP POLICY IF EXISTS refund_idempotency_insert_with_pin ON public.refund_idempotency;

-- Revoke all direct write privileges from browser roles (SELECT remains intact under RLS)
REVOKE INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER ON TABLE
  public.bookings,
  public.expenses,
  public.design_numbers,
  public.payment_idempotency,
  public.refund_idempotency,
  public.reminders,
  public.app_settings
  FROM PUBLIC, anon, authenticated;

GRANT SELECT ON TABLE
  public.bookings,
  public.expenses,
  public.design_numbers,
  public.payment_idempotency,
  public.refund_idempotency,
  public.reminders,
  public.app_settings
  TO anon, authenticated;

NOTIFY pgrst, 'reload schema';

COMMIT;
