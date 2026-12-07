import { noopLogger, type Logger } from '../../domain/types.js';
import type { FixedWindowLimiter } from '../../lib/rate-limit.js';
import type { PushSender } from '../notify/contact-notifier.js';
import type { ChatMessage, ChatStore, ChatThread } from './types.js';

export type ChatSendResult = { ok: true; message: ChatMessage; pushOk: boolean } | { ok: false; reason: 'not_a_contact' | 'no_app' | 'empty' };

/**
 * Chat between accepted contacts. Sending stores the message first — the
 * server is the post office — then pushes. A push that fails does NOT fail
 * the send: the message is on the server and lands when the recipient's
 * phone connects. The app discovers delivery through the threads poll/ack.
 */
export class ChatService {
  constructor(
    private readonly store: ChatStore,
    private readonly push: PushSender,
    private readonly o: {
      clock: () => number;
      newId: () => string;
      sendLimiter?: FixedWindowLimiter;
      log?: Logger;
    },
  ) {}

  private get log(): Logger {
    return this.o.log ?? noopLogger;
  }

  async send(senderId: string, contactId: string, body: string): Promise<ChatSendResult> {
    const text = body.trim().slice(0, 2000);
    if (!text) return { ok: false, reason: 'empty' };
    const peer = await this.store.peerFor(contactId, senderId);
    if (!peer) return { ok: false, reason: 'not_a_contact' };
    const message: ChatMessage = {
      id: this.o.newId(),
      senderId,
      recipientId: peer,
      body: text,
      createdAt: this.o.clock(),
    };
    await this.store.insert(message);
    const from = (await this.store.displayName(senderId)) ?? 'Sentri contact';
    // A failed push is fine — the message is stored and will arrive on the
    // recipient's next connect. We still report pushOk so the app can say
    // "sent (waiting for their phone)" honestly.
    const pushOk = await this.push
      .sendToUser(peer, { kind: 'chat', text, inboxId: message.id, chatFrom: from })
      .catch((err) => {
        this.log.warn({ err: err instanceof Error ? err.message : 'unknown' }, 'chat push failed');
        return false;
      });
    return { ok: true, message, pushOk };
  }

  async threads(userId: string): Promise<ChatThread[]> {
    const contacts = await this.store.chatContacts(userId);
    const out: ChatThread[] = [];
    for (const c of contacts) {
      const recent = await this.store.between(userId, c.peerId, 30);
      const last = recent.at(-1);
      const pendingIds = recent.filter((m) => m.senderId === userId && m.deliveredAt == null).map((m) => m.id);
      const unread = recent.filter((m) => m.recipientId === userId && m.readAt == null).length;
      out.push({
        contactId: c.contactId,
        peerId: c.peerId,
        peerName: (await this.store.displayName(c.peerId)) ?? undefined,
        lastBody: last?.body,
        lastAt: last?.createdAt,
        lastFromMe: last != null && last.senderId === userId,
        pendingIds,
        unread,
      });
    }
    out.sort((a, b) => (b.lastAt ?? 0) - (a.lastAt ?? 0));
    return out;
  }

  async messages(userId: string, contactId: string): Promise<(ChatMessage & { mine: boolean })[] | null> {
    const peer = await this.store.peerFor(contactId, userId);
    if (!peer) return null;
    const list = await this.store.between(userId, peer, 200);
    // Fetching the thread the recipient's side acks delivery of everything they now hold.
    await this.store.markDelivered(userId, list.filter((m) => m.recipientId === userId && m.deliveredAt == null).map((m) => m.id), this.o.clock());
    const refreshed = await this.store.between(userId, peer, 200);
    return refreshed.map((m) => ({ ...m, mine: m.senderId === userId }));
  }

  /** The recipient's phone confirms what it has taken (push or pull). */
  async ack(userId: string, ids: string[]): Promise<number> {
    return this.store.markDelivered(userId, ids.filter((i) => typeof i === 'string' && i.length > 0).slice(0, 200), this.o.clock());
  }

  /** Ids of MY messages the other side has taken since `since` — for the ticks. */
  async deliveredSince(userId: string, since: number) {
    return this.store.deliveredFor(userId, since);
  }
}
