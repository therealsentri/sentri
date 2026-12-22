import { noopLogger, type Logger } from '../../domain/types.js';
import type { FixedWindowLimiter } from '../../lib/rate-limit.js';
import type { PushSender } from '../notify/contact-notifier.js';
import type { ChatMessage, ChatStore, ChatThread } from './types.js';

export type ChatSendResult = { ok: true; message: ChatMessage; pushOk: boolean } | { ok: false; reason: 'not_a_contact' | 'no_app' | 'empty' | 'bad_media' };

/** The preview the push shows for a media message with no caption. */
export function mediaPreview(mime: string | undefined): string {
  return (mime ?? '').startsWith('audio/') ? '\u{1F3A4} Voice note' : '\u{1F4F7} Photo';
}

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

  async send(senderId: string, contactId: string, body: string, media?: { mime: string; dataB64: string }): Promise<ChatSendResult> {
    const text = body.trim().slice(0, 2000);
    if (!text && !media) return { ok: false, reason: 'empty' };
    const peer = await this.store.peerFor(contactId, senderId);
    if (!peer) return { ok: false, reason: 'not_a_contact' };
    const message: ChatMessage & { mediaB64?: string } = {
      id: this.o.newId(),
      senderId,
      recipientId: peer,
      body: text,
      createdAt: this.o.clock(),
    };
    if (media) {
      if (!/^image\/(png|jpe?g|webp)$|^audio\/(mp4|m4a|aac|ogg|mpeg)$/.test(media.mime)) return { ok: false, reason: 'bad_media' };
      message.mediaMime = media.mime;
      message.hasMedia = true;
      message.mediaB64 = media.dataB64;
    }
    await this.store.insert(message);
    const from = (await this.store.displayName(senderId)) ?? 'Sentri contact';
    const pushText = text || mediaPreview(media?.mime);
    // Fire-and-forget: the HTTP response goes out as soon as the message is
    // stored, never held open by FCM. A failed push is fine — the message is
    // stored and lands when the recipient's phone next connects. pushOk starts
    // false (not yet confirmed) and is only updated if the push resolves.
    let pushOk = false;
    void this.push
      .sendToUser(peer, { kind: 'chat', text: pushText, inboxId: message.id, chatFrom: from })
      .then((ok) => {
        pushOk = ok === true;
      })
      .catch((err) => {
        this.log.warn({ err: err instanceof Error ? err.message : 'unknown' }, 'chat push failed');
      });
    return { ok: true, message, pushOk };
  }

  /** v88: the sender corrects what they said. Only their own rows, 24h window. */
  async edit(userId: string, id: string, body: string): Promise<ChatMessage | null> {
    const text = body.trim().slice(0, 2000);
    if (!text) return null;
    return this.store.editMessage(userId, id, text, this.o.clock());
  }

  /** v88: the recipient READ the thread — the green tick in the sender's app. */
  async read(userId: string, ids: string[]): Promise<number> {
    return this.store.markRead(userId, ids.filter((i) => typeof i === 'string' && i.length > 0).slice(0, 200), this.o.clock());
  }

  async threads(userId: string): Promise<ChatThread[]> {
    const contacts = await this.store.chatContacts(userId);
    const out: ChatThread[] = [];
    for (const c of contacts) {
      const recent = await this.store.between(userId, c.peerId, 30);
      // A withdrawn message never heads the thread preview (v90).
      const last = recent.filter((m) => m.deletedAt == null).at(-1);
      const pendingIds = recent.filter((m) => m.senderId === userId && m.deliveredAt == null).map((m) => m.id);
      const unread = recent.filter((m) => m.recipientId === userId && m.readAt == null).length;
      out.push({
        contactId: c.contactId,
        peerId: c.peerId,
        peerName: (await this.store.displayName(c.peerId)) ?? undefined,
        lastBody: last ? (last.body || (last.hasMedia ? mediaPreview(last.mediaMime) : '')) : undefined,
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

  /** v90: WhatsApp-style delete-for-everyone (sender only, tombstone remains). */
  async withdraw(userId: string, id: string) {
    return this.store.deleteMessage(userId, id, this.o.clock());
  }

  /** v88: the decrypted media bytes — participants only, nobody else. */
  async media(userId: string, id: string) {
    return this.store.readMedia(userId, id);
  }
}
