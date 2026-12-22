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
  /** Real human name from `users.name_enc`; never a UUID or a phone number. */
  displayName: (userId: string) => Promise<string | null>;
}

const StringId = z.string().min(1).max(64);

// Names stored as a UUID or a raw phone number are not display names — show 'Contact' instead.
const UUID_SHAPED = /^[0-9a-f-]{36}$/i;
const PHONE_SHAPED = /^\+?\d[\d\s\-().]{6,}$/;

function cleanDisplayName(raw: string | null | undefined): string | null {
  const name = (raw ?? '').trim();
  if (!name || UUID_SHAPED.test(name) || PHONE_SHAPED.test(name)) return null;
  return name;
}

/** Presence and leaderboard for people who accepted each other as contacts. */
export function registerSocialRoutes(app: FastifyInstance, d: SocialRouteDeps): void {
  const humanName = async (userId: string): Promise<string> => {
    try {
      return cleanDisplayName(await d.displayName(userId)) ?? 'Contact';
    } catch {
      return 'Contact';
    }
  };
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
    const resolved = new Map(await Promise.all(
      list.map(async (p) => [p.userId, p.userId === uid ? 'You' : await humanName(p.userId)] as const),
    ));
    return reply.send({
      people: list.map((p) => ({
        ...p,
        name: resolved.get(p.userId) ?? 'Contact',
        id: names.get(p.userId) ?? p.userId,
      })),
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
    const resolved = new Map(await Promise.all(
      [...new Set(list.map((p) => p.userId))]
        .filter((id) => id !== uid)
        .map(async (id) => [id, await humanName(id)] as const),
    ));
    const period = typeof (req.query as Record<string, unknown>).period === 'string'
      ? String((req.query as Record<string, unknown>).period) : 'week';
    const key = period === 'month' ? 'monthKm' : period === 'year' ? 'yearKm' : 'weekKm';
    const sorted = list
      .map((p) => ({
        id: p.userId === uid ? 'me' : (names.get(p.userId) ?? p.userId),
        name: p.userId === uid ? 'You' : (resolved.get(p.userId) ?? 'Contact'),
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
