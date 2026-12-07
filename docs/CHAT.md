# Chat in Sentri (v85)

Conversations with your **accepted emergency contacts** — a real messenger, not a status board.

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
