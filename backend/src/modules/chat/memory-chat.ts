import type { ChatMessage, ChatStore } from './types.js';

/** In-memory chat store: unit tests and the dev seed (no Postgres required). */
export class MemoryChat implements ChatStore {
  /** userId -> name, so threads carry a display name without a users table. */
  names = new Map<string, string>();
  /** userId -> the accepted-contact map: contactId -> peer userId. */
  links = new Map<string, Map<string, string>>();
  messages: ChatMessage[] = [];

  addChatLink(ownerId: string, contactId: string, peerId: string, peerName?: string) {
    const m = this.links.get(ownerId) ?? new Map();
    m.set(contactId, peerId);
    this.links.set(ownerId, m);
    if (peerName) this.names.set(peerId, peerName);
  }

  async peerFor(contactId: string, ownerId: string) {
    return this.links.get(ownerId)?.get(contactId) ?? null;
  }

  async insert(m: ChatMessage & { mediaB64?: string }) {
    this.messages.push(m);
  }

  async editMessage(userId: string, id: string, body: string, at: number) {
    const m = this.messages.find((x) => x.id === id);
    if (!m || m.senderId !== userId) return null;
    if (at - m.createdAt > 86_400_000) return null; // 24h window
    m.body = body;
    m.editedAt = at;
    return { ...m };
  }

  async deleteMessage(userId: string, id: string, at: number) {
    const m = this.messages.find((x) => x.id === id);
    if (!m || m.senderId !== userId || m.deletedAt != null) return null;
    m.deletedAt = at;
    return { ...m };
  }

  async saveMedia(id: string, senderId: string, recipientId: string, mime: string, _dataB64: string, at: number) {
    let m = this.messages.find((x) => x.id === id);
    if (!m) {
      m = { id, senderId, recipientId, body: '', createdAt: at };
      this.messages.push(m);
    }
    m.mediaMime = mime;
    m.hasMedia = true;
  }

  async readMedia(userId: string, id: string) {
    // The memory store (tests/dev) keeps no bytes; shape still holds.
    const m = this.messages.find((x) => x.id === id && (x.senderId === userId || x.recipientId === userId));
    if (!m || !m.hasMedia) return null;
    return { mime: m.mediaMime ?? 'application/octet-stream', bytes: Buffer.from('') };
  }

  async markRead(user: string, ids: string[], at: number) {
    let n = 0;
    for (const m of this.messages) {
      if (m.recipientId !== user || !ids.includes(m.id)) continue;
      m.deliveredAt ??= at;
      if (m.readAt == null) {
        m.readAt = at;
        n++;
      }
    }
    return n;
  }

  async between(a: string, b: string, limit: number) {
    const list = this.messages
      .filter((m) => (m.senderId === a && m.recipientId === b) || (m.senderId === b && m.recipientId === a))
      .sort((x, y) => x.createdAt - y.createdAt);
    return list.slice(-limit).map((m) => ({ ...m }));
  }

  async markDelivered(user: string, ids: string[], at: number) {
    let n = 0;
    for (const m of this.messages) {
      if (m.recipientId !== user || m.deliveredAt != null) continue;
      if (!ids.includes(m.id)) continue;
      m.deliveredAt = at;
      n++;
    }
    return n;
  }

  async deliveredFor(user: string, since: number) {
    return this.messages
      .filter((m) => m.senderId === user && m.deliveredAt != null && m.deliveredAt > since)
      .map((m) => ({ id: m.id, peerId: m.recipientId, deliveredAt: m.deliveredAt!, readAt: m.readAt }));
  }

  async chatContacts(ownerId: string) {
    const m = this.links.get(ownerId);
    if (!m) return [];
    return [...m.entries()].map(([contactId, peerId]) => ({ contactId, peerId }));
  }

  async displayName(userId: string) {
    return this.names.get(userId) ?? null;
  }

  async unreadCount(userId: string) {
    return this.messages.filter((m) => m.recipientId === userId && m.readAt == null).length;
  }

  async purge(now: number) {
    const before = this.messages.length;
    this.messages = this.messages.filter((m) => m.createdAt + 90 * 24 * 3_600_000 > now);
    return before - this.messages.length;
  }
}
