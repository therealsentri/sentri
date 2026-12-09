import { Readable } from 'node:stream';
import Fastify, { type FastifyInstance, type FastifyRequest } from 'fastify';
import { z } from 'zod';
import type { FixedWindowLimiter } from './lib/rate-limit.js';
import type { ReverseGeocoder } from './modules/geo/geocoder.js';
import type { SosEngine } from './modules/sos/engine.js';

export interface AppDeps {
  engine: SosEngine;
  /** Returns the authenticated user id, or null. Real device-bound auth lands in step 1b. */
  authenticate: (req: FastifyRequest) => Promise<string | null>;
  startLimiter: FixedWindowLimiter;
  /** Not used any more: contacts no longer answer through public links. Kept optional so callers need no change. */
  ackLimiter?: FixedWindowLimiter;
  /** v53: ring the owner's own devices (Find my phone). */
  ring?: (uid: string) => Promise<boolean>;
  /** v55: cap ring attempts so the push network cannot be abused. */
  ringLimiter?: FixedWindowLimiter;
  /** Optional. Without it the lookup route answers 404 and apps show coordinates only. */
  geocoder?: ReverseGeocoder;
  geoLimiter?: FixedWindowLimiter;
  logger?: boolean;
  /** Reverse proxies in front of the server. Sets which part of X-Forwarded-For is believed. Default 0: ignore the header. */
  trustProxyHops?: number;
  /** Per-IP cap on all requests, checked first. Without it, anyone can hammer the open routes. */
  globalLimiter?: FixedWindowLimiter;
  /** Tell browsers to use HTTPS only. Turn on in production, where TLS is terminated in front of the server. */
  hsts?: boolean;
  /** v90j: the database, when there is one — /healthz reports its size so the
   *  free tier's disk pressure is visible in the monitor logs. */
  db?: { query: (sql: string) => Promise<{ rows: Record<string, unknown>[] }> };
}

const Geo = z.object({
  lat: z.number().min(-90).max(90),
  lon: z.number().min(-180).max(180),
  accuracyM: z.number().positive().max(100000).optional(),
});

const StartBody = Geo.partial().extend({
  trigger: z.enum(['floating', 'volume', 'shake', 'power', 'widget', 'checkin']),
});

export function buildApp(d: AppDeps): FastifyInstance {
  const hops = d.trustProxyHops && d.trustProxyHops > 0 ? d.trustProxyHops : 0;
  // Request logging is off: URLs can carry ids that should not reach logs.
  const app = Fastify({
    logger: d.logger ?? false,
    disableRequestLogging: true,
    bodyLimit: 4096,
    // Trust exactly that many proxies, so a caller cannot invent an IP by sending their own X-Forwarded-For.
    // (A function, because the plain-number form is no longer accepted by Fastify's types.)
    trustProxy: hops > 0 ? (_addr: string, hop: number) => hop < hops : false,
    // Slow-loris and oversized-header guards.
    connectionTimeout: 30_000,
    requestTimeout: 30_000,
    maxParamLength: 128,
  });

  app.addHook('onRequest', async (req, reply) => {
    if (d.globalLimiter && !d.globalLimiter.allow(`ip:${req.ip}`)) return reply.code(429).send({ error: 'rate_limited' });
  });

  // v49: the Sentri website (a static PWA on its own origin) talks to this API
  // from a browser, so cross-origin calls must be allowed. Auth is bearer
  // tokens carried in an explicit header - never cookies - so a hostile site
  // cannot ride a user's session this way; reflecting the Origin only serves
  // callers who already know the token. No plugin, no new dependency.
  app.addHook('onRequest', async (req, reply) => {
    const origin = req.headers.origin;
    if (typeof origin !== 'string' || origin.length === 0) return;
    reply.header('access-control-allow-origin', origin);
    reply.header('vary', 'origin');
    if (req.method === 'OPTIONS') {
      reply.header('access-control-allow-methods', 'GET, POST, PUT, DELETE, OPTIONS');
      reply.header('access-control-allow-headers', 'authorization, content-type');
      reply.header('access-control-max-age', '600');
      return reply.code(204).send();
    }
  });

  app.addHook('onSend', async (_req, reply) => {
    if (d.hsts) reply.header('strict-transport-security', 'max-age=31536000; includeSubDomains');
    reply.header('permissions-policy', 'geolocation=(), camera=(), microphone=()');
    reply.header('cache-control', 'no-store');
    reply.header('referrer-policy', 'no-referrer');
    reply.header('x-content-type-options', 'nosniff');
    // Pages that set their own policy (the admin console) keep it. Everyone else is JSON and gets the strictest one.
    if (!reply.getHeader('content-security-policy')) {
      reply.header('content-security-policy', "default-src 'none'; frame-ancestors 'none'");
    }
  });

  app.setErrorHandler((err, _req, reply) => {
    if (err instanceof z.ZodError) return reply.code(400).send({ error: 'bad_request' });
    const e = err as { statusCode?: number; code?: unknown };
    if (e.statusCode && e.statusCode < 500) return reply.code(e.statusCode).send({ error: 'bad_request' });
    // PostgreSQL class 22 is "data exception": the database refused a value the caller sent (a malformed id, a
    // NUL character, a number out of range). That is a bad request, not a server fault.
    if (typeof e.code === 'string' && /^22[0-9A-Z]{3}$/.test(e.code)) return reply.code(400).send({ error: 'bad_request' });
    return reply.code(500).send({ error: 'internal' });
  });

  const user = async (req: FastifyRequest) => d.authenticate(req);

  // ---- user-facing, authenticated ----

  app.post('/v1/sos', async (req, reply) => {
    const uid = await user(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    if (!d.startLimiter.allow(`start:${uid}`)) return reply.code(429).send({ error: 'rate_limited' });
    const b = StartBody.parse(req.body);
    const geo = b.lat !== undefined && b.lon !== undefined
      ? { lat: b.lat, lon: b.lon, accuracyM: b.accuracyM, at: Date.now() }
      : undefined;
    const v = await d.engine.start(uid, b.trigger, geo);
    return reply.code(201).send(v);
  });

  app.post<{ Params: { id: string } }>('/v1/sos/:id/location', async (req, reply) => {
    const uid = await user(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    const g = Geo.parse(req.body);
    const ok = await d.engine.updateLocation(uid, req.params.id, { ...g, at: Date.now() });
    return ok ? reply.send(ok) : reply.code(404).send({ error: 'not_found' });
  });

  // Place names for a position. Never part of the SOS path itself.
  app.get('/v1/geo/reverse', async (req, reply) => {
    const uid = await user(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    if (!d.geocoder) return reply.code(404).send({ error: 'not_available' });
    if (d.geoLimiter && !d.geoLimiter.allow(`geo:${uid}`)) return reply.code(429).send({ error: 'rate_limited' });
    const q = z.object({ lat: z.coerce.number().min(-90).max(90), lon: z.coerce.number().min(-180).max(180) }).parse(req.query);
    const place = await d.geocoder.reverse(q.lat, q.lon);
    return reply.send({ place });
  });

  // Walking/cycling street routes, proxied through this server. Some mobile
  // carriers simply cannot reach the public OSM router hosts, and a route plan
  // is core to the app — the phone can always reach us, so we fetch from the
  // router and pass the answer through untouched. The app sanity-checks it.
  app.get('/v1/geo/route', async (req, reply) => {
    const uid = await user(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    if (d.geoLimiter && !d.geoLimiter.allow(`geo:${uid}`)) return reply.code(429).send({ error: 'rate_limited' });
    const q = z
      .object({
        profile: z.enum(['foot', 'bike']).default('foot'),
        steps: z.enum(['true', 'false']).default('false'),
        // lon,lat pairs separated by ';' — exactly the OSRM coordinates format.
        points: z
          .string()
          .regex(/^-?\d{1,3}(\.\d+)?,-?\d{1,3}(\.\d+)?(;-?\d{1,3}(\.\d+)?,-?\d{1,3}(\.\d+)?)*$/)
          .max(2000),
      })
      .parse(req.query);
    const upstream =
      `https://routing.openstreetmap.de/routed-${q.profile}/route/v1/driving/${q.points}` +
      `?overview=full&geometries=geojson&steps=${q.steps}&alternatives=3`;
    try {
      const res = await fetch(upstream, {
        headers: { 'User-Agent': 'Sentri/0.1 (sentri-api)' },
        signal: AbortSignal.timeout(15_000),
      });
      if (!res.ok) return reply.code(502).send({ error: 'router_upstream' });
      return reply.header('content-type', 'application/json').send(await res.text());
    } catch {
      return reply.code(502).send({ error: 'router_upstream' });
    }
  });

  app.post('/v1/sos/current/pin', async (req, reply) => {
    const uid = await user(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    const { pin } = z.object({ pin: z.string().min(1).max(16) }).parse(req.body);
    const out = await d.engine.submitPinForCurrent(uid, pin);
    if (out.result === 'not_found') return reply.code(404).send({ error: 'not_found' });
    return reply.send(out);
  });

  app.post<{ Params: { id: string } }>('/v1/sos/:id/pin', async (req, reply) => {
    const uid = await user(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    const { pin } = z.object({ pin: z.string().min(1).max(16) }).parse(req.body);
    const out = await d.engine.submitPin(uid, req.params.id, pin);
    if (out.result === 'not_found') return reply.code(404).send({ error: 'not_found' });
    return reply.send(out);
  });

  app.post('/v1/alerts/low-battery', async (req, reply) => {
    const uid = await user(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    const g = Geo.partial().parse(req.body ?? {});
    const geo = g.lat !== undefined && g.lon !== undefined ? { lat: g.lat, lon: g.lon, accuracyM: g.accuracyM, at: Date.now() } : undefined;
    return reply.send(await d.engine.lowBattery(uid, geo));
  });

  app.post('/v1/alerts/health', async (req, reply) => {
    const uid = await user(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    const g = Geo.partial().parse(req.body ?? {});
    const geo = g.lat !== undefined && g.lon !== undefined ? { lat: g.lat, lon: g.lon, accuracyM: g.accuracyM, at: Date.now() } : undefined;
    return reply.send(await d.engine.healthAlert(uid, geo));
  });

  // v53: Sentri's own Find my phone — a high-priority ring on the owner's
  // devices through our push network, never Google's Find My Device.
  app.post('/v1/me/ring', async (req, reply) => {
    const uid = await d.authenticate(req);
    if (!uid) return reply.code(401).send({ error: 'unauthorized' });
    if (d.ringLimiter && !d.ringLimiter.allow(`ring:${uid}`)) return reply.code(429).send({ error: 'rate_limited' });
    const ok = d.ring ? await d.ring(uid) : false;
    return { ok };
  });

  // Public release APK with CORS, so a developer console can fetch the signed
  // build directly from the browser when uploading to another store.
  app.get('/v1/app/apk', async (_req, reply) => {
    try {
      const res = await fetch('https://github.com/therealsentri/sentri/releases/latest/download/sentri-latest.apk');
      if (!res.ok || !res.body) return reply.code(502).send({ error: 'apk_unavailable' });
      reply.header('access-control-allow-origin', '*');
      reply.header('content-type', 'application/vnd.android.package-archive');
      reply.header('content-disposition', 'attachment; filename="sentri-latest.apk"');
      return reply.send(Readable.fromWeb(res.body as never));
    } catch {
      return reply.code(502).send({ error: 'apk_unavailable' });
    }
  });

  app.get('/healthz', async () => {
    const out: Record<string, unknown> = { ok: true };
    // v90j: the keep-awake monitor logs this body hourly, so the app's actual
    // disk usage is always visible in CI logs — no dashboard required.
    if (d.db) {
      // Hard 3s ceiling: a sick database must never make /healthz hang — this
      // endpoint is also Render's deploy health check.
      const within = <T,>(p: Promise<T>) => Promise.race([p, new Promise<never>((_, rej) => setTimeout(() => rej(new Error('db slow')), 3_000))]);
      try {
        const size = await within(d.db.query('SELECT pg_database_size(current_database()) AS bytes'));
        const big = await within(d.db.query(
          'SELECT relname AS t, pg_total_relation_size(relid) AS bytes FROM pg_catalog.pg_statio_user_tables ORDER BY 2 DESC LIMIT 6',
        ));
        out.db_bytes = Number(size.rows[0]?.bytes ?? 0);
        out.tables = big.rows.map((x) => `${x.t}:${Number(x.bytes)}`);
      } catch {
        out.db = 'unavailable';
      }
    }
    return out;
  });

  return app;
}
