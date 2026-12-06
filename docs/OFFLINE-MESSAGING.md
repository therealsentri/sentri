# Offline messaging in Sentri (v81+82)

## What is real and what is not

| Method | Works without internet | Status |
|---|---|---|
| **Nearby Connections** (Bluetooth + Wi-Fi Direct) | Yes | **Implemented.** Real device-to-device messaging. The platform picks Bluetooth or Wi-Fi Direct and switches on its own. |
| **SMS** (emergency alert only) | Yes, mobile network | **Implemented in v80.** One text per emergency contact with the last location, refreshed after 500 m of movement while the outage lasts. Never used for a duress PIN. |
| **Satellite** (paired gateway) | Yes, with hardware | **Mode implemented in v82, honestly gated.** The mode works the way the open-source satellite stacks do it: a paired gateway (a MeshSat-style Iridium SBD node, or an OpenOrbitLink-style pass scheduler) owns the radio; the app hands it wire JSON and queues messages until the gateway accepts them. With NO gateway paired the transport reports unavailable and nothing is claimed - never a fake satellite send. |
| **Server / push inbox** | No | Existing app inbox and FCM push, used as soon as data returns. |

### Chats (v82)

The Offline messages section is now a real chat, not a status list:

- Every nearby phone is its own conversation; the **Everyone** thread is where an emergency broadcast lands.
- A conversation survives a restart (the outbox is stored on the phone, same as before).
- An offline chat message that arrives while the app is not open posts a **normal message notification** with the sender's name, like WhatsApp/Telegram - a chat is not an alarm, so it never rings like one (an emergency keeps the full alarm).

### Satellite mode (v82)

- `SatelliteTransport` wraps a replaceable `SatelliteProvider`.
- `IridiumSbdGateway` is the shipped provider slot: it connects to the paired gateway over the local network and transmits wire JSON within the ~340-byte SBD burst budget. A payload too large for one burst is refused and stays queued - never truncated, nothing half-said on the far side.
- While no gateway is paired (the shipped default) the transport is unavailable and the mesh queue continues to offer messages to Nearby; no satellite message is ever marked sent.

## What the app does

- Home → Offline messages shows connection state, nearby devices, every conversation and message, and a send box.
- Every message leaves the phone only if a transport actually accepted it. A message with no device in range stays **Waiting** and is retried when a device comes back or data returns.
- Receipts are real: the receiving phone sends an acknowledgement, and the sender only marks a message **Delivered** when that acknowledgement arrives.
- A phone in the middle **relays** messages for two phones that cannot see each other, with a hop limit, so a chain of nearby people extends the reach.
- The system keeps working if Nearby is denied, missing, or fails; SMS and the online inbox remain the safety net.
- TLS handshake failures (e.g. `HandshakeException: Connection terminated during handshake`) are treated as a network condition, never written to the crash notebook - and from v82 the app no longer offers or sends crash reports to people at all.

## Verification done here

- Automated tests simulate several phones with controllable range: delivery + acknowledgement, queued-until-reconnection, relaying through a middle phone, no-transport behaviour, the crash-notebook regression, the satellite rail (unpaired: nothing claimed; paired: payload accepted, marked sent) and the incoming-message notification callback. `flutter test` runs these in CI.
- Backend build and all 264 runnable backend tests pass.
- Automated tests cannot exercise real radios or satellite passes.

## What still needs real devices (documented, not claimed as tested)

Automatic Bluetooth ↔ Wi-Fi Direct switching, actual radio range, and real multi-hop relay must be checked with two or three physical Android phones:

1. Install the build on two or three phones, grant Nearby Devices / Bluetooth permissions, and open **Offline messages** on each.
2. Turn off mobile data and Wi-Fi on all of them (keep Bluetooth on). Confirm each phone lists the others as nearby devices.
3. Send a text from phone A; confirm it appears on B and C with the notification, and that A changes from *Sent* to *Delivered*.
4. Move C out of range so only B sits between A and C. Send from A and confirm C receives a relayed message with a hop count.
5. Force-stop A, then reopen; confirm its queued messages survived and are retried.
6. Trigger an emergency while offline: contacts must receive the SMS, and nearby phones must receive the SOS message.
7. Restore data: confirm the app inbox refreshes as usual.

Satellite needs a paired gateway: build or obtain a MeshSat-style node (Iridium SBD), pair it, and confirm queued messages go out on the next pass.
