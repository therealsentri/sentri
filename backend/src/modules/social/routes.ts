import type { FastifyInstance, FastifyRequest } from 'fastify';
import { z } from 'zod';
import type { FixedWindowLimiter } from '../../lib/rate-limit.js';
import type { ChatStore } from '../chat/types.js';
import type { SocialStore } from './social.js';

export interface SocialRouteDeps {
  store: SocialStore;
  chat: ChatStore;
  authenticate: (req: FastifyRequest) => Promise<string | null>;
  limiter: FixedWindowLimiter;
}

const StringId = z.string().min(1).max(64);

/** Presence and leaderboard for people who accepted each other as contacts. */
export function registerSocialRoutes(app: FastifyInstance, d: SocialRouteDeps): void {
  app.put('/v1/me/presence', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    if (!d.limiter.allow(`presence:${uid}`)) return reply.code(429).send({ error: 'rate_limited' });
    const b = z.object({
      lat: z.number().min(-90).max(90),
      lon: z.number().min(-180).max(180),
      at: z.number().int().min(0).max(9_000_000_000_000_000),
      message: z.string().max(160).default(''),
    }).parse(req.body);
    await d.store.putPresence({ userId: uid, ...b });
    return reply.code(204).send();
  });

  app.get('/v1/contacts/presence', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    const links = await d.chat.chatContacts(uid);
    const list = await d.store.presenceFor(links.map((l) => l.peerId));
    const names = new Map(links.map((l) => [l.peerId, l.contactId]));
    return reply.send({
      people: list.map((p) => ({ ...p, name: names.get(p.userId) ?? '', id: names.get(p.userId) ?? p.userId })),
    });
  });

  app.put('/v1/me/progress', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    if (!d.limiter.allow(`progress:${uid}`)) return reply.code(429).send({ error: 'rate_limited' });
    const b = z.object({
      weekKm: z.number().min(0).max(100000),
      monthKm: z.number().min(0).max(100000),
      yearKm: z.number().min(0).max(100000),
      steps: z.number().int().min(0).max(1000000000),
      badges: z.array(StringId).max(40).default([]),
      at: z.number().int().min(0).max(9_000_000_000_000_000),
    }).parse(req.body);
    await d.store.putProgress({ userId: uid, ...b });
    return reply.code(204).send();
  });

  app.get('/v1/leaderboard', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    const links = await d.chat.chatContacts(uid);
    // The caller is part of the ranking too — not just accepted contacts — even
    // before they have pushed a progress update. De-duplicate ids so a self-link
    // cannot produce two "me" rows.
    const ids = [...new Set([uid, ...links.map((l) => l.peerId)])];
    const list = await d.store.progressFor(ids);
    if (!list.some((p) => p.userId === uid)) {
      list.push({ userId: uid, weekKm: 0, monthKm: 0, yearKm: 0, steps: 0, badges: [], at: 0 });
    }
    const names = new Map(links.map((l) => [l.peerId, l.contactId]));
    const period = typeof (req.query as Record<string, unknown>).period === 'string'
      ? String((req.query as Record<string, unknown>).period) : 'week';
    const key = period === 'month' ? 'monthKm' : period === 'year' ? 'yearKm' : 'weekKm';
    const sorted = list
      .map((p) => ({
        id: p.userId === uid ? 'me' : (names.get(p.userId) ?? p.userId),
        name: p.userId === uid ? 'You' : (names.get(p.userId) ?? 'Contact'),
        km: Number(p[key]),
        steps: p.steps,
        badges: p.badges,
        me: p.userId === uid,
      }))
      .sort((a, b) => b.km - a.km);
    // Competition ranking: ties share a position and the next rank skips.
    // This gives the caller a stable, real rank instead of an array index.
    const rows = sorted.map((row) => ({ ...row, rank: 1 + sorted.filter((o) => o.km > row.km).length }));
    return reply.send({ period, rows });
  });
}
