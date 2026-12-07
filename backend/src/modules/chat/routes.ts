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
  app.post('/v1/chat', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    if (!d.limiter.allow(`chat:${uid}`)) return reply.code(429).send({ error: 'rate_limited' });
    const { contactId, body } = z.object({ contactId: Id, body: z.string().max(2400) }).parse(req.body);
    const r = await d.service.send(uid, contactId, body);
    if (!r.ok) {
      if (r.reason === 'not_a_contact') return reply.code(403).send({ error: 'not_a_contact' });
      if (r.reason === 'no_app') return reply.code(422).send({ error: 'no_app' });
      return reply.code(400).send({ error: 'bad_request' });
    }
    return reply.send({ id: r.message.id, at: r.message.createdAt, pushOk: r.pushOk });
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
    const { ids } = z.object({ ids: z.array(z.string().min(8).max(64)).max(200) }).parse(req.body);
    return reply.send({ acked: await d.service.ack(uid, ids) });
  });

  app.get('/v1/chat/delivered', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    const sinceRaw = (req.query as Record<string, unknown>).since;
    const since = typeof sinceRaw === 'string' && /^\d{1,15}$/.test(sinceRaw) ? Number(sinceRaw) : 0;
    return reply.send({ delivered: await d.service.deliveredSince(uid, since) });
  });
}
