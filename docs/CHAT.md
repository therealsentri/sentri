# Chat in Sentri (v85–v88)

Conversations with your **accepted emergency contacts** — a real messenger, not a status board.

## v88: ticks, edits, photos and voice notes; v90: the no-data rail is the offline mesh

- **Ticks are WhatsApp-honest:** ⏱ waiting → ✓ sent (the server or the carrier
  took it) → ✓✓ delivered (their phone really received it) → **green ✓✓ read**
  (they opened the thread — the other side's app confirms, nobody fakes it).
- **The no-data rail is the offline mesh (v90).** When the server cannot be reached, the
  message hops phone-to-phone over Bluetooth/Wi-Fi Direct until it reaches the contact.
  One tick is earned only when a phone of the chain truly takes it; ✓✓ only when their
  ack travels back. SMS was retired — it never reached the native channel anyway, and
  dropping SEND_SMS makes the Play Store listing straightforward.
- **Editing:** the sender can correct a sent message (24 h window server-side;
  works offline — the edit queues and pushes on the next refresh). Bubbles show
  an `Edited` tag like WhatsApp.
- **Photos & voice notes** ride the same encrypted server handover (≤ ~5 MB,
  media bytes live encrypted on the message row and are served only to the two
  participants). Photos come from gallery or camera; voice notes are recorded
  in-cloud-free on-device (m4a) and play right in the bubble.
- **Avatars:** the chat shows the SAME character the person wears on the
  Emergency contacts screen.

## v86: chat is PEOPLE, not devices

- The chat list is one thread per ACCEPTED emergency contact, built from the
  phone's cached contact list (works with no network at all).
- Nearby mesh messages are ROUTED to the right contact: every outgoing mesh
  message carries a hash of the sender's phone number (FNV-1a over the
  normalised E.164 digits, 16 hex chars — deterministic across phones, no raw
  number on the radio). The receiver matches that hash against its contact list
  and the message lands inside that person's chat — `Ada`, never `Sentri d4f2`.
- Messages from an UNKNOWN nearby phone are kept safe and notified, but they do
  not appear in the Chats list (they stay visible on the offline status screen) —
  honouring "chat with people, not gadgets".

## How a message travels (all of it real, nothing claimed that didn't happen)

| Situation | What happens | What the tick says |
|---|---|---|
| Their phone has data | Server stores + pushes instantly | ✓✓ Delivered (only after THEIR phone acks) |
| **Their phone has NO data** | Server keeps the message; FCM/APNs hold it up to 7 days; it lands the moment their phone connects or they open the app | ✓ Sent → ✓✓ Delivered on arrival |
| **Both phones have NO data, you are near each other** | Bluetooth/Wi-Fi Direct mesh carries it directly (v81–v84 rails) | ✓✓ Delivered · nearby |
| Sender offline, recipient far | Nothing invents a delivery; the message stays "Waiting" | ⏱ Waiting |

### The honest Free-Mode note

Facebook Free Mode works because **Facebook pays the networks** to exempt its traffic.
An app cannot do that alone. So Sentri's chat does what genuinely works without the
carrier deal: store-and-forward on the server (the recipient does not need data when
you write), the device-to-device mesh when you are close (no data anywhere), and the
contact's phone takes the message the instant any connection appears. The UI says
exactly which of these happened for every message.

## Themes

Eight Messenger-style colour themes (classic, sunset, ocean, forest, mango, lilac,
mint, night), picked per conversation from the palette button; the choice is stored
on the phone.

## Backend

- `POST /v1/chat` — hand a message over (accepted contacts only; rate limited 90/min).
- `GET /v1/chat` — thread list with last message and unread counts.
- `GET /v1/chat/:contactId` — the conversation; fetching as the recipient acks delivery.
- `POST /v1/chat/ack` — the recipient's phone confirms taken message ids.
- `GET /v1/chat/delivered?since=` — ticks: which of MY messages the other side took.
- Storage: `chat_messages` (migration `013_chat.sql`), bodies encrypted at rest,
  90-day retention; chat pushes ride a 7-day FCM/APNs TTL and the quiet
  `sentri_offline_chat` channel — a chat is a chat, not an alarm.
