# Offline messaging in Sentri (v81–v84)

## v85 fix: why it showed "Nearby devices: 0"

The Nearby Connections rail never ASKED for the Android 12+ **Nearby Devices**
runtime permission — discovery silently failed and the screen showed zero
devices even with two phones side by side. Fixed: every start now asks for the
exact permissions it needs, and the status card lists every rail with the real
reason it is not up (permission denied / Bluetooth off / no hotspot / no node
paired), plus a **Fix & restart** button.

## What is real and what is not

| Method | Works without internet | Reach | Status |
|---|---|---|---|
| **Nearby Connections** (Bluetooth + Wi-Fi Direct) | Yes | ~30–100 m | **Implemented.** Real device-to-device messaging. The platform picks Bluetooth or Wi-Fi Direct and switches on its own. |
| **Bluetooth advertise mesh** (BitChat-style) | Yes, no pairing | ~30 m | **Implemented in v83** (`ble_mesh_transport.dart`). Messages ride BLE advertisements in chunks (no connection, no pairing, like BitChat); `flutter_blue_plus` scans, `flutter_ble_peripheral` announces; reassembly + dedup by id. |
| **Wi-Fi broadcast** (shared LAN or one phone's hotspot) | Yes | hotspot range + the LAN | **Implemented in v83** (`udp_lan_transport.dart`). UDP broadcasts on every interface: two phones sharing ONE Wi-Fi (even the phone's own hotspot) chat instantly with no data, like Briar's LAN channel. One manual step: turn the hotspot on (Settings → Hotspot); the app hints it. |
| **Meshtastic LoRa** (paired node) | Yes, no internet, no SIM | **kilometres per hop** | **Implemented in v84** (`meshtastic_transport.dart`). The phone talks to a paired Meshtastic node over Bluetooth (official client API: `toradio`/`fromradio` GATT characteristics) and the node carries the text over its long-range mesh. Hand-rolled proto3 codec (no generated protobuf library). Broadcast text on port `TEXT_MESSAGE_APP` with `hop_limit` 3. With no node paired the rail stays honestly unavailable and messages stay queued. Hardware: any Meshtastic node (~₦40–70k), `meshtastic/firmware` on GitHub. |
| **Offline mesh broadcast** (emergency alert) | Yes, Bluetooth / Wi-Fi Direct | nearby phones chain it forward | **The rail in v90.** The SOS is offered to nearby phones, which relay it silently until an emergency contact's phone takes it. v90 removed carrier SMS (SEND_SMS) to keep the Play listing simple. |
| **Satellite** (paired gateway) | Yes, with hardware | beyond horizon | **Mode implemented in v82, honestly gated; gateway chain documented in v83.** The app hands wire JSON over the local network to the paired node and queues everything until a pass; nothing is claimed until the gateway accepts it. |
| **Server / push inbox** | No | global | Existing app inbox and FCM push, used as soon as data returns. |

### Chats (v82)

The Offline messages section is now a real chat, not a status list:

- Every nearby phone is its own conversation; the **Everyone** thread is where an emergency broadcast lands.
- A conversation survives a restart (the outbox is stored on the phone, same as before).
- An offline chat message that arrives while the app is not open posts a **normal message notification** with the sender's name, like WhatsApp/Telegram - a chat is not an alarm, so it never rings like one (an emergency keeps the full alarm).

### Satellite mode (v82–v83)

- `SatelliteTransport` wraps a replaceable `SatelliteProvider`.
- `IridiumSbdGateway` is the shipped provider slot: it connects to the paired gateway over the local network and transmits wire JSON within the ~340-byte SBD burst budget. A payload too large for one burst is refused and stays queued - never truncated, nothing half-said on the far side.
- While no gateway is paired (the shipped default) the transport is unavailable and the mesh queue continues to offer messages to Nearby; no satellite message is ever marked sent.

#### The open-source gateway chain (all real GitHub repos)

Where the hardware fits and which repo does what:

| Repo | What it gives |
|---|---|
| `meshsat/meshsat-android` | The Android gateway app the phone pairs with: Iridium SBD through the node's RockBLOCK 9603, messages queued until the pass (340 B out / 270 B in). This is what `IridiumSbdGateway` connects to. |
| `meshsat/meshsat-hub` | The hub server side: SBD mobile-originated via Cloudloop webhook + REST, SMAZ2 compression with a Meshtastic-compatible dictionary, SBD fragmentation/reassembly (340 B MO / 270 B MT), end-to-end AES-256-GCM. |
| `mikalhart/IridiumSBD` | The classic modem-side SBD library (RockBLOCK 9603 firmware reference). |
| `rock7/RockBLOCK-9704` | The newer RockBLOCK 9704 firmware, including the async MO queue the far side of our queue rides. |
| `rorsat-ltd/kosmos` | The Iridium SBD DirectIP receiver that turns satellite messages into HTTP webhooks - the last leg that can feed our backend, which then pushes the offline message to the recipient like any other message. |
| `theoddden/Float-Protocols` | A bridge across Iridium SBD / Inmarsat C / VSAT / HF with the coming Iridium NTN + AST SpaceMobile IoT APIs pre-fitted. |

How Sentri rides it end to end: a phone offline anywhere hands its queued messages to the paired MeshSat node (Bluetooth or the local network); the node waits for the next Iridium pass and bursts them up (≤340 B); the hub or kosmos receives them as a webhook; our backend stores and delivers them as push notifications to the person addressed - the same channel every other Sentri message already uses. Nobody between the offline phone and its contact needs to be online;

## What the app does

- Home → Offline messages shows connection state, nearby devices, every conversation and message, and a send box.
- Every message leaves the phone only if a transport actually accepted it. A message with no device in range stays **Waiting** and is retried when a device comes back or data returns.
- Receipts are real: the receiving phone sends an acknowledgement, and the sender only marks a message **Delivered** when that acknowledgement arrives.
- A phone in the middle **relays** messages for two phones that cannot see each other, with a hop limit, so a chain of nearby people extends the reach.
- The system keeps working if Nearby is denied, missing, or fails; the online inbox remains the safety net.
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
6. Trigger an emergency while offline: nearby phones must receive and relay the SOS message.
7. Restore data: confirm the app inbox refreshes as usual.

Satellite needs a paired gateway: build or obtain a MeshSat-style node (Iridium SBD), pair it, and confirm queued messages go out on the next pass.

## v89: the social relay - phones as a free human chain

When a chat message cannot touch the server and SMS is not wanted or available,
it crosses the social relay: nearby phones carry it hop by hop (up to 7, like
the BitChat-style design) WHILE DENYING THEMSELVES. A phone in the middle:

- notifies nobody, opens nothing, acknowledges nothing;
- simply re-broadcasts the message onward, routing by recipient phone hash;
- retries when the chain reconnects (a person walks into range later).

Only the phone whose hash matches "the person this is for" opens it, shows it
in the chat, and sends an ack that walks back across the same chain in reverse.
Only then does the sender's bubble turn delivered (nearby). Emergency SOS
broadcasts keep the older loud behaviour: every phone in range rings, every
phone acks.

The chain needs PEOPLE, not network signal - markets, campuses, estates,
buses. Network signal is irrelevant to this layer; that is what makes it
free everywhere.
