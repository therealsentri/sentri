import type { Pool } from 'pg';
import type { FieldCrypto } from '../../lib/field-crypto.js';
import type { ChatMessage, ChatStore, ChatThread } from './types.js';

export class PgChat implements ChatStore {
  constructor(
    private readonly pool: Pool,
    private readonly fc: FieldCrypto,
  ) {}

  private toMessage(r: Record<string, any>): ChatMessage {
    // Only ever read body_enc; a legacy plaintext `body` column is ignored.
    let body = '';
    if (r.body_enc != null) {
      try {
        body = this.fc.decrypt(r.body_enc);
      } catch {
        body = ''; // key changed or empty sentinel: never fail the whole thread on one row
      }
    }
    return {
      id: r.id,
      senderId: r.sender_id,
      recipientId: r.recipient_id,
      body,
      createdAt: Number(r.created_at),
      deliveredAt: r.delivered_at == null ? undefined : Number(r.delivered_at),
      readAt: r.read_at == null ? undefined : Number(r.read_at),
      editedAt: r.edited_at == null ? undefined : Number(r.edited_at),
      deletedAt: r.deleted_at == null ? undefined : Number(r.deleted_at),
      mediaMime: r.media_mime == null ? undefined : String(r.media_mime),
      hasMedia: r.media_data != null,
    };
  }

  async peerFor(contactId: string, ownerId: string) {
    // Chat is only with MY accepted contact entries, and only with a person
    // who has the app (contact row joins to a user through the phone hash).
    const r = await this.pool.query(
      `SELECT u.id
         FROM contacts c
         JOIN users u ON u.phone_hmac = c.phone_hmac AND u.deleted_at IS NULL
        WHERE c.id = $1 AND c.user_id = $2 AND c.consent_status = 'accepted'`,
      [contactId, ownerId],
    );
    return (r.rows[0]?.id as string | undefined) ?? null;
  }

  async insert(m: ChatMessage & { mediaB64?: string }) {
    // Media rides on the message row, encrypted like the body. The sender hands
    // over base64 bytes; we encrypt them once and never store plaintext.
    const mediaData = m.mediaB64 != null && m.mediaMime != null ? this.fc.encrypt(m.mediaB64) : null;
    await this.pool.query(
      `INSERT INTO chat_messages (id, sender_id, recipient_id, body_enc, created_at, delivered_at, purge_after, media_mime, media_data)
       VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)`,
      [m.id, m.senderId, m.recipientId, this.fc.encrypt(m.body), m.createdAt, m.deliveredAt ?? null, m.createdAt + 90 * 24 * 3_600_000, m.mediaMime ?? null, mediaData],
    );
  }

  async editMessage(userId: string, id: string, body: string, at: number) {
    // Only the sender's own rows change, and only inside the 24h window.
    // before(created_at) since at is ms and created_at is BIGINT ms too.
    const r = await this.pool.query(
      `UPDATE chat_messages SET body_enc = $3, edited_at = $4
        WHERE id = $1 AND sender_id = $2 AND created_at > $4 - 86_400_000
        RETURNING *`,
      [id, userId, this.fc.encrypt(body), at],
    );
    return r.rows[0] ? this.toMessage(r.rows[0]) : null;
  }

  async deleteMessage(userId: string, id: string, at: number) {
    // Only the sender withdraws; the row stays as a tombstone both sides render.
    const r = await this.pool.query(
      `UPDATE chat_messages SET deleted_at = $3
        WHERE id = $1 AND sender_id = $2 AND deleted_at IS NULL
        RETURNING *`,
      [id, userId, at],
    );
    return r.rows[0] ? this.toMessage(r.rows[0]) : null;
  }

  async saveMedia(id: string, senderId: string, recipientId: string, mime: string, dataB64: string, at: number) {
    // Standalone media attach (used when a message is sent in two steps by
    // callers that already uploaded the bytes): upsert the bytes onto a row.
    await this.pool.query(
      `INSERT INTO chat_messages (id, sender_id, recipient_id, body_enc, created_at, purge_after, media_mime, media_data)
       VALUES ($1,$2,$3,$4,$5,$6,$7,$8)
       ON CONFLICT (id) DO UPDATE SET media_mime = $7, media_data = $8`,
      [id, senderId, recipientId, this.fc.encrypt(''), at, at + 90 * 24 * 3_600_000, mime, this.fc.encrypt(dataB64)],
    );
  }

  async readMedia(userId: string, id: string) {
    const r = await this.pool.query(
      'SELECT media_mime, media_data FROM chat_messages WHERE id = $1 AND ($2 = sender_id OR $2 = recipient_id)',
      [id, userId],
    );
    const row = r.rows[0];
    if (!row || row.media_data == null) return null;
    try {
      const b64 = this.fc.decrypt(row.media_data);
      return { mime: String(row.media_mime ?? 'application/octet-stream'), bytes: Buffer.from(b64, 'base64') };
    } catch {
      return null;
    }
  }

  async between(a: string, b: string, limit: number) {
    const r = await this.pool.query(
      `SELECT * FROM chat_messages
        WHERE (sender_id = $1 AND recipient_id = $2) OR (sender_id = $2 AND recipient_id = $1)
        ORDER BY created_at DESC LIMIT $3`,
      [a, b, limit],
    );
    return r.rows.map((x) => this.toMessage(x)).reverse();
  }

  async markDelivered(user: string, ids: string[], at: number) {
    if (ids.length === 0) return 0;
    // Only rows addressed TO this user flip; a sender can never ack their own message.
    const r = await this.pool.query(
      `UPDATE chat_messages SET delivered_at = $3
        WHERE id = ANY($2::uuid[]) AND recipient_id = $1 AND delivered_at IS NULL`,
      [user, ids, at],
    );
    return r.rowCount ?? 0;
  }

  async markRead(user: string, ids: string[], at: number) {
    if (ids.length === 0) return 0;
    // Read implies delivered: both ticks flip at once for honest timelines.
    const r = await this.pool.query(
      `UPDATE chat_messages SET delivered_at = COALESCE(delivered_at, $3), read_at = $3
        WHERE id = ANY($2::uuid[]) AND recipient_id = $1`,
      [user, ids, at],
    );
    return r.rowCount ?? 0;
  }

  async deliveredFor(user: string, since: number) {
    const r = await this.pool.query(
      `SELECT id, recipient_id, delivered_at, read_at FROM chat_messages
        WHERE sender_id = $1 AND delivered_at IS NOT NULL AND delivered_at > $2`,
      [user, since],
    );
    return r.rows.map((x) => ({
      id: x.id as string,
      peerId: x.recipient_id as string,
      deliveredAt: Number(x.delivered_at),
      readAt: x.read_at == null ? undefined : Number(x.read_at),
    }));
  }

  async chatContacts(ownerId: string) {
    const r = await this.pool.query(
      `SELECT c.id AS contact_id, u.id AS peer_id
         FROM contacts c
         JOIN users u ON u.phone_hmac = c.phone_hmac AND u.deleted_at IS NULL
        WHERE c.user_id = $1 AND c.consent_status = 'accepted'`,
      [ownerId],
    );
    return r.rows.map((x) => ({ contactId: x.contact_id as string, peerId: x.peer_id as string }));
  }

  async displayName(userId: string) {
    const r = await this.pool.query('SELECT name_enc FROM users WHERE id = $1', [userId]);
    const buf = r.rows[0]?.name_enc as Buffer | undefined;
    if (!buf) return null;
    try {
      return this.fc.decrypt(buf);
    } catch {
      return null;
    }
  }

  async unreadCount(userId: string) {
    const r = await this.pool.query(
      'SELECT count(*)::int AS n FROM chat_messages WHERE recipient_id = $1 AND read_at IS NULL',
      [userId],
    );
    return r.rows[0]?.n ?? 0;
  }

  async purge(now: number) {
    const r = await this.pool.query('DELETE FROM chat_messages WHERE purge_after < $1', [now]);
    // v90j: media is the space whale (up to ~5.5 MB per message, encrypted).
    // Text stays for the 90-day window; the PHOTO/VOICE bytes are dropped at
    // 14 days — the message row survives, only the heavy bytes go.
    const m = await this.pool.query(
      'UPDATE chat_messages SET media_data = NULL WHERE media_data IS NOT NULL AND created_at < $1',
      [now - 14 * 24 * 3_600_000],
    );
    return (r.rowCount ?? 0) + (m.rowCount ?? 0);
  }
}
