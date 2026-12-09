import type { FastifyInstance, FastifyRequest } from 'fastify';
import { z } from 'zod';
import type { FixedWindowLimiter } from '../../lib/rate-limit.js';
import type { ChatService } from './service.js';

export interface ChatRouteDeps {
  service: ChatService;
  authenticate: (req: FastifyRequest) => Promise<string | null>;
  limiter: FixedWindowLimiter;
  ackLimiter: FixedWindowLimiter;
}

const Id = z.string().uuid().or(z.string().min(1).max(64));

/** Chat routes. One body per send; the thread is read back paginated by the same call. */
export function registerChatRoutes(app: FastifyInstance, d: ChatRouteDeps): void {
  // bodyLimit raised for the chat-with-media upload: a photo (≤ ~5.5 MB) rides
  // in the same JSON body as its caption, base64-encoded.
  app.post('/v1/chat', { bodyLimit: 9_500_000 }, async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    if (!d.limiter.allow(`chat:${uid}`)) return reply.code(429).send({ error: 'rate_limited' });
    const parsed = z
      .object({
        contactId: Id,
        body: z.string().max(2400).default(''),
        // v88: optional attached photo / voice note.
        media: z.object({ mime: z.string().max(80), data: z.string().max(9_000_000) }).optional(),
      })
      .parse(req.body);
    const media =
      parsed.media && parsed.media.data && /^image\/|audio\//.test(parsed.media.mime)
        ? { mime: parsed.media.mime, dataB64: parsed.media.data }
        : undefined;
    if (parsed.media && !media) return reply.code(400).send({ error: 'bad_media' });
    const r = await d.service.send(uid, parsed.contactId, parsed.body, media);
    if (!r.ok) {
      if (r.reason === 'not_a_contact') return reply.code(403).send({ error: 'not_a_contact' });
      if (r.reason === 'no_app') return reply.code(422).send({ error: 'no_app' });
      if (r.reason === 'bad_media') return reply.code(400).send({ error: 'bad_media' });
      return reply.code(400).send({ error: 'bad_request' });
    }
    return reply.send({ id: r.message.id, at: r.message.createdAt, pushOk: r.pushOk });
  });

  // v88: the sender corrects a message — WhatsApp-style.
  app.patch<{ Params: { id: string } }>('/v1/chat/:id', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    if (!d.limiter.allow(`chat:${uid}`)) return reply.code(429).send({ error: 'rate_limited' });
    const { body } = z.object({ body: z.string().max(2400) }).parse(req.body);
    const m = await d.service.edit(uid, Id.parse(req.params.id), body);
    if (!m) return reply.code(404).send({ error: 'not_editable' });
    return reply.send({ id: m.id, body: m.body, editedAt: m.editedAt });
  });

  // v90: WhatsApp-style delete-for-everyone. Sender only; the row stays as a
  // tombstone both sides render as "This message was deleted".
  app.delete<{ Params: { id: string } }>('/v1/chat/:id', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    if (!d.limiter.allow(`chat:${uid}`)) return reply.code(429).send({ error: 'rate_limited' });
    const m = await d.service.withdraw(uid, Id.parse(req.params.id));
    if (!m) return reply.code(404).send({ error: 'not_deletable' });
    return reply.send({ id: m.id, deletedAt: m.deletedAt });
  });
  // v88: fetch the photo / voice note bytes that ride ON a message. Only the
  // two participants of that row can read them.
  app.get<{ Params: { id: string } }>('/v1/chat/media/:id', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    const m = await d.service.media(uid, Id.parse(req.params.id));
    if (!m) return reply.code(404).send({ error: 'not_found' });
    reply.header('content-type', m.mime);
    reply.header('cache-control', 'private, max-age=86400');
    return reply.send(m.bytes);
  });

  app.get('/v1/chat', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    return reply.send({ threads: await d.service.threads(uid) });
  });

  app.get<{ Params: { contactId: string } }>('/v1/chat/:contactId', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    if (!d.limiter.allow(`chat:${uid}`)) return reply.code(429).send({ error: 'rate_limited' });
    const list = await d.service.messages(uid, Id.parse(req.params.contactId));
    return list ? reply.send({ messages: list }) : reply.code(403).send({ error: 'not_a_contact' });
  });

  app.post('/v1/chat/ack', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    if (!d.ackLimiter.allow(`chat-ack:${uid}`)) return reply.code(429).send({ error: 'rate_limited' });
    const { ids, read } = z.object({ ids: z.array(z.string().min(8).max(64)).max(200), read: z.boolean().default(false) }).parse(req.body);
    // `read: true` = the user actually opened the thread: the sender's ticks
    // turn the honest green. Read implies delivered.
    return reply.send({ acked: read ? await d.service.read(uid, ids) : await d.service.ack(uid, ids) });
  });

  app.get('/v1/chat/delivered', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    const sinceRaw = (req.query as Record<string, unknown>).since;
    const since = typeof sinceRaw === 'string' && /^\d{1,15}$/.test(sinceRaw) ? Number(sinceRaw) : 0;
    return reply.send({ delivered: await d.service.deliveredSince(uid, since) });
  });
}
