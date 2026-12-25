-- House of Aarvi CRM — ROLLBACK for Storage Policy Migration
-- Rollback for: 20261225120000_fix_storage_policies_for_thumbnails.sql
--
-- PURPOSE: Restore original Storage policies from migration 20261222164500
--          that only allowed original image uploads (blocks thumbnails)
--
-- WHEN TO USE:
--   - Migration 20261225120000 caused unexpected issues
--   - Need to revert to previous behavior for troubleshooting
--   - Testing rollback procedure
--
-- CRITICAL IMPACT AFTER ROLLBACK:
--   - Thumbnail uploads will FAIL (original problem restored)
--   - Thumbnails already uploaded remain readable via SELECT policy
--   - WARNING: Thumbnails NO LONGER PROTECTED from deletion/modification
--   - WARNING: UPDATE policy only checks image_path (NOT thumbnail_path)
--   - WARNING: DELETE policy only checks image_path (NOT thumbnail_path)
--   - Original images continue to work normally
--   - No data loss occurs during rollback itself
--
-- SECURITY WARNING:
--   After rollback, thumbnails referenced in design_numbers.thumbnail_path
--   are NOT protected from accidental deletion or modification.

-- PRE-FLIGHT / FINAL CHECKS:
--   Before replacing anything, all four design_images policies must equal the
--   definitions created by 20261225120000 in full (structural equality of the
--   expressions PostgreSQL prints, not a proof of logical equivalence).
--   Unapproved extra PERMISSIVE policies abort the rollback. Unrelated
--   RESTRICTIVE policies are allowed, reported and never modified.
--   This script changes policies only: no Storage object or design record.

BEGIN;

-- Fixes how PostgreSQL prints policy expressions (always schema-qualified), so the
-- exact comparisons below do not depend on the caller. Reverts at COMMIT.
SET LOCAL search_path = '';

-- Pre-flight check: Verify the complete migrated policy structure is in place
DO $$
DECLARE
  c_gate CONSTANT TEXT := $e$(bucket_id = 'design-images'::text) AND ( SELECT private.has_valid_crm_pin() AS has_valid_crm_pin)$e$;
  c_path CONSTANT TEXT := $e$((name ~* '^(saree|choli|navratri|other)/[a-z0-9_-]+\.(jpg|jpeg|png|webp)$'::text) OR (name ~* '^thumbnails/(saree|choli|navratri|other)/[a-z0-9_-]+_thumb\.webp$'::text))$e$;
  c_unreferenced CONSTANT TEXT := $e$(NOT (EXISTS ( SELECT 1 FROM public.design_numbers d WHERE ((d.image_path = objects.name) OR (d.thumbnail_path = objects.name)))))$e$;
  -- Reviewed exceptions, as '<policyname>:<fingerprint>'. EMPTY = nothing approved.
  -- The abort message prints the definition and fingerprint of each unexpected
  -- policy. Add an entry only after review, and to BOTH this file and its
  -- migration/rollback counterpart. Any later change to that policy alters its
  -- fingerprint and voids the approval.
  c_approved_permissive CONSTANT TEXT[] := ARRAY[]::TEXT[];
  v_expected RECORD;
  v_policy RECORD;
  v_unapproved TEXT := '';
BEGIN
  -- Check 1: RLS is enforced on storage.objects
  IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class AS c WHERE c.oid = 'storage.objects'::regclass) THEN
    RAISE EXCEPTION 'Row level security is disabled on storage.objects, so no policy is enforced. Manual review required.';
  END IF;

  -- Check 2: Inventory of every policy on storage.objects other than our four.
  -- Names are matched exactly: a prefix match would let an extra permissive
  -- policy called design_images_<anything> through.
  -- PERMISSIVE policies are OR-ed together, so an extra one can bypass ours: abort.
  -- RESTRICTIVE policies are AND-ed and can only narrow access: report and keep.
  FOR v_policy IN
    SELECT p.*, pg_catalog.md5(pg_catalog.to_jsonb(p)::TEXT) AS fingerprint
      FROM pg_catalog.pg_policies AS p
     WHERE p.schemaname = 'storage' AND p.tablename = 'objects'
       AND p.policyname NOT IN ('design_images_select', 'design_images_insert', 'design_images_update', 'design_images_delete')
     ORDER BY p.policyname
  LOOP
    IF v_policy.permissive = 'RESTRICTIVE' THEN
      RAISE NOTICE '  Unrelated RESTRICTIVE policy kept as is: % (%)', v_policy.policyname, v_policy.cmd;
    ELSIF (v_policy.policyname || ':' || v_policy.fingerprint) = ANY (c_approved_permissive) THEN
      RAISE NOTICE '  Explicitly approved PERMISSIVE policy kept as is: % (%)', v_policy.policyname, v_policy.cmd;
    ELSE
      v_unapproved := v_unapproved || pg_catalog.format(
        E'\n  %s:%s cmd=%s roles=%s USING=%s WITH CHECK=%s',
        v_policy.policyname, v_policy.fingerprint, v_policy.cmd, v_policy.roles,
        COALESCE(v_policy.qual, '<none>'), COALESCE(v_policy.with_check, '<none>'));
    END IF;
  END LOOP;

  IF v_unapproved <> '' THEN
    RAISE EXCEPTION 'SECURITY BLOCK: unapproved PERMISSIVE policies on storage.objects can bypass the design_images rules. Nothing was changed. Review each one:%', v_unapproved;
  END IF;

  -- Remember the unrelated policies so the final check can prove they are untouched.
  PERFORM pg_catalog.set_config('hoa_storage.unrelated_policies', (
    SELECT COALESCE(pg_catalog.md5(pg_catalog.jsonb_agg(pg_catalog.to_jsonb(p) ORDER BY p.policyname)::TEXT), 'none')
      FROM pg_catalog.pg_policies AS p
     WHERE p.schemaname = 'storage' AND p.tablename = 'objects'
       AND p.policyname NOT IN ('design_images_select', 'design_images_insert', 'design_images_update', 'design_images_delete')
  ), TRUE);

  -- Check 3: Each design_images policy must equal the migrated definition in full:
  -- command, PERMISSIVE, exact role set, complete USING and complete WITH CHECK.
  -- Only whitespace is normalised. Any added, removed, reordered or re-nested
  -- condition is a mismatch.
  FOR v_expected IN
    SELECT * FROM (VALUES
      ('design_images_select', 'SELECT', '(' || c_gate || ')', NULL),
      ('design_images_insert', 'INSERT', NULL, '(' || c_gate || ' AND ' || c_path || ')'),
      ('design_images_update', 'UPDATE', '(' || c_gate || ' AND ' || c_unreferenced || ')',
                                         '(' || c_gate || ' AND ' || c_path || ' AND ' || c_unreferenced || ')'),
      ('design_images_delete', 'DELETE', '(' || c_gate || ' AND ' || c_unreferenced || ')', NULL)
    ) AS e(policyname, cmd, using_expr, check_expr)
  LOOP
    SELECT p.cmd, p.permissive,
           ARRAY(SELECT r::TEXT FROM pg_catalog.unnest(p.roles) AS r ORDER BY 1) AS roles,
           pg_catalog.regexp_replace(p.qual, '\s+', ' ', 'g') AS using_expr,
           pg_catalog.regexp_replace(p.with_check, '\s+', ' ', 'g') AS check_expr
      INTO v_policy
      FROM pg_catalog.pg_policies AS p
     WHERE p.schemaname = 'storage' AND p.tablename = 'objects'
       AND p.policyname = v_expected.policyname;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Pre-flight: policy % does not exist. Nothing was changed. Migration 20261225120000 is not applied, or the policy was edited by hand.', v_expected.policyname;
    END IF;
    IF v_policy.cmd <> v_expected.cmd
       OR v_policy.permissive <> 'PERMISSIVE'
       OR v_policy.roles <> ARRAY['anon', 'authenticated'] THEN
      RAISE EXCEPTION 'Pre-flight: policy % is % % for roles %, expected PERMISSIVE % for {anon,authenticated}. Nothing was changed. Migration 20261225120000 is not applied, or the policy was edited by hand.',
        v_expected.policyname, v_policy.permissive, v_policy.cmd, v_policy.roles, v_expected.cmd;
    END IF;
    IF v_policy.using_expr IS DISTINCT FROM v_expected.using_expr THEN
      RAISE EXCEPTION E'Pre-flight: policy % USING differs from the migrated definition. Nothing was changed. Migration 20261225120000 is not applied, or the policy was edited by hand.\n  actual:   %\n  expected: %',
        v_expected.policyname, v_policy.using_expr, v_expected.using_expr;
    END IF;
    IF v_policy.check_expr IS DISTINCT FROM v_expected.check_expr THEN
      RAISE EXCEPTION E'Pre-flight: policy % WITH CHECK differs from the migrated definition. Nothing was changed. Migration 20261225120000 is not applied, or the policy was edited by hand.\n  actual:   %\n  expected: %',
        v_expected.policyname, v_policy.check_expr, v_expected.check_expr;
    END IF;
    RAISE NOTICE '✓ % matches the migrated definition exactly', v_expected.policyname;
  END LOOP;

  -- Check 4: Storage reference protection can see every design_numbers row.
  -- The restored UPDATE and DELETE policies still look up image_path there. The same
  -- rules as the migration apply, including thumbnail_path, to keep both consistent.
  -- The subquery runs as the calling role under RLS, so a hidden row would make
  -- NOT EXISTS true and silently unprotect its files. Read-only: nothing is granted
  -- or repaired here. Checks run per role and all problems are reported together.
  DECLARE
    v_role TEXT;
    v_column TEXT;
    v_select RECORD;
    v_select_found BOOLEAN := FALSE;
    v_restrictive TEXT;
    v_problems TEXT := '';
  BEGIN
    IF NOT (SELECT c.relrowsecurity FROM pg_catalog.pg_class AS c WHERE c.oid = 'public.design_numbers'::regclass) THEN
      v_problems := v_problems || E'\n  - RLS is disabled on public.design_numbers';
    END IF;

    SELECT p.cmd, p.permissive, p.roles,
           pg_catalog.regexp_replace(p.qual, '\s+', ' ', 'g') AS using_expr
      INTO v_select
      FROM pg_catalog.pg_policies AS p
     WHERE p.schemaname = 'public' AND p.tablename = 'design_numbers'
       AND p.policyname = 'design_numbers_select';
    v_select_found := FOUND;
    IF NOT v_select_found THEN
      v_problems := v_problems || E'\n  - policy design_numbers_select does not exist';
    ELSE
      IF v_select.cmd <> 'SELECT' OR v_select.permissive <> 'PERMISSIVE' THEN
        v_problems := v_problems || pg_catalog.format(
          E'\n  - policy design_numbers_select is %s %s, expected PERMISSIVE SELECT', v_select.permissive, v_select.cmd);
      END IF;
      IF v_select.using_expr IS DISTINCT FROM '( SELECT private.has_valid_crm_pin() AS has_valid_crm_pin)' THEN
        v_problems := v_problems || pg_catalog.format(
          E'\n  - policy design_numbers_select USING is not exactly the CRM PIN check: %s', COALESCE(v_select.using_expr, '<none>'));
      END IF;
    END IF;

    FOREACH v_role IN ARRAY ARRAY['anon', 'authenticated'] LOOP
      IF NOT pg_catalog.has_table_privilege(v_role, 'public.design_numbers', 'SELECT') THEN
        v_problems := v_problems || pg_catalog.format(E'\n  - %s has no SELECT on public.design_numbers', v_role);
      END IF;

      FOREACH v_column IN ARRAY ARRAY['image_path', 'thumbnail_path'] LOOP
        IF NOT pg_catalog.has_column_privilege(v_role, 'public.design_numbers', v_column, 'SELECT') THEN
          v_problems := v_problems || pg_catalog.format(E'\n  - %s has no SELECT on public.design_numbers.%s', v_role, v_column);
        END IF;
      END LOOP;

      -- Nested, not AND: PL/pgSQL reads every variable in an expression up front.
      IF v_select_found THEN
        IF NOT (v_select.roles && ARRAY[v_role, 'public']::pg_catalog.name[]) THEN
          v_problems := v_problems || pg_catalog.format(E'\n  - policy design_numbers_select does not apply to %s', v_role);
        END IF;
      END IF;

      -- Policies also apply through role membership, not only when named directly.
      SELECT pg_catalog.string_agg(p.policyname, ', ' ORDER BY p.policyname)
        INTO v_restrictive
        FROM pg_catalog.pg_policies AS p
       WHERE p.schemaname = 'public' AND p.tablename = 'design_numbers'
         AND p.permissive = 'RESTRICTIVE' AND p.cmd IN ('SELECT', 'ALL')
         AND EXISTS (
           SELECT 1 FROM pg_catalog.unnest(p.roles) AS r
            WHERE CASE WHEN r = 'public' THEN TRUE
                       ELSE pg_catalog.pg_has_role(v_role, r, 'USAGE') END);
      IF v_restrictive IS NOT NULL THEN
        v_problems := v_problems || pg_catalog.format(E'\n  - restrictive policies can hide rows from %s: %s', v_role, v_restrictive);
      END IF;
    END LOOP;

    IF v_problems <> '' THEN
      RAISE EXCEPTION 'SECURITY BLOCK: Storage reference protection cannot be verified, because public.design_numbers rows may be hidden or unreadable. No changes should be applied, and none were made. Manual review required:%', v_problems;
    END IF;
  END;
  RAISE NOTICE '✓ Check 4: design_numbers references are fully visible to anon and authenticated';

  RAISE NOTICE '✓ Pre-flight checks passed: Migration 20261225120000 is applied';
  RAISE NOTICE 'Rolling back Storage policies to pre-20261225120000 state...';
  RAISE NOTICE '';
END;
$$;

-- Restore SELECT policy (unchanged by migration, but included for completeness)
DROP POLICY IF EXISTS design_images_select ON storage.objects;
CREATE POLICY design_images_select
  ON storage.objects
  FOR SELECT
  TO anon, authenticated
  USING (
    bucket_id = 'design-images'
    AND (SELECT private.has_valid_crm_pin())
  );

-- Restore INSERT policy (original images only - NO thumbnails)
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

-- Restore UPDATE policy (protects image_path ONLY - NOT thumbnail_path)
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

-- Restore DELETE policy (protects image_path ONLY - NOT thumbnail_path)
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

-- Post-rollback verification: Ensure exact restoration
DO $$
DECLARE
  c_gate CONSTANT TEXT := $e$(bucket_id = 'design-images'::text) AND ( SELECT private.has_valid_crm_pin() AS has_valid_crm_pin)$e$;
  c_path CONSTANT TEXT := $e$(name ~* '^(saree|choli|navratri|other)/[a-z0-9_-]+\.(jpg|jpeg|png|webp)$'::text)$e$;
  c_unreferenced CONSTANT TEXT := $e$(NOT (EXISTS ( SELECT 1 FROM public.design_numbers d WHERE (d.image_path = objects.name))))$e$;
  v_expected RECORD;
  v_policy RECORD;
BEGIN
  -- Verification 1: Each design_images policy must equal the baseline definition in full:
  -- command, PERMISSIVE, exact role set, complete USING and complete WITH CHECK.
  -- Only whitespace is normalised. Any added, removed, reordered or re-nested
  -- condition is a mismatch.
  FOR v_expected IN
    SELECT * FROM (VALUES
      ('design_images_select', 'SELECT', '(' || c_gate || ')', NULL),
      ('design_images_insert', 'INSERT', NULL, '(' || c_gate || ' AND ' || c_path || ')'),
      ('design_images_update', 'UPDATE', '(' || c_gate || ' AND ' || c_unreferenced || ')',
                                         '(' || c_gate || ' AND ' || c_path || ' AND ' || c_unreferenced || ')'),
      ('design_images_delete', 'DELETE', '(' || c_gate || ' AND ' || c_unreferenced || ')', NULL)
    ) AS e(policyname, cmd, using_expr, check_expr)
  LOOP
    SELECT p.cmd, p.permissive,
           ARRAY(SELECT r::TEXT FROM pg_catalog.unnest(p.roles) AS r ORDER BY 1) AS roles,
           pg_catalog.regexp_replace(p.qual, '\s+', ' ', 'g') AS using_expr,
           pg_catalog.regexp_replace(p.with_check, '\s+', ' ', 'g') AS check_expr
      INTO v_policy
      FROM pg_catalog.pg_policies AS p
     WHERE p.schemaname = 'storage' AND p.tablename = 'objects'
       AND p.policyname = v_expected.policyname;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Post-rollback verification failed: policy % does not exist. All changes are rolled back.', v_expected.policyname;
    END IF;
    IF v_policy.cmd <> v_expected.cmd
       OR v_policy.permissive <> 'PERMISSIVE'
       OR v_policy.roles <> ARRAY['anon', 'authenticated'] THEN
      RAISE EXCEPTION 'Post-rollback verification failed: policy % is % % for roles %, expected PERMISSIVE % for {anon,authenticated}. All changes are rolled back.',
        v_expected.policyname, v_policy.permissive, v_policy.cmd, v_policy.roles, v_expected.cmd;
    END IF;
    IF v_policy.using_expr IS DISTINCT FROM v_expected.using_expr THEN
      RAISE EXCEPTION E'Post-rollback verification failed: policy % USING differs from the baseline definition. All changes are rolled back.\n  actual:   %\n  expected: %',
        v_expected.policyname, v_policy.using_expr, v_expected.using_expr;
    END IF;
    IF v_policy.check_expr IS DISTINCT FROM v_expected.check_expr THEN
      RAISE EXCEPTION E'Post-rollback verification failed: policy % WITH CHECK differs from the baseline definition. All changes are rolled back.\n  actual:   %\n  expected: %',
        v_expected.policyname, v_policy.check_expr, v_expected.check_expr;
    END IF;
    RAISE NOTICE '✓ % matches the baseline definition exactly', v_expected.policyname;
  END LOOP;

  -- Verification 2: Unrelated policies (restrictive or approved) are identical to
  -- the pre-flight snapshot, so the final inventory is exactly those plus our four.
  IF pg_catalog.current_setting('hoa_storage.unrelated_policies') IS DISTINCT FROM (
    SELECT COALESCE(pg_catalog.md5(pg_catalog.jsonb_agg(pg_catalog.to_jsonb(p) ORDER BY p.policyname)::TEXT), 'none')
      FROM pg_catalog.pg_policies AS p
     WHERE p.schemaname = 'storage' AND p.tablename = 'objects'
       AND p.policyname NOT IN ('design_images_select', 'design_images_insert', 'design_images_update', 'design_images_delete')
  ) THEN
    RAISE EXCEPTION 'Post-rollback verification failed: unrelated storage.objects policies changed during this transaction. All changes are rolled back.';
  END IF;
  RAISE NOTICE '✓ Unrelated storage.objects policies are unchanged';

  RAISE NOTICE '';
  RAISE NOTICE '═══════════════════════════════════════════════════════════';
  RAISE NOTICE '✓ Rollback completed successfully';
  RAISE NOTICE '═══════════════════════════════════════════════════════════';
  RAISE NOTICE '';
  RAISE NOTICE 'Storage policies restored to pre-20261225120000 state:';
  RAISE NOTICE '  SELECT:  Allows reading all files with valid CRM PIN';
  RAISE NOTICE '  INSERT:  Allows original images only (thumbnails BLOCKED)';
  RAISE NOTICE '  UPDATE:  Protects image_path only (thumbnails UNPROTECTED)';
  RAISE NOTICE '  DELETE:  Protects image_path only (thumbnails UNPROTECTED)';
  RAISE NOTICE '';
  RAISE NOTICE '⚠ SECURITY WARNING:';
  RAISE NOTICE '  Thumbnails referenced in design_numbers.thumbnail_path';
  RAISE NOTICE '  are NO LONGER PROTECTED from deletion or modification.';
  RAISE NOTICE '';
  RAISE NOTICE '⚠ FUNCTIONALITY WARNING:';
  RAISE NOTICE '  Thumbnail uploads will now FAIL until migration 20261225120000';
  RAISE NOTICE '  is re-applied.';
  RAISE NOTICE '';
END;
$$;

COMMIT;
