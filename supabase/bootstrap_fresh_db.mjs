#!/usr/bin/env node
// Deterministic fresh-database bootstrapper for House of Aarvi CRM.
// Runs tracked migrations in supabase/migration-order.json dependency order
// without rewriting historical deployed migrations (2024* timestamps).
//
// Usage (LOCAL / STAGING ONLY — refuses remote production host):
//   node supabase/bootstrap_fresh_db.mjs --docker-container <name> --db <dbname>
//   node supabase/bootstrap_fresh_db.mjs --psql-url postgres://postgres:...@127.0.0.1:54322/postgres

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { execFileSync } from 'node:child_process';

const here = path.dirname(fileURLToPath(import.meta.url));
const manifest = JSON.parse(fs.readFileSync(path.join(here, 'migration-order.json'), 'utf8'));
const migDir = path.join(here, 'migrations');

const args = process.argv.slice(2);
const flag = name => {
  const idx = args.indexOf(name);
  return idx >= 0 && idx + 1 < args.length ? args[idx + 1] : '';
};

const container = flag('--docker-container');
const dbName = flag('--db');
const psqlUrl = flag('--psql-url');
const dryRun = args.includes('--dry-run');

if (psqlUrl && /sincdpbfmckrbsenezmh|supabase\.co/i.test(psqlUrl)) {
  console.error('REFUSED: bootstrap_fresh_db.mjs is for fresh local/staging databases only, never production.');
  process.exit(2);
}

if (!dryRun && !container && !psqlUrl) {
  console.error('Specify --docker-container <name> --db <dbname>, --psql-url <local_url>, or --dry-run.');
  process.exit(1);
}

for (let i = 0; i < manifest.fresh_install_order.length; i++) {
  const file = manifest.fresh_install_order[i];
  const fullPath = path.join(migDir, file);
  if (!fs.existsSync(fullPath)) {
    throw new Error(`Missing migration listed in migration-order.json: ${file}`);
  }
  if (dryRun) {
    console.log(`[DRY-RUN ${String(i + 1).padStart(2, '0')}/${manifest.fresh_install_order.length}] ${file}`);
    continue;
  }
  const sql = fs.readFileSync(fullPath, 'utf8');
  if (container) {
    execFileSync(
      'docker',
      ['exec', '-i', container, 'psql', '-U', 'postgres', '-d', dbName || 'postgres', '-v', 'ON_ERROR_STOP=1'],
      { input: sql, stdio: ['pipe', 'inherit', 'inherit'] }
    );
  } else {
    execFileSync('psql', [psqlUrl, '-v', 'ON_ERROR_STOP=1'], { input: sql, stdio: ['pipe', 'inherit', 'inherit'] });
  }
  console.log(`[APPLIED ${String(i + 1).padStart(2, '0')}/${manifest.fresh_install_order.length}] ${file}`);
}

console.log(dryRun
  ? `OK: Verified all ${manifest.fresh_install_order.length} migration files exist in deterministic order.`
  : 'OK: Fresh database schema complete. Next step: configure CRM PIN & Admin PIN out-of-band using BOOTSTRAP_CRM_PIN.md and BOOTSTRAP_ADMIN_PIN.md.');
