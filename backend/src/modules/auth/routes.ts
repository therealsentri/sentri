import { createHmac, randomBytes } from 'node:crypto';
import type { FastifyInstance, FastifyRequest } from 'fastify';
import { z } from 'zod';
import { PinError, createPinPair, evaluatePin } from '../../lib/pin.js';
import type { FixedWindowLimiter } from '../../lib/rate-limit.js';
import { hashToken } from '../../lib/tokens.js';
import { signAccessToken, verifyAccessToken, type AccessClaims } from './jwt.js';
import type { OtpService } from './otp.js';
import { ContactError, FREE_MAX_CONTACTS, LiveSosError, LocaleSchema, MAX_CONTACTS, normalizePhone, validateContacts } from './phone.js';
import type { SavedContact, UserRepo } from './pg-user-repo.js';
import type { UserDataStore } from './user-data.js';

export const ACCESS_TTL_SEC = 15 * 60;

/** Reads `Authorization: Bearer <access token>`. */
export function makeAuthenticator(jwtSecret: string, clock: () => number) {
  const device = (req: FastifyRequest): AccessClaims | null => {
    const h = req.headers.authorization;
    if (!h?.startsWith('Bearer ')) return null;
    return verifyAccessToken(h.slice(7), jwtSecret, clock());
  };
  return { device, userId: async (req: FastifyRequest) => device(req)?.sub ?? null };
}

export interface AuthRouteDeps {
  otp: OtpService;
  /** Dev only (OTP_DEV_ECHO with the mock SMS provider): the code just "sent", so sign-up can be tried with no SMS. */
  devLastCode?: () => string | null;
  /**
   * Telegram mode: the link that opens the login bot. When set, /otp/request sends nothing itself and answers with this
   * link; the person gets their code from the bot.
   */
  telegramLoginUrl?: string;
  users: UserRepo;
  jwtSecret: string;
  pinPepper: Buffer;
  clock: () => number;
  defaultCountryCode: string;
  /** Per-IP limiter for OTP requests and verification attempts. */
  ipLimiter: FixedWindowLimiter;
  authenticate: ReturnType<typeof makeAuthenticator>;
  /** Called after contacts are saved. Must not throw. */
  onContactsSaved?: (userId: string, saved: SavedContact[]) => Promise<void>;
  /** Whether this account currently holds premium (trial or paid plan).
   *  Gates the >5-contacts premium limit. Absent or failing = allowed, so a
   *  billing outage can never lock a paying user out of their safety list. */
  premiumOf?: (userId: string) => Promise<boolean>;
  /** Encrypted backup of phone-only data (exercise, awards, avatar, settings). */
  userData?: UserDataStore;
}

const Key32 = z
  .string()
  .refine((s) => Buffer.from(s, 'base64').length === 32, 'must be a base64 32-byte key')
  .transform((s) => Buffer.from(s, 'base64'));

const newRefreshToken = () => randomBytes(32).toString('base64url');

export function registerAuthRoutes(app: FastifyInstance, d: AuthRouteDeps): void {
  const unauthorized = { error: 'unauthorized' };

  // ---- phone verification ----

  app.post('/v1/auth/otp/request', async (req, reply) => {
    if (!d.ipLimiter.allow(`otp-req:${req.ip}`)) return reply.code(429).send({ error: 'rate_limited' });
    const { phone: raw } = z.object({ phone: z.string().min(6).max(24) }).parse(req.body);
    const phone = normalizePhone(raw, d.defaultCountryCode);
    if (!phone) return reply.code(400).send({ error: 'invalid_phone' });
    if (d.telegramLoginUrl) return reply.code(202).send({ ok: true, telegramUrl: d.telegramLoginUrl });
    const result = await d.otp.request(phone);
    // Same answer whether or not the number has an account, so this can't be used to probe who has one.
    if (result === 'rate_limited') return reply.code(429).send({ error: 'rate_limited' });
    if (result === 'budget_exhausted' || result === 'send_failed') return reply.code(503).send({ error: 'try_later' });
    const devCode = d.devLastCode?.();
    return reply.code(202).send(devCode ? { ok: true, devCode } : { ok: true });
  });

  app.post('/v1/auth/otp/verify', async (req, reply) => {
    if (!d.ipLimiter.allow(`otp-verify:${req.ip}`)) return reply.code(429).send({ error: 'rate_limited' });
    const b = z
      .object({
        phone: z.string().min(6).max(24),
        code: z.string().length(6),
        // 'web': a signed-in browser session (the website PWA) that receives
        // alerts through Web Push instead of an FCM token.
        platform: z.enum(['android', 'ios', 'web']),
        publicKey: Key32,
        boxPublicKey: Key32,
        locale: LocaleSchema.optional(),
      })
      .parse(req.body);
    const phone = normalizePhone(b.phone, d.defaultCountryCode);
    if (!phone || !(await d.otp.verify(phone, b.code))) return reply.code(401).send({ error: 'invalid_code' });

    const { userId, isNew } = await d.users.findOrCreateUserByPhone(phone, b.locale ?? 'en');
    const refreshToken = newRefreshToken();
    const deviceId = await d.users.registerDevice(
      userId,
      { platform: b.platform, publicKey: b.publicKey, boxPublicKey: b.boxPublicKey },
      hashToken(refreshToken),
    );
    const accessToken = signAccessToken({ sub: userId, did: deviceId }, d.jwtSecret, ACCESS_TTL_SEC, d.clock());
    return reply.send({ userId, deviceId, accessToken, refreshToken, expiresIn: ACCESS_TTL_SEC, isNew });
  });

  /**
   * Instant sign-up: no Telegram, no code. A brand-new phone gets an account and
   * a session immediately. A number that already has an account must prove who
   * it is with its previous emergency code at /v1/auth/returning instead of
   * silently resuming someone else's account.
   */
  app.post('/v1/auth/instant', async (req, reply) => {
    if (!d.ipLimiter.allow(`instant:${req.ip}`)) return reply.code(429).send({ error: 'rate_limited' });
    const b = z
      .object({
        phone: z.string().min(6).max(24),
        platform: z.enum(['android', 'ios', 'web']),
        publicKey: Key32,
        boxPublicKey: Key32,
        locale: LocaleSchema.optional(),
      })
      .parse(req.body);
    const phone = normalizePhone(b.phone, d.defaultCountryCode);
    if (!phone) return reply.code(400).send({ error: 'invalid_phone' });
    const { userId, isNew } = await d.users.findOrCreateUserByPhone(phone, b.locale ?? 'en');
    if (!isNew) return reply.code(403).send({ error: 'identity_required' });
    const refreshToken = newRefreshToken();
    const deviceId = await d.users.registerDevice(
      userId,
      { platform: b.platform, publicKey: b.publicKey, boxPublicKey: b.boxPublicKey },
      hashToken(refreshToken),
    );
    const accessToken = signAccessToken({ sub: userId, did: deviceId }, d.jwtSecret, ACCESS_TTL_SEC, d.clock());
    return reply.send({ userId, deviceId, accessToken, refreshToken, expiresIn: ACCESS_TTL_SEC, isNew });
  });

  // ---- returning user (phone + previous emergency code) ----

  const RETURNING_MAX_FAILURES = 5;
  const RETURNING_LOCK_MS = 5 * 60_000;
  const RETURNING_MAX_KEYS = 50_000;
  /** Bounded in-memory attempt/lockout map, keyed by a peppered phone HMAC (never the raw number). */
  const returningAttempts = new Map<string, { fails: number; lockedUntil: number }>();
  // Burn the same scrypt work when the phone has no account or no PINs, so an
  // unknown number and a wrong code look the same in body and timing.
  const dummySalt = randomBytes(16).toString('base64');
  const dummyHash = randomBytes(32).toString('base64');
  const dummyPins = {
    cancel: { salt: dummySalt, hash: dummyHash },
    duress: { salt: dummySalt, hash: dummyHash },
  };
  const invalidCredentials = { error: 'invalid_credentials' };
  const phoneHmac = (phone: string) => createHmac('sha256', d.pinPepper).update(phone).digest('hex');

  const noteReturningFailure = (key: string) => {
    const now = d.clock();
    if (returningAttempts.size >= RETURNING_MAX_KEYS) {
      for (const [k, v] of returningAttempts) if (now >= v.lockedUntil) returningAttempts.delete(k);
    }
    const cur = returningAttempts.get(key);
    if (!cur || (cur.lockedUntil > 0 && now >= cur.lockedUntil)) {
      if (!returningAttempts.has(key) && returningAttempts.size >= RETURNING_MAX_KEYS) return;
      returningAttempts.set(key, { fails: 1, lockedUntil: 0 });
      return;
    }
    if (cur.lockedUntil > 0) return; // already locked; the route rejects before calling this
    cur.fails = Math.min(cur.fails + 1, RETURNING_MAX_FAILURES);
    if (cur.fails >= RETURNING_MAX_FAILURES) cur.lockedUntil = now + RETURNING_LOCK_MS;
  };

  /**
   * Returning user: the phone number plus their previous emergency (cancel) code
   * restores the whole account — no OTP, no contacts step, no PIN re-creation.
   */
  app.post('/v1/auth/returning', async (req, reply) => {
    if (!d.ipLimiter.allow(`returning-ip:${req.ip}`)) return reply.code(429).send({ error: 'rate_limited' });
    const b = z
      .object({
        phone: z.string().min(6).max(24),
        emergencyCode: z.string().min(1).max(24),
        platform: z.enum(['android', 'ios', 'web']),
        publicKey: Key32,
        boxPublicKey: Key32,
        locale: LocaleSchema.optional(),
      })
      .parse(req.body);
    const phone = normalizePhone(b.phone, d.defaultCountryCode);
    if (!phone) return reply.code(400).send({ error: 'invalid_phone' });
    const key = phoneHmac(phone);
    if (!d.ipLimiter.allow(`returning-phone:${key}`)) return reply.code(429).send({ error: 'rate_limited' });
    const lock = returningAttempts.get(key);
    if (lock && d.clock() < lock.lockedUntil) return reply.code(401).send(invalidCredentials);

    const userId = await d.users.findUserByPhone(phone);
    const pins = userId ? await d.users.getPins(userId) : null;
    // evaluatePin checks BOTH PINs for uniform work; only 'cancel' proves
    // ownership, so the duress PIN can never be used to sign in.
    const decision = await evaluatePin(b.emergencyCode, pins ?? dummyPins, d.pinPepper);
    if (!userId || !pins || decision !== 'cancel') {
      noteReturningFailure(key);
      return reply.code(401).send(invalidCredentials);
    }
    returningAttempts.delete(key);
    const refreshToken = newRefreshToken();
    const deviceId = await d.users.registerDevice(
      userId,
      { platform: b.platform, publicKey: b.publicKey, boxPublicKey: b.boxPublicKey },
      hashToken(refreshToken),
    );
    const accessToken = signAccessToken({ sub: userId, did: deviceId }, d.jwtSecret, ACCESS_TTL_SEC, d.clock());
    return reply.send({ userId, deviceId, accessToken, refreshToken, expiresIn: ACCESS_TTL_SEC, isNew: false });
  });

  app.post('/v1/auth/refresh', async (req, reply) => {
    if (!d.ipLimiter.allow(`refresh:${req.ip}`)) return reply.code(429).send({ error: 'rate_limited' });
    const b = z.object({ deviceId: z.string().uuid(), refreshToken: z.string().min(20).max(100) }).parse(req.body);
    const next = newRefreshToken();
    const userId = await d.users.rotateRefresh(b.deviceId, hashToken(b.refreshToken), hashToken(next));
    if (!userId) return reply.code(401).send(unauthorized);
    const accessToken = signAccessToken({ sub: userId, did: b.deviceId }, d.jwtSecret, ACCESS_TTL_SEC, d.clock());
    return reply.send({ accessToken, refreshToken: next, expiresIn: ACCESS_TTL_SEC });
  });

  // ---- onboarding (authenticated) ----

  // The owner's view of their contact list, with who has accepted or declined.
  app.get('/v1/me/contacts', async (req, reply) => {
    const me = d.authenticate.device(req);
    if (!me) return reply.code(401).send(unauthorized);
    return reply.send({ contacts: await d.users.listContacts(me.sub) });
  });

  app.put('/v1/me/contacts', async (req, reply) => {
    const me = d.authenticate.device(req);
    if (!me) return reply.code(401).send(unauthorized);
    const b = z
      .object({ contacts: z.array(z.object({ phone: z.string().min(6).max(24), locale: LocaleSchema.optional() })).max(10) })
      .parse(req.body);
    const own = await d.users.getPhone(me.sub);
    if (!own) return reply.code(401).send(unauthorized);
    try {
      // Premium buys >5 emergency contacts. A locked account may keep and trim
      // whatever it already has — safety contacts are never taken away — but it
      // cannot GROW past the free ceiling until premium is active again.
      const premium = d.premiumOf ? await d.premiumOf(me.sub).catch(() => true) : true;
      const existing = await d.users.listContacts(me.sub);
      const cap = Math.max(existing.length, premium ? MAX_CONTACTS : FREE_MAX_CONTACTS);
      const clean = validateContacts(b.contacts, own, d.defaultCountryCode, cap);
      const saved = await d.users.replaceContacts(me.sub, clean);
      await d.onContactsSaved?.(me.sub, saved);
      return reply.send({ count: clean.length });
    } catch (err) {
      // v90v: the app maps these codes to plain-language messages. "Add 2 to 10"
      // is a sign-up rule; here min is 1 so a wiped account can rebuild.
      if (err instanceof ContactError) return reply.code(400).send({ error: err.code, message: err.message });
      if (err instanceof LiveSosError) return reply.code(409).send({ error: 'sos_active', message: err.message });
      throw err;
    }
  });

  app.put('/v1/me/pins', async (req, reply) => {
    const me = d.authenticate.device(req);
    if (!me) return reply.code(401).send(unauthorized);
    const b = z.object({ cancelPin: z.string().max(16), duressPin: z.string().max(16) }).parse(req.body);
    try {
      await d.users.setPins(me.sub, await createPinPair(b.cancelPin, b.duressPin, d.pinPepper));
      return reply.code(204).send();
    } catch (err) {
      if (err instanceof PinError) return reply.code(400).send({ error: 'invalid_pins', message: err.message });
      throw err;
    }
  });

  // The saved display name lives on the server too, so a reinstall or a new
  // device remembers it even if the encrypted phone backup was out of date.
  app.get('/v1/me/profile', async (req, reply) => {
    const me = d.authenticate.device(req);
    if (!me) return reply.code(401).send(unauthorized);
    return reply.send({ name: await d.users.getProfileName(me.sub) });
  });

  app.put('/v1/me/profile', async (req, reply) => {
    const me = d.authenticate.device(req);
    if (!me) return reply.code(401).send(unauthorized);
    const b = z
      .object({
        locale: LocaleSchema.optional(),
        dataSaver: z.boolean().optional(),
        // What contacts see on an alert. No control characters or angle brackets.
        name: z.string().trim().min(1).max(40).regex(/^[^\u0000-\u001F\u007F<>]+$/).optional(),
      })
      .parse(req.body);
    await d.users.updateProfile(me.sub, b);
    return reply.code(204).send();
  });

  // v92f: phone-only data (exercise history, awards, avatar, themes, settings)
  // backed up to Postgres so a reinstall restores every detail.
  app.get('/v1/me/data', async (req, reply) => {
    const me = d.authenticate.device(req);
    if (!me) return reply.code(401).send(unauthorized);
    if (!d.userData) return reply.send({ data: {}, at: 0 });
    return reply.send(await d.userData.read(me.sub) ?? { data: {}, at: 0 });
  });

  app.put('/v1/me/data', { bodyLimit: 2_000_000 }, async (req, reply) => {
    const me = d.authenticate.device(req);
    if (!me) return reply.code(401).send(unauthorized);
    if (!d.userData) return reply.code(204).send();
    const b = z
      .object({
        data: z.record(z.string().max(120), z.string().max(200_000)),
        at: z.number().int().min(0).max(9_000_000_000_000_000),
      })
      .parse(req.body);
    if (Object.keys(b.data).length > 250) return reply.code(413).send({ error: 'too_much_data' });
    await d.userData.write(me.sub, { data: b.data, at: b.at });
    return reply.code(204).send();
  });

  app.put('/v1/me/push-token', async (req, reply) => {
    const me = d.authenticate.device(req);
    if (!me) return reply.code(401).send(unauthorized);
    const { token } = z.object({ token: z.string().min(10).max(4096) }).parse(req.body);
    await d.users.setPushToken(me.sub, me.did, token);
    return reply.code(204).send();
  });
}
