import { describe, expect, it } from 'vitest';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import type { Pool } from 'pg';
import { backfillChatBodies } from '../src/db/migrate.js';
import { FieldCrypto } from '../src/lib/field-crypto.js';
import { MemoryChat } from '../src/modules/chat/memory-chat.js';
import { PgChat } from '../src/modules/chat/pg-chat.js';
import { ChatService } from '../src/modules/chat/service.js';

/** A push sender that records every send; `reachable` decides whether it succeeds. */
function push(reachable: boolean) {
  const sent: { userId: string; kind: string; text: string; chatFrom?: string }[] = [];
  const sender = {
    sent,
    sendToUser: async (userId: string, p: { kind: string; text: string }) => {
      sent.push({ userId, kind: p.kind, text: p.text });
      return reachable;
    },
    sendToContact: async () => reachable,
  };
  return Object.assign(sender, { asPush: sender as never });
}

function serviceWith(chat: MemoryChat, senderObject: ReturnType<typeof push>) {
  return { svc: new ChatService(chat, senderObject.asPush, { clock, newId: randomUUID }), sender: senderObject };
}

const clock = (() => {
  let t = 1_700_000_000_000;
  return () => (t += 1000);
})();

function service(chat: MemoryChat, sender = push(true)) {
  return serviceWith(chat, sender);
}

describe('chat between accepted contacts', () => {
  it('delivers to the other phone even when the push fails — the server keeps it and it lands on their next connect (free-mode style)', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'contact-1', 'ada', 'Ada');
    const { svc, sender } = serviceWith(chat, push(false)); // recipient's phone unreachable right now
    const r = await svc.send('me', 'contact-1', 'I am almost home');
    // The send SUCCEEDS: the message is stored; delivery happens when their phone connects.
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.pushOk).toBe(false);
    expect(sender.sent[0]?.kind).toBe('chat');
    chat.addChatLink('ada', 'contact-1-rev', 'me'); // the contact entry on Ada's side
    const fetched = await svc.messages('ada', 'contact-1-rev');
    expect(fetched?.some((m) => m.body === 'I am almost home')).toBe(true);
  });

  it('never lets strangers chat: only accepted contact entries resolve', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'contact-1', 'ada');
    const { svc } = serviceWith(chat, push(true));
    expect((await svc.send('me', 'contact-1', 'hello')).ok).toBe(true);
    // A contact id the sender does not own, or one that is not linked, is refused.
    expect((await svc.send('intruder', 'contact-1', 'hello')).ok).toBe(false);
    expect((await svc.send('me', 'no-such-contact', 'hello')).ok).toBe(false);
  });

  it('delivery is honest: a message is delivered only after the recipient\'s phone acks it', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    chat.addChatLink('ada', 'c9', 'me');
    const { svc } = serviceWith(chat, push(true));
    const r = await svc.send('me', 'c1', 'ping');
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    // Before any ack nothing is delivered - not even when the push "succeeded".
    expect((await svc.deliveredSince('me', 0)).find((d) => d.id === r.message.id)).toBeUndefined();
    // Ada's phone takes the message (push arrives, app fetches, acks).
    await svc.ack('ada', [r.message.id]);
    expect((await svc.messages('me', 'c1'))?.find((m) => m.id === r.message.id)?.deliveredAt).toBeTypeOf('number');
    // A sender can never ack their own outbound message (checked BEFORE any
    // thread fetch, because the recipient fetching the thread is a real ack).
    const r2 = await svc.send('ada', 'c9', 'pong');
    if (!r2.ok) throw new Error('send failed');
    await svc.ack('ada', [r2.message.id]); // acking as the sender - must not count
    expect((await svc.deliveredSince('ada', 0)).find((d) => d.id === r2.message.id)).toBeUndefined();
    // Now the recipient's phone fetches the thread - a REAL ack this time.
    await svc.messages('me', 'c1');
    expect((await svc.deliveredSince('ada', 0)).find((d) => d.id === r2.message.id)?.deliveredAt).toBeTypeOf('number');
  });

  it('threads show the last message and who wrote it', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada', 'Ada');
    const { svc } = serviceWith(chat, push(true));
    await svc.send('me', 'c1', 'good morning');
    const threads = await svc.threads('me');
    expect(threads).toHaveLength(1);
    expect(threads[0].peerName).toBe('Ada');
    expect(threads[0].lastBody).toBe('good morning');
    expect(threads[0].lastFromMe).toBe(true);
  });

  it('keeps the message history in order for both sides', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    chat.addChatLink('ada', 'c2', 'me');
    const { svc } = serviceWith(chat, push(true));
    await svc.send('me', 'c1', 'one');
    await svc.send('ada', 'c2', 'two');
    await svc.send('me', 'c1', 'three');
    const a = await svc.messages('me', 'c1');
    const b = await svc.messages('ada', 'c2');
    expect(a?.map((m) => m.body)).toEqual(['one', 'two', 'three']);
    expect(b?.map((m) => m.body)).toEqual(['one', 'two', 'three']);
  });

  it('rejects an empty message', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    const { svc } = serviceWith(chat, push(true));
    expect((await svc.send('me', 'c1', '   ')).ok).toBe(false);
  });

  it('v88 edit: the sender can correct their own message, nobody else can', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    chat.addChatLink('ada', 'c2', 'me');
    const { svc } = serviceWith(chat, push(true));
    const r = await svc.send('me', 'c1', 'I wil be late');
    if (!r.ok) throw new Error('send failed');
    // Stranger edit: refused.
    expect(await svc.edit('ada', r.message.id, 'hacked')).toBeNull();
    // The sender edits within the window: both sides read the new body.
    const m = await svc.edit('me', r.message.id, 'I will be late');
    expect(m?.body).toBe('I will be late');
    expect(m?.editedAt).toBeTypeOf('number');
    await chat.addChatLink('ada', 'c2', 'me');
    expect((await svc.messages('ada', 'c2'))?.find((x) => x.id === r.message.id)?.body).toBe('I will be late');
  });

  it('v90 delete-for-everyone: the sender withdraws; both sides see a tombstone; nobody else can', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    chat.addChatLink('ada', 'c2', 'me');
    const { svc } = serviceWith(chat, push(true));
    const r = await svc.send('me', 'c1', 'take this back');
    if (!r.ok) throw new Error('send failed');
    // Stranger delete: refused.
    expect(await svc.withdraw('ada', r.message.id)).toBeNull();
    // The sender withdraws: the row stays, tombstoned on both sides.
    const m = await svc.withdraw('me', r.message.id);
    expect(m?.deletedAt).toBeTypeOf('number');
    // A second withdraw idempotently does nothing.
    expect(await svc.withdraw('me', r.message.id)).toBeNull();
    const mine = (await svc.messages('me', 'c1'))?.find((x) => x.id === r.message.id);
    const theirs = (await svc.messages('ada', 'c2'))?.find((x) => x.id === r.message.id);
    expect(mine?.deletedAt).toBeTruthy();
    expect(theirs?.deletedAt).toBeTruthy();
    // The withdrawn message never heads the thread preview.
    const th = (await svc.threads('ada')).find((x) => x.contactId === 'c2');
    expect(th?.lastBody).toBeUndefined();
  });
  it('v88 media: a photo rides the message; only the two participants can fetch the bytes', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    chat.addChatLink('ada', 'c2', 'me');
    const { svc } = serviceWith(chat, push(true));
    const r = await svc.send('me', 'c1', 'look', { mime: 'image/jpeg', dataB64: 'aGVsbG8=' });
    expect(r.ok).toBe(true);
    if (!r.ok) throw new Error('send failed');
    expect(r.message.hasMedia).toBe(true);
    expect(r.message.mediaMime).toBe('image/jpeg');
    const list = await svc.messages('ada', 'c2');
    const onAda = list?.find((x) => x.id === r.message.id);
    expect(onAda?.hasMedia).toBe(true);
    expect((await svc.media('ada', r.message.id))?.mime).toBe('image/jpeg');
    expect((await svc.media('me', r.message.id))?.mime).toBe('image/jpeg');
    // A stranger gets nothing, not even a 200.
    expect(await svc.media('intruder', r.message.id)).toBeNull();
    expect((await svc.media('ada', 'no-such-id'))).toBeNull();
  });

  it('v88 read receipt: only the recipient flipping read turns the sender green', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    chat.addChatLink('ada', 'c2', 'me');
    const { svc } = serviceWith(chat, push(true));
    const r = await svc.send('me', 'c1', 'seen?');
    if (!r.ok) throw new Error('send failed');
    expect((await svc.deliveredSince('me', 0)).find((d) => d.id === r.message.id)?.readAt).toBeUndefined();
    await svc.read('ada', [r.message.id]);
    const d = (await svc.deliveredSince('me', 0)).find((x) => x.id === r.message.id);
    expect(d?.deliveredAt).toBeTypeOf('number');
    expect(d?.readAt).toBeTypeOf('number');
    // Re-reading is not a new event.
    expect(await svc.read('ada', [r.message.id])).toBe(0);
  });

  it('v88 threads preview a photo / voice note with no caption', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    const { svc } = serviceWith(chat, push(true));
    await svc.send('me', 'c1', '', { mime: 'audio/mp4', dataB64: 'aGVsbG8=' });
    expect((await svc.threads('me'))[0].lastBody).toMatch(/Voice note/);
  });
});

/** Minimal fake Pool that records every SQL string and bound parameter. */
type QueryLog = { sql: string; params: unknown[] };
type Row = Record<string, any>;

function fakeChatPool() {
  const queries: QueryLog[] = [];
  const rows: Row[] = [];
  const pool = {
    query: async (sql: string, params: unknown[] = []) => {
      queries.push({ sql, params });
      const up = sql.trim().toUpperCase();
      const p = params as any[];
      if (up.startsWith('INSERT INTO CHAT_MESSAGES')) {
        if (up.includes('ON CONFLICT')) {
          // saveMedia
          const [id, senderId, recipientId, bodyEnc, at, purgeAfter, mime, mediaData] = p;
          const existing = rows.find((r) => r.id === id);
          if (existing) {
            existing.media_mime = mime;
            existing.media_data = mediaData;
          } else {
            rows.push({ id, sender_id: senderId, recipient_id: recipientId, body_enc: bodyEnc, created_at: at, delivered_at: null, read_at: null, edited_at: null, deleted_at: null, purge_after: purgeAfter, media_mime: mime, media_data: mediaData });
          }
          return { rows: [], rowCount: 1 };
        }
        const [id, senderId, recipientId, bodyEnc, at, deliveredAt, purgeAfter, mime, mediaData] = p;
        rows.push({ id, sender_id: senderId, recipient_id: recipientId, body_enc: bodyEnc, created_at: at, delivered_at: deliveredAt ?? null, read_at: null, edited_at: null, deleted_at: null, purge_after: purgeAfter, media_mime: mime ?? null, media_data: mediaData ?? null });
        return { rows: [], rowCount: 1 };
      }
      if (up.startsWith('SELECT * FROM CHAT_MESSAGES')) {
        const [a, b, limit] = p;
        const matched = rows
          .filter((r) => (r.sender_id === a && r.recipient_id === b) || (r.sender_id === b && r.recipient_id === a))
          .sort((x, y) => y.created_at - x.created_at)
          .slice(0, Number(limit));
        return { rows: matched, rowCount: matched.length };
      }
      if (up.startsWith('UPDATE CHAT_MESSAGES SET BODY_ENC')) {
        const [id, userId, bodyEnc, at] = p;
        const r = rows.find((x) => x.id === id && x.sender_id === userId && x.created_at > at - 86_400_000);
        if (!r) return { rows: [], rowCount: 0 };
        r.body_enc = bodyEnc;
        r.edited_at = at;
        return { rows: [r], rowCount: 1 };
      }
      if (up.startsWith('UPDATE CHAT_MESSAGES SET DELETED_AT')) {
        const [id, userId, at] = p;
        const r = rows.find((x) => x.id === id && x.sender_id === userId && x.deleted_at == null);
        if (!r) return { rows: [], rowCount: 0 };
        r.deleted_at = at;
        return { rows: [r], rowCount: 1 };
      }
      if (up.startsWith('SELECT MEDIA_MIME, MEDIA_DATA')) {
        const [id, userId] = p;
        const r = rows.find((x) => x.id === id && (x.sender_id === userId || x.recipient_id === userId));
        return { rows: r ? [{ media_mime: r.media_mime, media_data: r.media_data }] : [], rowCount: r ? 1 : 0 };
      }
      throw new Error(`unexpected SQL in fake pool: ${sql}`);
    },
  };
  return { pool: pool as unknown as Pool, queries, rows };
}

function containsText(v: unknown, needle: string): boolean {
  if (typeof v === 'string') return v.includes(needle);
  if (Buffer.isBuffer(v) || v instanceof Uint8Array) return Buffer.from(v).toString('utf8').includes(needle);
  if (Array.isArray(v)) return v.some((x) => containsText(x, needle));
  return false;
}

function expectNoPlaintext(queries: QueryLog[], ...needles: string[]) {
  for (const q of queries) {
    for (const needle of needles) {
      expect(containsText(q.params, needle), `plaintext in bound params of: ${q.sql}`).toBe(false);
      expect(q.sql.includes(needle), `plaintext in SQL text: ${q.sql}`).toBe(false);
    }
  }
}

describe('chat encryption at rest in Postgres', () => {
  const fc = new FieldCrypto('ab'.repeat(32), 'cd'.repeat(32));
  const BODY = 'TOP-SECRET-BODY-DO-NOT-STORE-PLAIN-8472';
  const EDITED = 'EDITED-SECRET-BODY-DO-NOT-STORE-PLAIN-9913';
  const MEDIA = 'c2VjcmV0LW1lZGlhLWJ5dGVz';

  it('PgChat never sends plaintext body or media to SQL, and round-trips insert / between / edit / delete / media', async () => {
    const { pool, queries, rows } = fakeChatPool();
    const chat = new PgChat(pool, fc);
    const at = 1_800_000_000_000;
    const id = randomUUID();

    await chat.insert({
      id, senderId: 'me', recipientId: 'ada', body: BODY, createdAt: at,
      mediaMime: 'image/jpeg', hasMedia: true, mediaB64: MEDIA,
    });
    expectNoPlaintext(queries, BODY, EDITED, MEDIA);
    const insert = queries.at(-1)!;
    const bodyEnc = insert.params[3] as Buffer;
    expect(Buffer.isBuffer(bodyEnc)).toBe(true);
    expect(fc.decrypt(bodyEnc)).toBe(BODY);
    expect(rows[0].body).toBeUndefined(); // compatibility column is never populated

    expect(await chat.between('me', 'ada', 50)).toMatchObject([{ id, body: BODY, hasMedia: true, mediaMime: 'image/jpeg' }]);
    expectNoPlaintext(queries, BODY, EDITED, MEDIA);

    const media = await chat.readMedia('ada', id);
    expect(media?.mime).toBe('image/jpeg');
    expect(media?.bytes.toString('utf8')).toBe(Buffer.from(MEDIA, 'base64').toString('utf8'));
    expectNoPlaintext(queries, BODY, EDITED, MEDIA);

    const edited = await chat.editMessage('me', id, EDITED, at + 1000);
    expect(edited?.body).toBe(EDITED);
    expect(edited?.editedAt).toBe(at + 1000);
    expectNoPlaintext(queries, BODY, EDITED, MEDIA);
    expect(fc.decrypt(rows[0].body_enc)).toBe(EDITED);
    expect((await chat.between('ada', 'me', 50))[0]?.body).toBe(EDITED);

    const deleted = await chat.deleteMessage('me', id, at + 2000);
    expect(deleted?.deletedAt).toBe(at + 2000);
    expectNoPlaintext(queries, BODY, EDITED, MEDIA);

    await chat.saveMedia(id, 'me', 'ada', 'audio/mp4', MEDIA, at);
    expect((await chat.readMedia('me', id))?.bytes.toString('utf8')).toBe(Buffer.from(MEDIA, 'base64').toString('utf8'));
    expect(fc.decrypt(rows[0].body_enc)).toBe(EDITED); // ON CONFLICT only replaces the encrypted media
    const freshId = randomUUID();
    await chat.saveMedia(freshId, 'me', 'ada', 'audio/mp4', MEDIA, at);
    expect(fc.decrypt(rows.at(-1)!.body_enc)).toBe('');
    expectNoPlaintext(queries, BODY, EDITED, MEDIA);
  });

  it('migration 019 declares body_enc, stages legacy plaintext for key-based re-encryption, and forbids plaintext body', () => {
    const sql = readFileSync(new URL('../src/db/migrations/019_chat_body_encrypt.sql', import.meta.url), 'utf8');
    expect(sql).toContain('ADD COLUMN IF NOT EXISTS body_enc BYTEA');
    expect(sql).toContain('chat_body_backfill');
    expect(sql).toContain("SET body = ''");
    expect(sql).toContain("CHECK (body = '')");
    expect(sql).toContain('ALTER COLUMN body_enc SET NOT NULL');
  });

  it('backfillChatBodies re-encrypts staged legacy plaintext with FieldCrypto and drops the staging table', async () => {
    const staged = new Map<string, string>([['msg-1', BODY], ['msg-2', EDITED]]);
    const rows: Row[] = [
      { id: 'msg-1', body_enc: Buffer.alloc(0) },
      { id: 'msg-2', body_enc: Buffer.alloc(0) },
    ];
    const queries: QueryLog[] = [];
    const pool = {
      query: async (sql: string, params: unknown[] = []) => {
        queries.push({ sql, params });
        const up = sql.trim().toUpperCase();
        if (up.startsWith('SELECT TO_REGCLASS')) return { rows: staged.size ? [{ name: 'chat_body_backfill' }] : [] };
        if (up.startsWith('SELECT ID, BODY_PLAIN')) return { rows: [...staged].map(([id, body_plain]) => ({ id, body_plain })) };
        if (up.startsWith('UPDATE CHAT_MESSAGES')) {
          const [id, enc] = params as [string, Buffer];
          const r = rows.find((x) => x.id === id);
          if (r) r.body_enc = enc;
          return { rows: [], rowCount: r ? 1 : 0 };
        }
        if (up.startsWith('DELETE FROM CHAT_BODY_BACKFILL')) {
          staged.delete(String(params[0]));
          return { rows: [], rowCount: 1 };
        }
        if (up.startsWith('DROP TABLE')) return { rows: [], rowCount: 0 };
        throw new Error(`unexpected SQL: ${sql}`);
      },
    } as unknown as Pool;

    expect(await backfillChatBodies(pool, fc)).toBe(2);
    expect(rows.map((r) => fc.decrypt(r.body_enc))).toEqual([BODY, EDITED]);
    expect(staged.size).toBe(0);
    // The staged plaintext only ever appears in SELECT results, never in a write parameter.
    for (const q of queries) {
      if (!q.sql.trim().toUpperCase().startsWith('SELECT ID, BODY_PLAIN')) expectNoPlaintext([q], BODY, EDITED);
    }
  });
});
