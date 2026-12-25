BEGIN;

DROP POLICY IF EXISTS design_numbers_insert ON public.design_numbers;
REVOKE INSERT, UPDATE ON TABLE public.design_numbers FROM anon, authenticated;

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_catalog.pg_policies
              WHERE schemaname = 'public' AND tablename = 'design_numbers'
                AND policyname <> 'design_numbers_select')
     OR pg_catalog.has_any_column_privilege('anon', 'public.design_numbers', 'INSERT, UPDATE')
     OR pg_catalog.has_any_column_privilege('authenticated', 'public.design_numbers', 'INSERT, UPDATE')
     OR NOT pg_catalog.has_table_privilege('anon', 'public.design_numbers', 'SELECT')
     OR NOT pg_catalog.has_table_privilege('authenticated', 'public.design_numbers', 'SELECT')
  THEN
    RAISE EXCEPTION 'design_numbers is not in the intended M2b state. All changes are rolled back.';
  END IF;
END;
$$;

COMMIT;
