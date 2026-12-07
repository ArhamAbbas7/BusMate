// Set account passwords from stdin, one "email password" pair per line (passwords never appear in
// the process list). Used by the AWS deploy to replace the demo passwords on a public server.
// Stop the server first when using the embedded database: PGlite allows only one process.
//
//   printf 'dev@evbus.local S0me-long-pass\n' | node src/scripts/set-passwords.js
import { hashPassword } from '../lib/auth.js';
import { closeDb, initDb, query } from '../db/index.js';

let input = '';
for await (const chunk of process.stdin) input += chunk;
const pairs = input
  .split(/\r?\n/)
  .map((l) => l.trim())
  .filter(Boolean)
  .map((l) => l.split(/\s+/));

await initDb();
let failed = 0;
for (const [email, password] of pairs) {
  if (!email || !password || password.length < 10) {
    console.log(`skipped ${email || '(blank)'}: password must be at least 10 characters`);
    failed++;
    continue;
  }
  const r = await query(`UPDATE users SET password_hash = $2 WHERE lower(email) = lower($1)`, [email, await hashPassword(password)]);
  console.log(r.rowCount ? `updated ${email}` : `no account ${email}`);
}
await closeDb();
process.exit(failed ? 1 : 0);
