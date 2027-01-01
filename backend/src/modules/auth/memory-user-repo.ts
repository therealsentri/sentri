import { createHash, randomUUID } from 'node:crypto';
import type { Locale, UserPins } from '../../domain/types.js';
import type { MemorySosStore } from '../sos/memory-store.js';
import { LiveSosError } from './phone.js';
import { REFRESH_GRACE_MS, type ContactSummary, type SavedContact, type UserRepo } from './pg-user-repo.js';

/** In-memory UserRepo for tests and local dev. Mirrors PgUserRepo behaviour. */
export class MemoryUserRepo implements UserRepo {
  devices = new Map<
    string,
    {
      userId: string;
      refreshHash: string;
      /** v45: the token rotated away, still accepted inside REFRESH_GRACE_MS so a
       *  phone that died before saving its last refresh is not signed out. */
      prevRefreshHash?: string;
      prevRefreshAt?: number;
      pushToken?: string;
      revoked?: boolean;
    }
  >();
  profiles = new Map<string, { locale?: Locale; dataSaver?: boolean }>();

  constructor(private readonly store: MemorySosStore) {}

  async findOrCreateUserByPhone(phone: string, locale: Locale): Promise<{ userId: string; isNew: boolean }> {
    const existing = this.store.findUserByPhone(phone);
    if (existing) return { userId: existing.id, isNew: false };
    const id = randomUUID();
    this.store.putUser({ id, phone, locale });
    return { userId: id, isNew: true };
  }

  async findUserByPhone(phone: string): Promise<string | null> {
    return this.store.findUserByPhone(phone)?.id ?? null;
  }

  async getPhone(userId: string): Promise<string | null> {
    return (await this.store.getUser(userId))?.phone ?? null;
  }

  async registerDevice(userId: string, _d: unknown, refreshHash: string): Promise<string> {
    const id = randomUUID();
    this.devices.set(id, { userId, refreshHash });
    return id;
  }

  async rotateRefresh(deviceId: string, oldHash: string, newHash: string): Promise<string | null> {
    const d = this.devices.get(deviceId);
    if (!d || d.revoked) return null;
    if (d.refreshHash === oldHash) {
      // Normal rotation: the outgoing hash is remembered for the grace window.
      d.prevRefreshHash = oldHash;
      d.prevRefreshAt = Date.now();
      d.refreshHash = newHash;
      return d.userId;
    }
    // v45 grace: a replay of the token rotated away less than ten minutes ago
    // re-rotates normally (the phone never received its last refresh answer).
    // The stamp keeps its original time, so replays die with the window.
    if (
      d.prevRefreshHash === oldHash &&
      d.prevRefreshAt !== undefined &&
      Date.now() - d.prevRefreshAt < REFRESH_GRACE_MS
    ) {
      d.refreshHash = newHash;
      return d.userId;
    }
    return null;
  }

  async replaceContacts(userId: string, contacts: { phone: string; locale: Locale }[]): Promise<SavedContact[]> {
    if (this.store.hasLiveSos(userId)) throw new LiveSosError();
    const before = new Map(this.store.allContacts(userId).map((c) => [c.id, c]));
    const saved = contacts.map((c, i) => {
      const id = createHash('sha256').update(`${userId}|${c.phone}`).digest('hex').slice(0, 32);
      const old = before.get(id);
      return {
        contact: {
          id,
          userId,
          phone: c.phone,
          locale: c.locale,
          hasApp: this.store.hasUserPhone(c.phone),
          priority: i,
          consent: old?.consent ?? ('pending' as const),
        },
        isNew: !old,
      };
    });
    this.store.setContacts(userId, saved.map((s) => s.contact));
    return saved.map((s) => ({ id: s.contact.id, phone: s.contact.phone, locale: s.contact.locale, isNew: s.isNew }));
  }

  async listContacts(userId: string): Promise<ContactSummary[]> {
    return this.store.allContacts(userId).map((c) => ({ id: c.id, phone: c.phone, locale: c.locale, consent: c.consent ?? 'pending', reachable: this.store.hasUserPhone(c.phone) }));
  }

  async setPins(userId: string, pins: UserPins): Promise<void> {
    this.store.setPins(userId, pins);
  }

  async getPins(userId: string): Promise<UserPins | null> {
    return this.store.getPins(userId);
  }

  async updateProfile(userId: string, p: { locale?: Locale; dataSaver?: boolean; name?: string }): Promise<void> {
    if (p.name) this.store.setUserName(userId, p.name);
    this.profiles.set(userId, { ...this.profiles.get(userId), ...p });
  }

  async getProfileName(userId: string): Promise<string | null> {
    return (this.profiles.get(userId) as { name?: string } | undefined)?.name ?? null;
  }

  async setPushToken(userId: string, deviceId: string, token: string): Promise<void> {
    const d = this.devices.get(deviceId);
    if (d && d.userId === userId) d.pushToken = token;
  }
}
