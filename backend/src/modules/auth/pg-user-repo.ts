import type { Pool } from 'pg';
import type { Locale, UserPins } from '../../domain/types.js';
import type { FieldCrypto } from '../../lib/field-crypto.js';
import type { OtpRecord, OtpStore } from './otp.js';
import { LiveSosError } from './phone.js';

/**
 * v45: how long a token that was rotated AWAY is still accepted. The refresh
 * protocol rotates on every use, so the server can tell a stolen token from a
 * live one - but there is one honest crash it used to punish: the phone asks for
 * a refresh, the server answers and rotates, and the phone dies (battery, reboot,
 * bad network) BEFORE the answer is saved. The next refresh replays the token the
 * phone still holds, and refusing that replay signed the person out for good -
 * the "Your session ended, so protection is paused" screen Vic hit.
 *
 * Keeping the previous hash for ten minutes turns that race into a non-event:
 * a replayed previous token re-rotates normally. A token two generations old, or
 * a replay after the window, is still refused exactly as before.
 */
export const REFRESH_GRACE_MS = 10 * 60_000;

/** A contact as stored. `isNew` is false when the same number was already on the list (its consent answer is kept). */
export interface SavedContact {
  id: string;
  phone: string;
  locale: Locale;
  isNew: boolean;
}

/** What the owner sees about their contact list. */
export interface ContactSummary {
  id: string;
  phone: string;
  locale: Locale;
  consent: 'pending' | 'accepted' | 'declined';
  /** The person has the app, so an alert can actually reach them. */
  reachable: boolean;
}

export interface UserRepo {
  findOrCreateUserByPhone(phone: string, locale: Locale): Promise<{ userId: string; isNew: boolean }>;
  findUserByPhone(phone: string): Promise<string | null>;
  deviceExists?(userId: string, publicKey: Buffer): Promise<boolean>;
  getPhone(userId: string): Promise<string | null>;
  /** The stored PIN verifier records, in the same shape setPins writes. */
  getPins(userId: string): Promise<UserPins | null>;
  registerDevice(
    userId: string,
    d: { platform: 'android' | 'ios' | 'web'; publicKey: Buffer; boxPublicKey: Buffer },
    refreshHash: string,
  ): Promise<string>;
  /** Swaps the refresh token if `oldHash` matches the current hash, or the PREVIOUS one inside the
   *  grace window (a phone that died before saving its last refresh replays it). Returns the user
   *  id, or null when neither matches. */
  rotateRefresh(deviceId: string, oldHash: string, newHash: string): Promise<string | null>;
  replaceContacts(userId: string, contacts: { phone: string; locale: Locale }[]): Promise<SavedContact[]>;
  listContacts(userId: string): Promise<ContactSummary[]>;
  setPins(userId: string, pins: UserPins): Promise<void>;
  updateProfile(userId: string, p: { locale?: Locale; dataSaver?: boolean; name?: string }): Promise<void>;
  getProfileName(userId: string): Promise<string | null>;
  setPushToken(userId: string, deviceId: string, token: string): Promise<void>;
}

export class PgUserRepo implements UserRepo, OtpStore {
  constructor(
    private readonly pool: Pool,
    private readonly fc: FieldCrypto,
    private readonly clock: () => number = Date.now,
  ) {}

  // ---- users / devices ----

  async findUserByPhone(phone: string): Promise<string | null> {
    const r = await this.pool.query('SELECT id FROM users WHERE phone_hmac = $1 AND deleted_at IS NULL', [this.fc.blindIndex(phone)]);
    return r.rows[0]?.id ?? null;
  }

  async deviceExists(userId: string, publicKey: Buffer): Promise<boolean> {
    const r = await this.pool.query('SELECT 1 FROM devices WHERE user_id=$1 AND public_key=$2', [userId, publicKey]);
    return (r.rowCount ?? 0) > 0;
  }

  async findOrCreateUserByPhone(phone: string, locale: Locale): Promise<{ userId: string; isNew: boolean }> {
    const idx = this.fc.blindIndex(phone);
    const ins = await this.pool.query(
      `INSERT INTO users (phone_hmac, phone_enc, locale, created_at) VALUES ($1,$2,$3,$4)
       ON CONFLICT (phone_hmac) DO NOTHING RETURNING id`,
      [idx, this.fc.encrypt(phone), locale, this.clock()],
    );
    if (ins.rows[0]) return { userId: ins.rows[0].id, isNew: true };
    const r = await this.pool.query('SELECT id FROM users WHERE phone_hmac = $1 AND deleted_at IS NULL', [idx]);
    if (!r.rows[0]) throw new Error('account unavailable');
    return { userId: r.rows[0].id, isNew: false };
  }

  async getPhone(userId: string): Promise<string | null> {
    const r = await this.pool.query('SELECT phone_enc FROM users WHERE id = $1', [userId]);
    return r.rows[0] ? this.fc.decrypt(r.rows[0].phone_enc) : null;
  }

  async registerDevice(
    userId: string,
    d: { platform: 'android' | 'ios' | 'web'; publicKey: Buffer; boxPublicKey: Buffer },
    refreshHash: string,
  ): Promise<string> {
    const r = await this.pool.query(
      `INSERT INTO devices (user_id, platform, public_key, box_public_key, refresh_hash, last_seen_at)
       VALUES ($1,$2,$3,$4,$5,$6) RETURNING id`,
      [userId, d.platform, d.publicKey, d.boxPublicKey, refreshHash, this.clock()],
    );
    return r.rows[0].id;
  }

  async rotateRefresh(deviceId: string, oldHash: string, newHash: string): Promise<string | null> {
    const now = this.clock();
    // Normal rotation. The outgoing hash moves into prev_refresh_hash, where a
    // lost-response replay can still find it inside the grace window.
    const r = await this.pool.query(
      `UPDATE devices
          SET prev_refresh_hash = refresh_hash, prev_refresh_at = $4,
              refresh_hash = $3, last_seen_at = $4
        WHERE id = $1 AND refresh_hash = $2 AND revoked_at IS NULL
        RETURNING user_id`,
      [deviceId, oldHash, newHash, now],
    );
    if (r.rows[0]) return r.rows[0].user_id as string;
    // v45 grace: the phone still holds the token that was rotated away less than
    // ten minutes ago, because it never received the answer. Rotate from there.
    // prev_refresh_at keeps its original stamp, so replays stop working once the
    // window is over even if the phone keeps replaying.
    const g = await this.pool.query(
      `UPDATE devices
          SET refresh_hash = $3, last_seen_at = $4
        WHERE id = $1 AND prev_refresh_hash = $2 AND revoked_at IS NULL
          AND prev_refresh_at IS NOT NULL AND $4 - prev_refresh_at < $5
        RETURNING user_id`,
      [deviceId, oldHash, newHash, now, REFRESH_GRACE_MS],
    );
    return (g.rows[0]?.user_id as string) ?? null;
  }

  // ---- onboarding ----

  async replaceContacts(userId: string, contacts: { phone: string; locale: Locale }[]): Promise<SavedContact[]> {
    const c = await this.pool.connect();
    try {
      await c.query('BEGIN');
      // Lock the user row so an SOS can't start between this check and the delete.
      await c.query('SELECT 1 FROM users WHERE id = $1 FOR UPDATE', [userId]);
      const live = await c.query(
        `SELECT 1 FROM sos_events WHERE user_id = $1 AND state IN ('countdown','active') LIMIT 1`,
        [userId],
      );
      if ((live.rowCount ?? 0) > 0) throw new LiveSosError();
      // Remember earlier consent answers by number, so re-saving the list never re-invites or un-declines anyone.
      const prior = await c.query('SELECT phone_hmac, consent_status FROM contacts WHERE user_id = $1', [userId]);
      const priorStatus = new Map<string, string>(prior.rows.map((r) => [Buffer.from(r.phone_hmac).toString('hex'), r.consent_status as string]));
      await c.query('DELETE FROM contacts WHERE user_id = $1', [userId]);
      const saved: SavedContact[] = [];
      for (const [i, ct] of contacts.entries()) {
        const idx = this.fc.blindIndex(ct.phone);
        const app = await c.query('SELECT 1 FROM users WHERE phone_hmac = $1 AND deleted_at IS NULL', [idx]);
        const before = priorStatus.get(Buffer.from(idx).toString('hex'));
        const ins = await c.query(
          `INSERT INTO contacts (user_id, phone_hmac, phone_enc, locale, has_app, priority, consent_status)
           VALUES ($1,$2,$3,$4,$5,$6,$7) RETURNING id`,
          [userId, idx, this.fc.encrypt(ct.phone), ct.locale, (app.rowCount ?? 0) > 0, i, before ?? 'pending'],
        );
        saved.push({ id: ins.rows[0].id as string, phone: ct.phone, locale: ct.locale, isNew: before === undefined });
      }
      await c.query('COMMIT');
      return saved;
    } catch (err) {
      await c.query('ROLLBACK');
      throw err;
    } finally {
      c.release();
    }
  }

  async listContacts(userId: string): Promise<ContactSummary[]> {
    const r = await this.pool.query(
      `SELECT c.id, c.phone_enc, c.locale, c.consent_status,
              EXISTS (SELECT 1 FROM users u WHERE u.phone_hmac = c.phone_hmac AND u.deleted_at IS NULL) AS reachable
         FROM contacts c WHERE c.user_id = $1 ORDER BY c.priority, c.id`,
      [userId],
    );
    return r.rows.map((row) => ({
      id: String(row.id),
      phone: this.fc.decrypt(row.phone_enc),
      locale: row.locale as Locale,
      consent: row.consent_status,
      reachable: row.reachable === true,
    }));
  }

  async setPins(userId: string, pins: UserPins): Promise<void> {
    await this.pool.query('UPDATE users SET cancel_pin = $2, duress_pin = $3 WHERE id = $1', [
      userId,
      JSON.stringify(pins.cancel),
      JSON.stringify(pins.duress),
    ]);
  }

  async getPins(userId: string): Promise<UserPins | null> {
    // setPins writes {salt, hash} base64 records as JSON into these JSONB columns
    // (the pepper lives outside the database, so there is nothing to decrypt here).
    const r = await this.pool.query('SELECT cancel_pin, duress_pin FROM users WHERE id = $1 AND deleted_at IS NULL', [userId]);
    const row = r.rows[0];
    if (!row?.cancel_pin || !row?.duress_pin) return null;
    const parse = (v: unknown): UserPins['cancel'] | null => {
      let rec: unknown = v;
      if (typeof rec === 'string') {
        try {
          rec = JSON.parse(rec);
        } catch {
          return null;
        }
      }
      if (!rec || typeof rec !== 'object') return null;
      const o = rec as Record<string, unknown>;
      return typeof o.salt === 'string' && typeof o.hash === 'string' && o.salt.length > 0 && o.hash.length > 0
        ? { salt: o.salt, hash: o.hash }
        : null;
    };
    const cancel = parse(row.cancel_pin);
    const duress = parse(row.duress_pin);
    return cancel && duress ? { cancel, duress } : null;
  }

  async updateProfile(userId: string, p: { locale?: Locale; dataSaver?: boolean; name?: string }): Promise<void> {
    await this.pool.query(
      'UPDATE users SET locale = COALESCE($2, locale), data_saver = COALESCE($3, data_saver), name_enc = COALESCE($4, name_enc) WHERE id = $1',
      [userId, p.locale ?? null, p.dataSaver ?? null, p.name ? this.fc.encrypt(p.name) : null],
    );
  }

  async getProfileName(userId: string): Promise<string | null> {
    const r = await this.pool.query('SELECT name_enc FROM users WHERE id=$1', [userId]);
    const enc = r.rows[0]?.name_enc;
    if (!enc) return null;
    try { return this.fc.decrypt(enc); } catch { return null; }
  }

  async setPushToken(userId: string, deviceId: string, token: string): Promise<void> {
    await this.pool.query('UPDATE devices SET push_token_enc = $3 WHERE id = $2 AND user_id = $1', [
      userId,
      deviceId,
      this.fc.encrypt(token),
    ]);
  }

  // ---- OTP store ----

  async create(c: { id: string; phoneHmac: Buffer; codeHash: Buffer; createdAt: number; expiresAt: number }): Promise<void> {
    await this.pool.query(
      'INSERT INTO otp_challenges (id, phone_hmac, code_hash, created_at, expires_at) VALUES ($1,$2,$3,$4,$5)',
      [c.id, c.phoneHmac, c.codeHash, c.createdAt, c.expiresAt],
    );
  }

  async latest(phoneHmac: Buffer): Promise<OtpRecord | null> {
    const r = await this.pool.query(
      'SELECT id, code_hash, attempts, expires_at, consumed_at FROM otp_challenges WHERE phone_hmac = $1 ORDER BY created_at DESC LIMIT 1',
      [phoneHmac],
    );
    const row = r.rows[0];
    return row
      ? {
          id: row.id,
          codeHash: row.code_hash,
          attempts: row.attempts,
          expiresAt: Number(row.expires_at),
          consumedAt: row.consumed_at == null ? undefined : Number(row.consumed_at),
        }
      : null;
  }

  async allValid(phoneHmac: Buffer, now: number, maxAttempts: number): Promise<OtpRecord[]> {
    const r = await this.pool.query(
      'SELECT id, code_hash, attempts, expires_at, consumed_at FROM otp_challenges WHERE phone_hmac = $1 AND expires_at > $2 AND consumed_at IS NULL AND attempts < $3 ORDER BY created_at DESC',
      [phoneHmac, now, maxAttempts],
    );
    return r.rows.map((row) => ({
      id: row.id,
      codeHash: row.code_hash,
      attempts: row.attempts,
      expiresAt: Number(row.expires_at),
      consumedAt: row.consumed_at == null ? undefined : Number(row.consumed_at),
    }));
  }

  async bumpAttempts(id: string): Promise<number> {
    const r = await this.pool.query('UPDATE otp_challenges SET attempts = attempts + 1 WHERE id = $1 RETURNING attempts', [id]);
    return r.rows[0] ? Number(r.rows[0].attempts) : Infinity;
  }

  async consume(id: string, at: number): Promise<boolean> {
    const r = await this.pool.query('UPDATE otp_challenges SET consumed_at = $2 WHERE id = $1 AND consumed_at IS NULL', [id, at]);
    return (r.rowCount ?? 0) === 1;
  }

  async countSince(phoneHmac: Buffer, sinceMs: number): Promise<number> {
    const r = await this.pool.query('SELECT count(*)::int AS n FROM otp_challenges WHERE phone_hmac = $1 AND created_at >= $2', [
      phoneHmac,
      sinceMs,
    ]);
    return r.rows[0].n;
  }

  async recentOpen(phoneHmac: Buffer, nowMs: number, count: number): Promise<OtpRecord[]> {
    const r = await this.pool.query(
      'SELECT id, code_hash, attempts, expires_at FROM otp_challenges WHERE phone_hmac = $1 AND consumed_at IS NULL AND expires_at > $2 ORDER BY created_at DESC LIMIT $3',
      [phoneHmac, nowMs, count],
    );
    return r.rows.map((row) => ({
      id: row.id,
      codeHash: row.code_hash,
      attempts: row.attempts,
      expiresAt: Number(row.expires_at),
    }));
  }
}
