-- House of Aarvi CRM — M1b Baseline: public.bookings.deposit_refunded & CHECK constraint
-- Fills the untracked migration gap required by 20261220150000_add_payment_rpc_repair.sql
-- and 20261222075831_add_refund_reversal_recovery.sql during clean fresh-database rebuilds.
--
-- SAFETY / IDEMPOTENCY:
--   - Completely safe and no-op on existing production (sincdpbfmckrbsenezmh), which already
--     contains public.bookings.deposit_refunded and validated bookings_deposit_refund_chk.
--   - Does NOT rewrite any historical deployed migration.
--   - Uses NOT VALID -> VALIDATE CONSTRAINT to avoid unnecessary write-blocking scans.

BEGIN;

DO $$
BEGIN
  IF pg_catalog.to_regclass('public.bookings') IS NULL THEN
    RAISE EXCEPTION 'Required table public.bookings does not exist. Apply 20261217075605_init_house_of_aarvi_crm first.';
  END IF;
END;
$$;

ALTER TABLE public.bookings
  ADD COLUMN IF NOT EXISTS deposit_refunded NUMERIC(12,2) NOT NULL DEFAULT 0;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
      FROM pg_catalog.pg_constraint
     WHERE conrelid = 'public.bookings'::regclass
       AND conname = 'bookings_deposit_refund_chk'
  ) THEN
    ALTER TABLE public.bookings
      ADD CONSTRAINT bookings_deposit_refund_chk
      CHECK (deposit_refunded >= 0 AND deposit_refunded <= COALESCE(deposit, 0))
      NOT VALID;
    ALTER TABLE public.bookings
      VALIDATE CONSTRAINT bookings_deposit_refund_chk;
  END IF;
END;
$$;

COMMIT;
