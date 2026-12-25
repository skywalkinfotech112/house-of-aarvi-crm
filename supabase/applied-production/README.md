# SQL applied to production on 2026-12-25

Each file was run once, in this order. Do not run them again.

1. `01_restore_m2b_design_numbers.sql` - closes direct writes to `design_numbers`
2. `02_restore_rpc_functions.sql` - restores two RPC functions
3. `../migrations/20261225120000_fix_storage_policies_for_thumbnails.sql` - Storage policies for thumbnails
4. `03_link_existing_thumbnails.sql` - links 79 thumbnails to their designs

**Never run `supabase db push` on this project.** These files and the four `20261223*`
migrations are not recorded in Supabase's migration history. Re-running older migrations
has already undone security fixes once.
