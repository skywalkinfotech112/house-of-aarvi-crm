BEGIN;

-- Keep this migration safe to rerun: the forward repair migration handles databases
-- that already recorded the original, invalid booking-only primary-key statements.
ALTER TABLE public.payment_idempotency
  ADD COLUMN IF NOT EXISTS result_json JSONB NOT NULL DEFAULT '{}'::JSONB;
ALTER TABLE public.refund_idempotency
  ADD COLUMN IF NOT EXISTS result_json JSONB NOT NULL DEFAULT '{}'::JSONB;

COMMIT;
