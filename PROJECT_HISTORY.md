# House of Aarvi CRM — Consolidated Project, Migration & Rollout History

**Project:** `d:\vip docu\house of aarvi`  
**Production Supabase:** `sincdpbfmckrbsenezmh`  
**Production GitHub Pages:** `https://skywalkinfotech112.github.io/house-of-aarvi-crm/`  
**Private Git Origin:** `https://github.com/ZenziApp/house-of-aarvi-crm.git`  
**Last Updated:** 2026-12-23

> For the latest active reference documents, see:
> - [supabase-final-complete-audit.md](file:///d:/vip%20docu/house%20of%20aarvi/supabase-final-complete-audit.md)
> - [supabase-final-test-report.md](file:///d:/vip%20docu/house%20of%20aarvi/supabase-final-test-report.md)
> - [supabase-final-production-readiness-report.md](file:///d:/vip%20docu/house%20of%20aarvi/supabase-final-production-readiness-report.md)
> - [supabase-m2b-production-rollout-report.md](file:///d:/vip%20docu/house%20of%20aarvi/supabase-m2b-production-rollout-report.md)

---

## 1. Chronological Migration & Production Rollout History

### Phase 1 — Initial Schema & Out-of-Band Baseline (2026-12-17 to 2026-12-19)
- `20261217075605_init_house_of_aarvi_crm.sql`: Base `bookings` table, `private.app_config`, `private.has_valid_crm_pin()`, `public.verify_crm_pin()`, `private.guard_booking_writes()` overlap trigger, and PIN-gated RLS policies. *(Locally redacted per `supabase/BOOTSTRAP_CRM_PIN.md` so plaintext PIN/salt are never stored in Git.)*
- `20261217083017_add_split_payments_deposit_staff.sql`: Split GPay/Cash payment columns, security deposit columns, `payment_log` JSONB, and staff attribution (`created_by`, `updated_by`).
- `20261217090410_add_expenses_module.sql`: `public.expenses` table, `touch_expense_updated_at()`, and PIN-gated RLS.
- **Out-of-band production objects (later reconciled in M1/M1b):**
  - `public.design_numbers` (`131` rows in production, `min(created_at) = 2026-12-19T10:37:39Z`) was originally created directly in Supabase without a tracked migration file. Reconstructed idempotently in [20261219100000_add_design_numbers_table.sql](file:///d:/vip%20docu/house%20of%20aarvi/supabase/migrations/20261219100000_add_design_numbers_table.sql) (matching `design_numbers_category_idx`, constraints, RLS, and non-`DELETE` grants).
  - `public.bookings.deposit_refunded` + `bookings_deposit_refund_chk` existed in production without tracked provenance. Reconstructed idempotently in [20261219110000_add_deposit_refunded_baseline.sql](file:///d:/vip%20docu/house%20of%20aarvi/supabase/migrations/20261219110000_add_deposit_refunded_baseline.sql) for fresh-DB rebuilds.

### Phase 2 — Payment Concurrency, Idempotency & Fixed Discounts (2026-12-20 to 2026-12-21)
- `20241221000000_payment_concurrency.sql` & `20241225000000_fix_payment_concurrency.sql`: Introduced `payment_idempotency`, `refund_idempotency`, `safe_collect`, `safe_refund`. *(Historical `2024*` timestamps sort before `20261217*`; solved for fresh rebuilds via [migration-order.json](file:///d:/vip%20docu/house%20of%20aarvi/supabase/migration-order.json) and [bootstrap_fresh_db.mjs](file:///d:/vip%20docu/house%20of%20aarvi/supabase/bootstrap_fresh_db.mjs).)*
- `20261220130000_repair_payment_idempotency.sql` & `20261220150000_add_payment_rpc_repair.sql`: Enforced composite `(booking_id, key)` idempotency, row locks (`FOR UPDATE`), `P2011`/`P2012`/`P2013` errors, and deployed exact 5-arg `safe_collect`/`safe_refund` to production.
- `20261220140000_add_fixed_rental_discounts.sql` & `20261221120000_enable_fixed_rental_discounts.sql`: Enabled `fixed` rental discounts alongside `none`, `percentage`, and `final` in production (`bookings_discount_type_chk`, `bookings_discount_values_chk`).
- **Concurrency Verification (`verify_7f9a01b945fa`):** All 6 overlapping-session race scenarios passed in local PostgreSQL 17.12 (`P2011`, `P2012`, `P2013`, same-key idempotency, collection vs refund, stale edit CAS).

### Phase 3 — Refund Details, Reversal/Recovery, Append-Only History & Trash (2026-12-22)
- `20261222075354_add_refund_details_to_safe_refund.sql`: Added 9-arg `safe_refund` (`p_refund_date`, `p_paid_to`, `p_transaction_id`, `p_note`) and revoked legacy 5-arg `safe_refund` from `anon`/`authenticated`.
- `20261222075831_add_refund_reversal_recovery.sql`: Added `private.refund_adjustment_idempotency` and `safe_adjust_refund()` (`SECURITY DEFINER`) for unpaid reversals (`P2035`) and cash/GPay recoveries (`P2036`).
- `20261222090837_append_only_payment_and_return_history.sql`: Enforced append-only `payment_log` trigger (`P2040`), `safe_create_booking` (17 args), `safe_collect` (6 args with `p_payment_date`), and `safe_mark_returned` (`actual_return_date` separate from deposit refund).
- `20261222105847_centralized_trash_recycle_bin.sql` & `20261222130258_allow_admin_permanent_delete_bookings.sql`: Added soft-delete columns (`deleted_at`, `deleted_by`, `deletion_reason`), `private.deletion_audit_log`, `private.has_valid_admin_pin()`, `public.verify_admin_pin()`, `safe_trash_*`, `safe_restore_*`, `safe_permanent_delete_record()` (Admin-PIN gated, full audit snapshot), and revoked direct `DELETE` on `bookings`, `expenses`, `design_numbers`.
- **Migration History Reconciliation:** Reconciled local migration filenames (`20261217075605` through `20261222130258`) with production's `supabase_migrations.schema_migrations` (`14` rows) and documented offline SHA-256 PIN bootstrap in [BOOTSTRAP_CRM_PIN.md](file:///d:/vip%20docu/house%20of%20aarvi/supabase/BOOTSTRAP_CRM_PIN.md) and [BOOTSTRAP_ADMIN_PIN.md](file:///d:/vip%20docu/house%20of%20aarvi/supabase/BOOTSTRAP_ADMIN_PIN.md).

### Phase 4 — M0 Rollout: Design Prices/Images & Work Reminders (2026-12-23)
- **Migrations Applied to Production (`sincdpbfmckrbsenezmh`):**
  1. `20261222164500_add_design_prices_and_images.sql` — Added nullable `rent_price`, `buy_price`, `image_path`, `note`, `updated_by`, `updated_at` on `design_numbers`; created private `design-images` Storage bucket (`5 MB`, JPEG/PNG/WebP) with PIN-gated RLS (`design_images_update` & `design_images_delete` enforce `NOT EXISTS` referenced guard); added `safe_create_design` & `safe_update_design`.
  2. `20261223003000_add_work_reminders.sql` — Added `public.reminders` (standalone + booking-linked), `safe_save_reminder`, `safe_set_reminder_status`, and updated `safe_permanent_delete_record` to snapshot linked reminders before cascade delete.
- **M0 Local Validation:** `254/254 PASS` (implementation) and `329/329 PASS` across 15 suites (rollout).
- **M0 Production Probes:** `11/11 PASS` fail-closed probes; `131` `design_numbers` preserved intact (`MD5 8de3f92c5faa726027aa8e4a0c96ebd3`).
- **M0 Post-Deployment Frontend Check:** Confirmed GitHub Pages served `index.html` (`380,788` B, matching local except 1 trailing `\n`), `0` console errors, `0` exceptions.

### Phase 5 — M1b, M2a, M3 & M2b Final Hardening & Lockdown (2026-12-23)
- **Complete Audit & Hardening Fixes:** Identified and resolved direct REST write exposure, missing `deleted_at IS NULL` (`P2053`) guards on financial/return RPCs, unbounded `syncFromCloud()` 1,000-row cliff, partial sync masking as `Live`, browser-only cleanup queue, missing Audit Log viewer, missing `app_settings` table, `money()` negative formatting, CSV formula injection, `Asia/Kolkata` `today()`, SRI on `supabase-js@2.120.1`, and deterministic fresh-DB replay (`bootstrap_fresh_db.mjs` + `migration-order.json`).
- **Zero-Downtime Two-Step Production Rollout:**
  1. **M2a (`20261223020000_m2a_rpcs_guards_and_hardening.sql`)** deployed first (`Exit 0`): backward-compatible with live M0 `index.html` while converting `safe_create_booking`, `safe_collect`, `safe_refund`, `safe_mark_returned` to `SECURITY DEFINER` (`search_path=""`), adding `P2053` guards, adding `safe_update_booking`, `safe_create_expense`, `safe_update_expense`, 10-arg `safe_update_design`, `safe_list_deletion_audit_log`, `private.pending_storage_cleanups`, and `public.app_settings`, and enabling RLS on `private.app_config`.
  2. **Frontend Upload Verified:** Owner uploaded updated `index.html` (`407,224` B live vs `407,223` B local, exact match minus trailing `\n`, `0` direct writes, logo `3168×1188` unchanged, `0` console errors).
  3. **M2b (`20261223021000_m2b_revoke_direct_writes.sql`)** deployed (`Exit 0`): dropped direct write RLS policies and revoked `INSERT`/`UPDATE`/`DELETE`/`TRUNCATE`/`REFERENCES`/`TRIGGER` on all 7 `public` tables (`bookings`, `expenses`, `design_numbers`, `reminders`, `payment_idempotency`, `refund_idempotency`, `app_settings`), leaving PIN-gated `SELECT` only.

---

## 2. Key Security & Architectural Decisions

1. **Shared Staff PIN (`11899`) vs Admin PIN:** Staff login uses a shared CRM PIN (`private.has_valid_crm_pin()`) plus an application-provided Staff Name (`p_staff`, required and bounded to `<= 60` chars). Staff Name is an attribution field, not independently verified individual identity. Permanent deletion, Audit Log viewing, and `app_settings` writes additionally require server-verified Admin PIN (`private.has_valid_admin_pin()`).
2. **Offline PIN Bootstrap:** Plaintext PINs and salts are never committed to Git or migration files; `private.app_config` hashes are bootstrapped offline per `BOOTSTRAP_CRM_PIN.md` and `BOOTSTRAP_ADMIN_PIN.md`.
3. **RPC-Only Writes (`M2b`):** All browser mutations route through `SECURITY DEFINER` RPCs (`SET search_path = ''`, schema-qualified `pg_catalog.` calls, PIN check first). Legacy 5-arg `safe_refund` remains revoked from `anon`/`authenticated`.
4. **Private Storage Cleanup:** `design-images` is private (`public = false`) with 5 MB / MIME / path-regex / referenced-image checks; orphaned post-delete cleanup retries persist in `private.pending_storage_cleanups` with `localStorage` offline fallback.
5. **Tracking Note on `schema_migrations`:** M0, M2a, and M2b were applied transactionally via `supabase db query --remote --file ... --yes` (avoiding `db push` / `migration repair`). `supabase_migrations.schema_migrations` still lists the 14 reconciled entries through `20261222130258`, while all M0/M2a/M2b objects are live and verified in production.

---

## 3. Production Backups & Data-Integrity Checksums

All automated JSON backups exclude `private.app_config` secret hashes (`value_hash`) and are stored outside Git:

| Backup / Milestone | Path | Size (B) | SHA-256 | Verified State |
|---|---|---|---|---|
| Pre-Fixed-Discount Logical Backup (2026-12-21) | `C:\Users\Skywalk\.copilot\session-state\00b4017f-e1d2-4c97-9...\...` | — | Encrypted scoped logical backup | Restore-tested before `20261221120000` |
| **Pre-M0 Backup** (`prod_backup_pre_m0_20261223.json`) | `C:\Users\Skywalk\.gemini\antigravity\brain\5f7bcae3-0bbe-4fe5-84f2-d305362ddf5b\scratch\prod_backup_pre_m0_20261223.json` | `89,048` | `ba10ed9ad0747797ad2ddfa697ca204fa11ab9f4b4f7d1f9d22cfcc404ab3a5a` | `design_numbers: 131` (`8de3f92c5faa726027aa8e4a0c96ebd3`), `audit: 15` (`caa618cadd2dfea22e64bda3a91e22c9`), `bookings: 0`, `expenses: 0` |
| **Pre-M2a Backup** (`prod_backup_pre_m2a_20261223.json`) | `C:\Users\Skywalk\.gemini\antigravity\brain\5f7bcae3-0bbe-4fe5-84f2-d305362ddf5b\scratch\prod_backup_pre_m2a_20261223.json` | `102,570` | `c95ee7d792acc9800d2052cc7f36b74ea9b1b3b896c4ebf1d8be9329018d3560` | `design_numbers: 131`, `audit: 15`, `reminders: 0`, `app_config_keys: 3` |
| **Pre-M2b Backup** (`prod_backup_pre_m2b_20261223.json`) | `C:\Users\Skywalk\.gemini\antigravity\brain\5f7bcae3-0bbe-4fe5-84f2-d305362ddf5b\scratch\prod_backup_pre_m2b_20261223.json` | `103,603` | `3888ec06a5b25a097c05484e3f6ac961c7617d282396b74612115b1f586bafa2` | `design_numbers: 131` (`8de3f92c5faa726027aa8e4a0c96ebd3`), `audit: 15` (`caa618cadd2dfea22e64bda3a91e22c9`), `app_settings: 3`, `bookings: 0`, `expenses: 0`, `reminders: 0` |

---

## 4. Verification Summary

- **Local Automated Suites:** **334/334 PASS, 0 FAIL** across all 16 test suites (`test_final_integration_cdp.mjs` 22/22, `test_trash.mjs` 56/56, `test_fresh_history.mjs` 22/22, `test_integration.mjs` 35/35, `test_designs_full_cdp.mjs` 40/40, `test_work_reminders_audit_cdp.mjs` 24/24, `test_work_reminders_cdp.mjs` 18/18, `run_e2e_cdp.mjs` 28/28, `test_records_date_filter_cdp.mjs` 19/19, `test_topnav_cdp.mjs` 15/15, `test_ui_fixes_cdp.mjs` 14/14, `test_dash_quick_cdp.mjs` 11/11, `test_logo_cdp.mjs` 11/11, `test_return_ui.mjs` 7/7, `test_m0_m1_targeted.mjs` 7/7, `test_dash_exp_swap_cdp.mjs` 5/5) + `audit_index.mjs` static/SRI/syntax audit.
- **Production Post-M2b Probes:** All 7 `public` tables confirmed `SELECT`-only for `anon`/`authenticated` (`401 42501` on direct `POST`/`PATCH`/`DELETE`, `200 []` on unauthenticated `GET`), all 15 unauthenticated RPC probes failed closed (`400 P2030` / `401 42501`), and all production row counts & MD5 checksums matched pre-rollout backups exactly.
