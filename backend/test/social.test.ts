import { describe, expect, it } from 'vitest';
import { buildApp } from '../src/app.js';
import { FixedWindowLimiter } from '../src/lib/rate-limit.js';
import { makeAuthenticator } from '../src/modules/auth/routes.js';
import { signAccessToken } from '../src/modules/auth/jwt.js';
import type { ChatStore } from '../src/modules/chat/types.js';
import { registerSocialRoutes } from '../src/modules/social/routes.js';
import { MemorySocial } from '../src/modules/social/social.js';
import { FakeClock, harness } from './helpers.js';

const SECRET = 's'.repeat(32);

/** Only chatContacts and displayName are used by the social routes. */
function fakeChat(links: { contactId: string; peerId: string }[], names: Record<string, string | null> = {}): ChatStore {
  return {
    chatContacts: async (ownerId: string) => links.filter((l) => ownerId === 'me'),
    displayName: async (userId: string) => names[userId] ?? null,
  } as unknown as ChatStore;
}

async function rig(links: { contactId: string; peerId: string }[] = [], names: Record<string, string | null> = {}) {
  const clock = new FakeClock();
  const h = await harness();
  const auth = makeAuthenticator(SECRET, clock.fn);
  const app = buildApp({
    engine: h.engine,
    authenticate: auth.userId,
    startLimiter: new FixedWindowLimiter(100, 60_000, clock.fn),
  });
  const store = new MemorySocial();
  const chat = fakeChat(links, names);
  registerSocialRoutes(app, {
    store,
    chat,
    displayName: (userId) => chat.displayName(userId),
    authenticate: auth.userId,
    limiter: new FixedWindowLimiter(100, 60_000, clock.fn),
  });
  const token = signAccessToken({ sub: 'me', did: 'd1' }, SECRET, 900, clock.now);
  const get = (url = '/v1/leaderboard') =>
    app.inject({ method: 'GET', url, headers: { authorization: `Bearer ${token}` } });
  return { store, app, get, clock };
}

type Board = {
  period: string;
  rows: { id: string; name: string; km: number; steps: number; badges: string[]; me: boolean; rank: number }[];
};

const board = async (res: Awaited<ReturnType<Awaited<ReturnType<typeof rig>>['get']>>): Promise<Board> => res.json() as Board;

describe('social leaderboard HTTP API', () => {
  it('requires authentication', async () => {
    const { app } = await rig();
    const res = await app.inject({ method: 'GET', url: '/v1/leaderboard' });
    expect(res.statusCode).toBe(401);
    expect(res.json()).toEqual({ error: 'unauthorized' });
  });

  it('ranks the caller alongside accepted contacts, with a stable me marker and real rank', async () => {
    const r = await rig([
      { contactId: 'c-ada', peerId: 'ada' },
      { contactId: 'c-bob', peerId: 'bob' },
      { contactId: 'c-cy', peerId: 'cy' },
    ]);
    await r.store.putProgress({ userId: 'me', weekKm: 12, monthKm: 40, yearKm: 100, steps: 900, badges: ['b1'], at: 1 });
    await r.store.putProgress({ userId: 'ada', weekKm: 30, monthKm: 30, yearKm: 90, steps: 100, badges: [], at: 1 });
    await r.store.putProgress({ userId: 'bob', weekKm: 5, monthKm: 10, yearKm: 20, steps: 50, badges: [], at: 1 });
    await r.store.putProgress({ userId: 'cy', weekKm: 12, monthKm: 12, yearKm: 12, steps: 10, badges: [], at: 1 });

    const first = await board(await r.get());
    const me = first.rows.filter((x) => x.me);
    expect(me).toHaveLength(1);
    expect(me[0]).toMatchObject({ id: 'me', name: 'You', km: 12, steps: 900, rank: 2 });
    // Competition ranking: ada is #1, me and cy tie at #2, bob is #4.
    expect(first.rows.map((x) => [x.id, x.km, x.rank])).toEqual([
      ['c-ada', 30, 1],
      ['me', 12, 2],
      ['c-cy', 12, 2],
      ['c-bob', 5, 4],
    ]);
    // The marker and the rank must not drift between calls.
    const second = await board(await r.get());
    expect(second).toEqual(first);
  });

  it('still includes the caller before they have pushed any progress', async () => {
    const r = await rig([{ contactId: 'c-ada', peerId: 'ada' }]);
    await r.store.putProgress({ userId: 'ada', weekKm: 8, monthKm: 8, yearKm: 8, steps: 1, badges: [], at: 1 });
    const b = await board(await r.get());
    expect(b.rows).toHaveLength(2);
    expect(b.rows.filter((x) => x.me)).toHaveLength(1);
    expect(b.rows.find((x) => x.me)).toMatchObject({ id: 'me', name: 'You', km: 0, steps: 0, rank: 2 });
  });

  it('does not duplicate the caller when a contact link points back to them', async () => {
    const r = await rig([{ contactId: 'c-me', peerId: 'me' }]);
    await r.store.putProgress({ userId: 'me', weekKm: 3, monthKm: 3, yearKm: 3, steps: 1, badges: [], at: 1 });
    const b = await board(await r.get());
    expect(b.rows.filter((x) => x.me)).toHaveLength(1);
    expect(b.rows).toHaveLength(1);
  });

  it('ranks by the requested period', async () => {
    const r = await rig([{ contactId: 'c-ada', peerId: 'ada' }]);
    await r.store.putProgress({ userId: 'me', weekKm: 1, monthKm: 99, yearKm: 2, steps: 1, badges: [], at: 1 });
    await r.store.putProgress({ userId: 'ada', weekKm: 50, monthKm: 3, yearKm: 80, steps: 1, badges: [], at: 1 });
    const week = await board(await r.get());
    const month = await board(await r.get('/v1/leaderboard?period=month'));
    const year = await board(await r.get('/v1/leaderboard?period=year'));
    expect(week.period).toBe('week');
    expect(month.period).toBe('month');
    expect(year.period).toBe('year');
    expect(week.rows.find((x) => x.me)).toMatchObject({ km: 1, rank: 2 });
    expect(month.rows.find((x) => x.me)).toMatchObject({ km: 99, rank: 1 });
    expect(year.rows.find((x) => x.me)).toMatchObject({ km: 2, rank: 2 });
  });

  it('shows human names on the leaderboard instead of contact UUIDs', async () => {
    const uuidA = '11111111-2222-4333-8444-555555555555';
    const uuidB = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
    const r = await rig(
      [
        { contactId: uuidA, peerId: 'ada' },
        { contactId: uuidB, peerId: 'bob' },
      ],
      { ada: 'Ada Okafor', bob: 'Bob Smith' },
    );
    await r.store.putProgress({ userId: 'ada', weekKm: 20, monthKm: 20, yearKm: 20, steps: 1, badges: [], at: 1 });
    await r.store.putProgress({ userId: 'bob', weekKm: 10, monthKm: 10, yearKm: 10, steps: 1, badges: [], at: 1 });

    const b = await board(await r.get());
    expect(b.rows.map((x) => x.name)).toEqual(['Ada Okafor', 'Bob Smith', 'You']);
    expect(b.rows.map((x) => x.id)).toEqual([uuidA, uuidB, 'me']);
    for (const row of b.rows) expect(row.name).not.toMatch(/^[0-9a-f-]{36}$/i);
  });

  it('falls back to Contact for null, empty or UUID-shaped display names on the leaderboard', async () => {
    const uuidContact = '11111111-2222-4333-8444-555555555555';
    const r = await rig(
      [
        { contactId: uuidContact, peerId: 'ada' },
        { contactId: 'c-bob', peerId: 'bob' },
        { contactId: 'c-cy', peerId: 'cy' },
        { contactId: 'c-dan', peerId: 'dan' },
      ],
      { ada: null, bob: '', cy: uuidContact, dan: '  Dan  ' },
    );
    await r.store.putProgress({ userId: 'ada', weekKm: 40, monthKm: 40, yearKm: 40, steps: 1, badges: [], at: 1 });
    await r.store.putProgress({ userId: 'bob', weekKm: 30, monthKm: 30, yearKm: 30, steps: 1, badges: [], at: 1 });
    await r.store.putProgress({ userId: 'cy', weekKm: 20, monthKm: 20, yearKm: 20, steps: 1, badges: [], at: 1 });
    await r.store.putProgress({ userId: 'dan', weekKm: 10, monthKm: 10, yearKm: 10, steps: 1, badges: [], at: 1 });

    const b = await board(await r.get());
    expect(b.rows.map((x) => x.name)).toEqual(['Contact', 'Contact', 'Contact', 'Dan', 'You']);
    for (const row of b.rows) expect(row.name).not.toMatch(/^[0-9a-f-]{36}$/i);
  });

  it('shows human names on contacts/presence, falling back to Contact for null or UUID names', async () => {
    const uuidA = '11111111-2222-4333-8444-555555555555';
    const uuidB = 'aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee';
    const r = await rig(
      [
        { contactId: uuidA, peerId: 'ada' },
        { contactId: uuidB, peerId: 'bob' },
        { contactId: 'c-cy', peerId: 'cy' },
      ],
      { ada: 'Ada Okafor', bob: uuidB, cy: null },
    );
    await r.store.putPresence({ userId: 'ada', lat: 6.5, lon: 3.3, at: 1, message: 'hi' });
    await r.store.putPresence({ userId: 'bob', lat: 6.5, lon: 3.3, at: 2, message: '' });
    await r.store.putPresence({ userId: 'cy', lat: 6.5, lon: 3.3, at: 3, message: '' });

    const res = await r.get('/v1/contacts/presence');
    const people = res.json() as { people: { id: string; name: string; lat: number; lon: number; at: number; message: string }[] };
    expect(people.people.map((p) => [p.id, p.name])).toEqual([
      [uuidA, 'Ada Okafor'],
      [uuidB, 'Contact'],
      ['c-cy', 'Contact'],
    ]);
    for (const p of people.people) expect(p.name).not.toMatch(/^[0-9a-f-]{36}$/i);
  });
});
