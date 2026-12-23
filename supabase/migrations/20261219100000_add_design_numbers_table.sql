-- House of Aarvi CRM — Baseline public.design_numbers table (M1 Reconciliation)
-- Reconstructed from read-only production inspection of project sincdpbfmckrbsenezmh
-- (pre-Trash base schema; min(created_at) = 2026-12-19T10:37:39+00, 131 active rows).
--
-- SAFETY / IDEMPOTENCY:
--   - Safe on a fresh database built from tracked migrations.
--   - Safe / non-destructive on existing databases (never drops or alters live rows/policies).
--   - Intentionally does NOT grant DELETE so re-running after 20261222105847 cannot reopen
--     direct browser DELETE privileges.
--   - Trash columns (deleted_at, deleted_by, deletion_reason) and design_numbers_trash_deleted_at_idx
--     are added later by 20261222105847_centralized_trash_recycle_bin.sql.
--   - Price/image/note columns and design RPCs are added later by
--     20261222164500_add_design_prices_and_images.sql.
--
-- DO NOT run `supabase db push` or `supabase migration repair` automatically on production.
-- Production already contains public.design_numbers.

BEGIN;

DO $$
BEGIN
  IF to_regprocedure('private.has_valid_crm_pin()') IS NULL THEN
    RAISE EXCEPTION 'Required helper function private.has_valid_crm_pin() does not exist. Apply 20261217075605_init_house_of_aarvi_crm first.';
  END IF;
END;
$$;

CREATE TABLE IF NOT EXISTS public.design_numbers (
  id UUID PRIMARY KEY DEFAULT pg_catalog.gen_random_uuid(),
  category TEXT NOT NULL,
  design_number TEXT NOT NULL,
  created_by TEXT NOT NULL DEFAULT ''::TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT pg_catalog.now()
);

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.design_numbers'::regclass
       AND conname = 'design_numbers_category_check'
  ) THEN
    ALTER TABLE public.design_numbers
      ADD CONSTRAINT design_numbers_category_check
      CHECK (category = ANY (ARRAY['saree'::TEXT, 'choli'::TEXT, 'navratri'::TEXT, 'other'::TEXT]));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.design_numbers'::regclass
       AND conname = 'design_numbers_design_number_check'
  ) THEN
    ALTER TABLE public.design_numbers
      ADD CONSTRAINT design_numbers_design_number_check
      CHECK (pg_catalog.length(pg_catalog.btrim(design_number)) > 0);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conrelid = 'public.design_numbers'::regclass
       AND conname = 'design_numbers_category_design_unique'
  ) THEN
    ALTER TABLE public.design_numbers
      ADD CONSTRAINT design_numbers_category_design_unique
      UNIQUE (category, design_number);
  END IF;
END;
$$;

-- Matches existing production index verified via read-only pg_indexes inspection.
CREATE INDEX IF NOT EXISTS design_numbers_category_idx
  ON public.design_numbers USING btree (category);

ALTER TABLE public.design_numbers ENABLE ROW LEVEL SECURITY;

-- Grant SELECT/INSERT/UPDATE without DELETE (preserves Trash DELETE revocation).
GRANT SELECT, INSERT, UPDATE ON TABLE public.design_numbers TO anon, authenticated;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
     WHERE schemaname = 'public'
       AND tablename = 'design_numbers'
       AND policyname = 'design_numbers_select'
  ) THEN
    CREATE POLICY design_numbers_select
      ON public.design_numbers
      FOR SELECT
      USING ((SELECT private.has_valid_crm_pin()));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
     WHERE schemaname = 'public'
       AND tablename = 'design_numbers'
       AND policyname = 'design_numbers_insert'
  ) THEN
    CREATE POLICY design_numbers_insert
      ON public.design_numbers
      FOR INSERT
      WITH CHECK ((SELECT private.has_valid_crm_pin()));
  END IF;
END;
$$;

COMMIT;
