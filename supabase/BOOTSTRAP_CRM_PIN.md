# Secure CRM PIN Bootstrap (Fresh Databases Only)

The live CRM PIN and salt are intentionally **redacted** from [20261217075605_init_house_of_aarvi_crm.sql](migrations/20261217075605_init_house_of_aarvi_crm.sql) so secrets are never stored in version control.

> **Do not run these steps on the already-configured production database** unless you intentionally intend to rotate the CRM PIN and update the corresponding salt in `private.has_valid_crm_pin()`.

## Critical Security Rules
- **Always compute the SHA-256 hash offline** before executing SQL.
- **Never enter the plaintext PIN** into:
  - the Supabase SQL Editor (saved in query history)
  - terminal command arguments or shell history
  - migration SQL files
  - Git commits or logs
- Generate a unique, random salt (`<CRM_PIN_SALT>`) and store both the salt and shared CRM PIN (`<CRM_PIN>`) only in your password manager / secret store.

## Step 1 — Compute the SHA-256 Hash Offline (Hidden Input)

Run this locally using hidden input (no command-line arguments, no echoed PIN, no shell history entry):

```bash
python3 -c "import getpass, hashlib; s=getpass.getpass('Salt: ').strip(); p=getpass.getpass('PIN: ').strip(); print(hashlib.sha256((s+':'+p).encode('utf-8')).hexdigest())"
```

Copy only the resulting 64-character lowercase hex digest (`<CRM_PIN_SHA256_HEX>`). Close or clear the terminal afterward.

## Step 2 — Out-of-Band Database Setup (as database owner)

1. Update `private.has_valid_crm_pin()` with your `<CRM_PIN_SALT>` (replacing `<CRM_PIN_SALT>` from the redacted migration definition):

```sql
CREATE OR REPLACE FUNCTION private.has_valid_crm_pin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM private.app_config c
    WHERE c.key = 'crm_pin_hash'
      AND c.value_hash = pg_catalog.encode(
        pg_catalog.sha256(
          ('<CRM_PIN_SALT>:' || pg_catalog.btrim(COALESCE(
            (NULLIF(pg_catalog.current_setting('request.headers', true), '')::jsonb ->> 'x-crm-pin'),
            ''
          )))::bytea
        ),
        'hex'
      )
  );
$$;
```

2. Seed (or rotate) **only the precomputed hex digest** in `private.app_config`:

```sql
INSERT INTO private.app_config (key, value_hash, updated_at)
VALUES ('crm_pin_hash', '<CRM_PIN_SHA256_HEX>', NOW())
ON CONFLICT (key) DO UPDATE
SET value_hash = EXCLUDED.value_hash,
    updated_at = NOW();
```

## Step 3 — Verify Without Exposing Secrets
- Test `POST /rest/v1/rpc/verify_crm_pin` with a valid `x-crm-pin` header → returns `true`.
- Test with an invalid or missing `x-crm-pin` header → returns `false`.
- Do not paste headers containing the live PIN into logs, tickets, or shell scripts.

## Security Reminder
- Keep `private.app_config` restricted (no `anon`, `authenticated`, or `PUBLIC` privileges).
- Because the CRM uses a shared PIN, the staff name submitted by the app is an attribution label, not cryptographic proof of individual identity.
- Rotating `crm_pin_hash` in `private.app_config` immediately revokes access for clients using the previous PIN.
- **Note for future schema design:** A later forward migration could store `crm_pin_salt` alongside `crm_pin_hash` in `private.app_config` so PIN/salt rotation never requires editing `private.has_valid_crm_pin()` source code.
