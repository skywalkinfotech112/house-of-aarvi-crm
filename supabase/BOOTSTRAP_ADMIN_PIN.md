# Admin Authorization PIN Bootstrap (Permanent Delete)

`public.safe_permanent_delete_record()` is **fail-closed**: until an Admin PIN is configured out-of-band in `private.app_config`, **Permanent Delete is disabled for everyone** (ordinary staff using the shared CRM PIN can only soft-delete and restore via Trash).

## Security Rules
- Run this procedure **yourself in your own local Windows PowerShell window**, outside AI chats, agent tools, and Git.
- Never enter or print the plaintext Admin PIN, salt, or hash in terminal output, prompts, MCP tool arguments, shell command arguments, migration files, logs, or Git.
- Use a **strong Admin PIN** different from the shared Staff Login PIN, and store the PIN only in your password manager.
- Temporary files are created outside the repository under `%LOCALAPPDATA%\hoa-admin-pin-temp` with user-only ACLs.
- Bookings with **any** payment or refund history remain hard-blocked (`P2052`) even with Admin authorization.
- Configuring or rotating the Admin PIN never requires modifying `private.has_valid_admin_pin()`, `public.verify_admin_pin()`, or any other RPC source code.

---

## Step 1 — Create a Restricted Temporary Directory Outside Git

```powershell
$dir = Join-Path $env:LOCALAPPDATA "hoa-admin-pin-temp"
New-Item -ItemType Directory -Path $dir -Force | Out-Null
$me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
icacls $dir /inheritance:r /grant:r "${me}:(OI)(CI)F" | Out-Null
```

This restricts directory access to your Windows account **before** any sensitive file is written.

---

## Step 2 — Generate Salt & SHA-256 Hash With Zero Terminal Echo

This script uses hidden `getpass` input with confirmation, cryptographically secure randomness (`secrets.token_hex(16)`), and the exact `sha256(salt + ':' + pin)` lowercase hex algorithm checked by `private.has_valid_admin_pin()`. It prints **only** a completion notice — never the PIN, salt, or hash.

```powershell
$script = Join-Path $dir "gen_admin_pin.py"
@'
import getpass, hashlib, os, secrets, sys

out_path = os.path.join(os.environ["LOCALAPPDATA"], "hoa-admin-pin-temp", "set_admin_pin.sql")

pin1 = getpass.getpass("Enter new Admin PIN (hidden): ").strip()
pin2 = getpass.getpass("Confirm Admin PIN (hidden): ").strip()
if not pin1:
    sys.exit("Aborted: Admin PIN cannot be empty.")
if pin1 != pin2:
    sys.exit("Aborted: Admin PIN entries did not match.")

salt = secrets.token_hex(16)
digest = hashlib.sha256(f"{salt}:{pin1}".encode("utf-8")).hexdigest()
del pin1, pin2

sql = (
    "BEGIN;\n"
    "INSERT INTO private.app_config (key, value_hash, updated_at)\n"
    "VALUES\n"
    f"  ('crm_admin_pin_salt', '{salt}', NOW()),\n"
    f"  ('crm_admin_pin_hash', '{digest}', NOW())\n"
    "ON CONFLICT (key) DO UPDATE\n"
    "SET value_hash = EXCLUDED.value_hash,\n"
    "    updated_at = NOW();\n"
    "COMMIT;\n"
)

fd = os.open(out_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
    f.write(sql)

del salt, digest, sql
print("OK: Protected SQL file created (no secrets displayed).")
'@ | Set-Content -Path $script -Encoding UTF8

python $script
```

*(Uses `python` rather than the WindowsApps `python3` alias on Windows. On macOS/Linux, run the equivalent Python block writing to a `0700` temp directory outside the repository.)*

---

## Step 3 — Transfer Only `salt` and `hash` to Production (`sincdpbfmckrbsenezmh`)

The plaintext PIN never leaves your local terminal memory; `set_admin_pin.sql` holds only the salt and salted SHA-256 hash. Choose **one** transfer option:

### Option A — Supabase Dashboard SQL Editor (No Local DB Password Required)
1. Copy the SQL to your clipboard without echoing it (avoid having Windows Clipboard History `Win+V` enabled):
   ```powershell
   $out = Join-Path $dir "set_admin_pin.sql"
   Get-Content -Raw $out | Set-Clipboard
   ```
   *(Or open `notepad.exe $out` and copy from Notepad.)*
2. Open **Supabase Dashboard → `sincdpbfmckrbsenezmh` → SQL Editor**, paste into a new unsaved tab, and click **Run**.
3. Close that tab without saving it as a snippet.
4. Clear the clipboard immediately:
   ```powershell
   Add-Type -AssemblyName System.Windows.Forms
   [System.Windows.Forms.Clipboard]::Clear()
   ```
   *Note:* Supabase Dashboard query history may retain the pasted SQL statement (`salt` + `hash` only, never the plaintext PIN) until cleared.

### Option B — Direct `psql -f` (Avoids SQL Editor History)
If `psql` is installed and your connection credentials are stored via `~/.pgpass` or entered interactively (never inside shell arguments):
```powershell
psql -v ON_ERROR_STOP=1 -f (Join-Path $dir "set_admin_pin.sql")
```

---

## Step 4 — Verify (Non-Secret) & Clean Up Temporary Files

1. Confirm both configuration keys exist without reading `value_hash`:
   ```sql
   SELECT key, updated_at IS NOT NULL AS configured
   FROM private.app_config
   WHERE key LIKE 'crm_admin_pin%'
   ORDER BY key;
   ```
   Expect 2 rows: `crm_admin_pin_hash` and `crm_admin_pin_salt`.

2. Best-effort overwrite and delete the temporary folder *(note: NTFS/SSD wear-leveling prevents guaranteed physical sector erasure, though the file never contained the plaintext PIN)*:
   ```powershell
   $out = Join-Path $dir "set_admin_pin.sql"
   if (Test-Path $out) {
     $len = (Get-Item $out).Length
     $buf = New-Object byte[] ([Math]::Max($len, 1024))
     [System.IO.File]::WriteAllBytes($out, $buf)
   }
   Remove-Item -Path $dir -Recurse -Force
   ```

3. Verify the **correct** Admin PIN locally in the CRM UI: **Trash / Recycle Bin → Admin Unlock**. Verify an **incorrect** Admin PIN is rejected.
