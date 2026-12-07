import type { Pool } from 'pg';
import type { FieldCrypto } from '../../lib/field-crypto.js';
import type { ChatMessage, ChatStore, ChatThread } from './types.js';

export class PgChat implements ChatStore {
  constructor(
    private readonly pool: Pool,
    private readonly fc: FieldCrypto,
  ) {}

  private toMessage(r: Record<string, any>): ChatMessage {
    let body = '';
    try {
      body = this.fc.decrypt(r.body_enc);
    } catch {
      body = ''; // key changed: never fail the whole thread on one row
    }
    return {
      id: r.id,
      senderId: r.sender_id,
      recipientId: r.recipient_id,
      body,
      createdAt: Number(r.created_at),
      deliveredAt: r.delivered_at == null ? undefined : Number(r.delivered_at),
      readAt: r.read_at == null ? undefined : Number(r.read_at),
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

  async insert(m: ChatMessage) {
    await this.pool.query(
      'INSERT INTO chat_messages (id, sender_id, recipient_id, body_enc, created_at, delivered_at, purge_after) VALUES ($1,$2,$3,$4,$5,$6,$7)',
      [m.id, m.senderId, m.recipientId, this.fc.encrypt(m.body), m.createdAt, m.deliveredAt ?? null, m.createdAt + 90 * 24 * 3_600_000],
    );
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

  async deliveredFor(user: string, since: number) {
    const r = await this.pool.query(
      `SELECT id, recipient_id, delivered_at FROM chat_messages
        WHERE sender_id = $1 AND delivered_at IS NOT NULL AND delivered_at > $2`,
      [user, since],
    );
    return r.rows.map((x) => ({ id: x.id as string, peerId: x.recipient_id as string, deliveredAt: Number(x.delivered_at) }));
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
    return r.rowCount ?? 0;
  }
}
