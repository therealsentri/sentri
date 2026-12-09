import { describe, expect, it } from 'vitest';
import { randomUUID } from 'node:crypto';
import { MemoryChat } from '../src/modules/chat/memory-chat.js';
import { ChatService } from '../src/modules/chat/service.js';

/** A push sender that records every send; `reachable` decides whether it succeeds. */
function push(reachable: boolean) {
  const sent: { userId: string; kind: string; text: string; chatFrom?: string }[] = [];
  const sender = {
    sent,
    sendToUser: async (userId: string, p: { kind: string; text: string }) => {
      sent.push({ userId, kind: p.kind, text: p.text });
      return reachable;
    },
    sendToContact: async () => reachable,
  };
  return Object.assign(sender, { asPush: sender as never });
}

function serviceWith(chat: MemoryChat, senderObject: ReturnType<typeof push>) {
  return { svc: new ChatService(chat, senderObject.asPush, { clock, newId: randomUUID }), sender: senderObject };
}

const clock = (() => {
  let t = 1_700_000_000_000;
  return () => (t += 1000);
})();

function service(chat: MemoryChat, sender = push(true)) {
  return serviceWith(chat, sender);
}

describe('chat between accepted contacts', () => {
  it('delivers to the other phone even when the push fails — the server keeps it and it lands on their next connect (free-mode style)', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'contact-1', 'ada', 'Ada');
    const { svc, sender } = serviceWith(chat, push(false)); // recipient's phone unreachable right now
    const r = await svc.send('me', 'contact-1', 'I am almost home');
    // The send SUCCEEDS: the message is stored; delivery happens when their phone connects.
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    expect(r.pushOk).toBe(false);
    expect(sender.sent[0]?.kind).toBe('chat');
    chat.addChatLink('ada', 'contact-1-rev', 'me'); // the contact entry on Ada's side
    const fetched = await svc.messages('ada', 'contact-1-rev');
    expect(fetched?.some((m) => m.body === 'I am almost home')).toBe(true);
  });

  it('never lets strangers chat: only accepted contact entries resolve', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'contact-1', 'ada');
    const { svc } = serviceWith(chat, push(true));
    expect((await svc.send('me', 'contact-1', 'hello')).ok).toBe(true);
    // A contact id the sender does not own, or one that is not linked, is refused.
    expect((await svc.send('intruder', 'contact-1', 'hello')).ok).toBe(false);
    expect((await svc.send('me', 'no-such-contact', 'hello')).ok).toBe(false);
  });

  it('delivery is honest: a message is delivered only after the recipient\'s phone acks it', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    chat.addChatLink('ada', 'c9', 'me');
    const { svc } = serviceWith(chat, push(true));
    const r = await svc.send('me', 'c1', 'ping');
    expect(r.ok).toBe(true);
    if (!r.ok) return;
    // Before any ack nothing is delivered - not even when the push "succeeded".
    expect((await svc.deliveredSince('me', 0)).find((d) => d.id === r.message.id)).toBeUndefined();
    // Ada's phone takes the message (push arrives, app fetches, acks).
    await svc.ack('ada', [r.message.id]);
    expect((await svc.messages('me', 'c1'))?.find((m) => m.id === r.message.id)?.deliveredAt).toBeTypeOf('number');
    // A sender can never ack their own outbound message (checked BEFORE any
    // thread fetch, because the recipient fetching the thread is a real ack).
    const r2 = await svc.send('ada', 'c9', 'pong');
    if (!r2.ok) throw new Error('send failed');
    await svc.ack('ada', [r2.message.id]); // acking as the sender - must not count
    expect((await svc.deliveredSince('ada', 0)).find((d) => d.id === r2.message.id)).toBeUndefined();
    // Now the recipient's phone fetches the thread - a REAL ack this time.
    await svc.messages('me', 'c1');
    expect((await svc.deliveredSince('ada', 0)).find((d) => d.id === r2.message.id)?.deliveredAt).toBeTypeOf('number');
  });

  it('threads show the last message and who wrote it', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada', 'Ada');
    const { svc } = serviceWith(chat, push(true));
    await svc.send('me', 'c1', 'good morning');
    const threads = await svc.threads('me');
    expect(threads).toHaveLength(1);
    expect(threads[0].peerName).toBe('Ada');
    expect(threads[0].lastBody).toBe('good morning');
    expect(threads[0].lastFromMe).toBe(true);
  });

  it('keeps the message history in order for both sides', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    chat.addChatLink('ada', 'c2', 'me');
    const { svc } = serviceWith(chat, push(true));
    await svc.send('me', 'c1', 'one');
    await svc.send('ada', 'c2', 'two');
    await svc.send('me', 'c1', 'three');
    const a = await svc.messages('me', 'c1');
    const b = await svc.messages('ada', 'c2');
    expect(a?.map((m) => m.body)).toEqual(['one', 'two', 'three']);
    expect(b?.map((m) => m.body)).toEqual(['one', 'two', 'three']);
  });

  it('rejects an empty message', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    const { svc } = serviceWith(chat, push(true));
    expect((await svc.send('me', 'c1', '   ')).ok).toBe(false);
  });

  it('v88 edit: the sender can correct their own message, nobody else can', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    chat.addChatLink('ada', 'c2', 'me');
    const { svc } = serviceWith(chat, push(true));
    const r = await svc.send('me', 'c1', 'I wil be late');
    if (!r.ok) throw new Error('send failed');
    // Stranger edit: refused.
    expect(await svc.edit('ada', r.message.id, 'hacked')).toBeNull();
    // The sender edits within the window: both sides read the new body.
    const m = await svc.edit('me', r.message.id, 'I will be late');
    expect(m?.body).toBe('I will be late');
    expect(m?.editedAt).toBeTypeOf('number');
    await chat.addChatLink('ada', 'c2', 'me');
    expect((await svc.messages('ada', 'c2'))?.find((x) => x.id === r.message.id)?.body).toBe('I will be late');
  });

  it('v90 delete-for-everyone: the sender withdraws; both sides see a tombstone; nobody else can', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    chat.addChatLink('ada', 'c2', 'me');
    const { svc } = serviceWith(chat, push(true));
    const r = await svc.send('me', 'c1', 'take this back');
    if (!r.ok) throw new Error('send failed');
    // Stranger delete: refused.
    expect(await svc.withdraw('ada', r.message.id)).toBeNull();
    // The sender withdraws: the row stays, tombstoned on both sides.
    const m = await svc.withdraw('me', r.message.id);
    expect(m?.deletedAt).toBeTypeOf('number');
    // A second withdraw idempotently does nothing.
    expect(await svc.withdraw('me', r.message.id)).toBeNull();
    const mine = (await svc.messages('me', 'c1'))?.find((x) => x.id === r.message.id);
    const theirs = (await svc.messages('ada', 'c2'))?.find((x) => x.id === r.message.id);
    expect(mine?.deletedAt).toBeTruthy();
    expect(theirs?.deletedAt).toBeTruthy();
    // The withdrawn message never heads the thread preview.
    const th = (await svc.threads('ada')).find((x) => x.contactId === 'c2');
    expect(th?.lastBody).toBeUndefined();
  });
  it('v88 media: a photo rides the message; only the two participants can fetch the bytes', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    chat.addChatLink('ada', 'c2', 'me');
    const { svc } = serviceWith(chat, push(true));
    const r = await svc.send('me', 'c1', 'look', { mime: 'image/jpeg', dataB64: 'aGVsbG8=' });
    expect(r.ok).toBe(true);
    if (!r.ok) throw new Error('send failed');
    expect(r.message.hasMedia).toBe(true);
    expect(r.message.mediaMime).toBe('image/jpeg');
    const list = await svc.messages('ada', 'c2');
    const onAda = list?.find((x) => x.id === r.message.id);
    expect(onAda?.hasMedia).toBe(true);
    expect((await svc.media('ada', r.message.id))?.mime).toBe('image/jpeg');
    expect((await svc.media('me', r.message.id))?.mime).toBe('image/jpeg');
    // A stranger gets nothing, not even a 200.
    expect(await svc.media('intruder', r.message.id)).toBeNull();
    expect((await svc.media('ada', 'no-such-id'))).toBeNull();
  });

  it('v88 read receipt: only the recipient flipping read turns the sender green', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    chat.addChatLink('ada', 'c2', 'me');
    const { svc } = serviceWith(chat, push(true));
    const r = await svc.send('me', 'c1', 'seen?');
    if (!r.ok) throw new Error('send failed');
    expect((await svc.deliveredSince('me', 0)).find((d) => d.id === r.message.id)?.readAt).toBeUndefined();
    await svc.read('ada', [r.message.id]);
    const d = (await svc.deliveredSince('me', 0)).find((x) => x.id === r.message.id);
    expect(d?.deliveredAt).toBeTypeOf('number');
    expect(d?.readAt).toBeTypeOf('number');
    // Re-reading is not a new event.
    expect(await svc.read('ada', [r.message.id])).toBe(0);
  });

  it('v88 threads preview a photo / voice note with no caption', async () => {
    const chat = new MemoryChat();
    chat.addChatLink('me', 'c1', 'ada');
    const { svc } = serviceWith(chat, push(true));
    await svc.send('me', 'c1', '', { mime: 'audio/mp4', dataB64: 'aGVsbG8=' });
    expect((await svc.threads('me'))[0].lastBody).toMatch(/Voice note/);
  });
});
