/**
 * v85: chat between accepted emergency contacts who both have the app.
 *
 * The delivery story is the honest version of "free mode": a message is
 * written ONCE and the server does the waiting.
 *  - The SENDER needs a brief data connection to hand the message over (the
 *    handover retries from the app's outbox automatically).
 *  - The RECIPIENT needs nothing at the moment of sending: the message sits
 *    on the server and lands the moment their phone next connects or they
 *    open the app — pushed, not polled.
 *  - Nearby, both phones offline: the app's device-to-device mesh carries the
 *    chat with no data on either side (see the mobile chat controller).
 *
 * `delivered_at` is set ONLY when the recipient's phone actually took the
 * message (push arrived / fetch acked). Nothing is ever claimed delivered
 * because a push call returned 200.
 */
export interface ChatMessage {
  id: string;
  senderId: string;
  recipientId: string;
  body: string;
  createdAt: number;
  deliveredAt?: number;
  readAt?: number;
}

export interface ChatThread {
  /** The contact entry id this chat is anchored to (stable across both sides). */
  contactId: string;
  /** The other person's user id. */
  peerId: string;
  peerName?: string;
  lastBody?: string;
  lastAt?: number;
  lastFromMe?: boolean;
  /** Message ids sent by me that their phone has not taken yet. */
  pendingIds: string[];
  unread: number;
}

export interface ChatStore {
  /** Resolves the Sentri user behind one of MY accepted contact entries, or null. */
  peerFor(contactId: string, ownerId: string): Promise<string | null>;
  insert(m: ChatMessage): Promise<void>;
  /** The conversation between two users, oldest last. */
  between(a: string, b: string, limit: number): Promise<ChatMessage[]>;
  /** Messages addressed TO `user` delivered on take (ack). */
  markDelivered(user: string, ids: string[], at: number): Promise<number>;
  /** Messages sent BY `user` that the other side has taken (for ticks). */
  deliveredFor(user: string, since: number): Promise<{ id: string; peerId: string; deliveredAt: number }[]>;
  /** People I can chat with: my accepted contact entries that resolved to app users. */
  chatContacts(ownerId: string): Promise<{ contactId: string; peerId: string }[]>;
  displayName(userId: string): Promise<string | null>;
  unreadCount(userId: string): Promise<number>;
  purge(now: number): Promise<number>;
}
