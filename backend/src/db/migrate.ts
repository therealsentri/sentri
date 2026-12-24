import { readFile, readdir } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import pg from 'pg';
import { FieldCrypto } from '../lib/field-crypto.js';

export function createPool(databaseUrl: string): pg.Pool {
  // bigint columns hold epoch-ms values, which fit safely in a JS number.
  pg.types.setTypeParser(20, (v) => Number(v));
  const pool = new pg.Pool({
    connectionString: databaseUrl,
    max: 10,
    connectionTimeoutMillis: 10_000,
    idleTimeoutMillis: 30_000,
    // A request that runs far longer than any real one is stuck; stop it instead of piling up connections.
    statement_timeout: 20_000,
  });
  // The database can restart (maintenance, a failover). An idle connection that drops then emits an error, and an
  // unhandled one would stop the whole server. The pool replaces the connection by itself; just note it.
  pool.on('error', (err) => console.error('database connection dropped:', err instanceof Error ? err.message : 'unknown'));
  return pool;
}

/**
 * Re-encrypts legacy plaintext chat bodies staged by migration 019 using the
 * same FieldCrypto key as phone_enc / name_enc / media_data, then drops the
 * staging table. The database never sees DATA_KEY, so this finishes what SQL
 * cannot do: turning staged plaintext into AES-256-GCM ciphertext.
 */
export async function backfillChatBodies(pool: pg.Pool, fc: FieldCrypto): Promise<number> {
  const t = await pool.query('SELECT to_regclass(\'chat_body_backfill\') AS name');
  if (!t.rows[0]?.name) return 0;
  let done = 0;
  for (;;) {
    const staged = await pool.query('SELECT id, body_plain FROM chat_body_backfill LIMIT 500');
    if (staged.rows.length === 0) break;
    for (const r of staged.rows) {
      const enc = fc.encrypt(String(r.body_plain ?? ''));
      await pool.query(
        'UPDATE chat_messages SET body_enc = $2 WHERE id = $1 AND (body_enc IS NULL OR body_enc = $3)',
        [r.id, enc, Buffer.alloc(0)],
      );
      await pool.query('DELETE FROM chat_body_backfill WHERE id = $1', [r.id]);
      done++;
    }
  }
  await pool.query('DROP TABLE IF EXISTS chat_body_backfill');
  return done;
}

/** Applies *.sql files in order, each in its own transaction, recording what ran. */
export async function migrate(
  pool: pg.Pool,
  dir = new URL('./migrations/', import.meta.url),
  fc?: FieldCrypto,
): Promise<string[]> {
  await pool.query(
    'CREATE TABLE IF NOT EXISTS schema_migrations (name TEXT PRIMARY KEY, applied_at TIMESTAMPTZ NOT NULL DEFAULT now())',
  );
  const done = new Set((await pool.query('SELECT name FROM schema_migrations')).rows.map((r) => r.name as string));
  const files = (await readdir(dir)).filter((f) => f.endsWith('.sql')).sort();
  const applied: string[] = [];
  for (const f of files) {
    if (done.has(f)) continue;
    const sql = await readFile(new URL(f, dir), 'utf8');
    const c = await pool.connect();
    try {
      await c.query('BEGIN');
      await c.query(sql);
      await c.query('INSERT INTO schema_migrations(name) VALUES ($1)', [f]);
      await c.query('COMMIT');
      applied.push(f);
    } catch (err) {
      await c.query('ROLLBACK');
      throw err;
    } finally {
      c.release();
    }
  }
  if (fc) await backfillChatBodies(pool, fc);
  return applied;
}

// `npm run migrate` (dev) / `npm run migrate:prod`
if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const url = process.env.DATABASE_URL;
  if (!url) {
    console.error('DATABASE_URL is required');
    process.exit(1);
  }
  const pool = createPool(url);
  const dataKey = process.env.DATA_KEY;
  const indexKey = process.env.PHONE_HMAC_KEY;
  const fc = dataKey && indexKey && /^[0-9a-fA-F]{64}$/.test(dataKey) && /^[0-9a-fA-F]{64}$/.test(indexKey)
    ? new FieldCrypto(dataKey, indexKey)
    : undefined;
  migrate(pool, undefined, fc)
    .then((a) => console.log(a.length ? `applied: ${a.join(', ')}` : 'up to date'))
    .catch((e) => {
      console.error('migration failed:', e instanceof Error ? e.message : e);
      process.exitCode = 1;
    })
    .finally(() => pool.end());
}
