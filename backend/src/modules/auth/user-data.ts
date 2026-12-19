import type pg from 'pg';
import type { FieldCrypto } from '../../lib/field-crypto.js';

export interface UserDataSnapshot {
  data: Record<string, string>;
  at: number;
}

/** Encrypted per-user backup of the keys that live only on the phone. */
export interface UserDataStore {
  read(userId: string): Promise<UserDataSnapshot | null>;
  write(userId: string, snapshot: UserDataSnapshot): Promise<void>;
}

export class PgUserData implements UserDataStore {
  constructor(private readonly pool: pg.Pool, private readonly crypto: FieldCrypto) {}

  async read(userId: string): Promise<UserDataSnapshot | null> {
    const r = await this.pool.query('SELECT data_enc FROM user_data WHERE user_id=$1', [userId]);
    const row = r.rows[0] as { data_enc?: Buffer } | undefined;
    if (!row?.data_enc) return null;
    try {
      const parsed = JSON.parse(this.crypto.decrypt(row.data_enc)) as Partial<UserDataSnapshot>;
      if (!parsed || typeof parsed !== 'object' || !parsed.data || typeof parsed.data !== 'object') return null;
      return { data: parsed.data as Record<string, string>, at: typeof parsed.at === 'number' ? parsed.at : 0 };
    } catch {
      return null; // a corrupt old blob must never break sign-in
    }
  }

  async write(userId: string, snapshot: UserDataSnapshot): Promise<void> {
    const enc = this.crypto.encrypt(JSON.stringify(snapshot));
    await this.pool.query(
      `INSERT INTO user_data(user_id, data_enc, updated_at) VALUES($1,$2,$3)
       ON CONFLICT(user_id) DO UPDATE SET data_enc=EXCLUDED.data_enc, updated_at=EXCLUDED.updated_at`,
      [userId, enc, snapshot.at],
    );
  }
}

export class MemoryUserData implements UserDataStore {
  private readonly rows = new Map<string, UserDataSnapshot>();
  async read(userId: string) {
    const s = this.rows.get(userId);
    return s ? { data: { ...s.data }, at: s.at } : null;
  }
  async write(userId: string, snapshot: UserDataSnapshot) {
    this.rows.set(userId, { data: { ...snapshot.data }, at: snapshot.at });
  }
}
