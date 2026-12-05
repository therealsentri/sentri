# Offline messaging in Sentri (v81)

## What is real and what is not

| Method | Works without internet | Status |
|---|---|---|
| **Nearby Connections** (Bluetooth + Wi-Fi Direct) | Yes | **Implemented.** Real device-to-device messaging. The platform picks Bluetooth or Wi-Fi Direct and switches on its own. |
| **SMS** (emergency alert only) | Yes, mobile network | **Implemented in v80.** One text per emergency contact with the last location, refreshed after 500 m of movement while the outage lasts. Never used for a duress PIN. |
| **Server / push inbox** | No | Existing app inbox and FCM push, used as soon as data returns. |
| **Satellite** | — | **Not implemented and not claimed.** It needs satellite hardware and a provider account. The app says plainly that it is unavailable. A provider SDK can be added later behind the same `OfflineTransport` interface; no fake success is reported. |

## What the app does

- A new **Offline messages** section (Home → Offline messages) shows connection state, nearby devices, every queued/sent/delivered/relayed message, and a send box.
- Every message leaves the phone only if a transport actually accepted it. A message with no device in range stays **Waiting** and is retried when a device comes back or data returns.
- Receipts are real: the receiving phone sends an acknowledgement, and the sender only marks a message **Delivered** when that acknowledgement arrives.
- A phone in the middle **relays** messages for two phones that cannot see each other, with a hop limit, so a chain of nearby people extends the reach.
- The system keeps working if Nearby is denied, missing, or fails; SMS and the online inbox remain the safety net.
- TLS handshake failures (e.g. `HandshakeException: Connection terminated during handshake`) are treated as a network condition, never written to the crash notebook.

## Verification done here

- Automated tests simulate three phones with controllable range: delivery + acknowledgement, queued-until-reconnection, relaying through a middle phone, no-transport behaviour, and the crash-notebook regression. `flutter test` runs these in CI.
- Backend build and all 264 runnable backend tests pass.
- Automated tests cannot exercise real radios.

## What still needs real devices (documented, not claimed as tested)

Automatic Bluetooth ↔ Wi-Fi Direct switching, actual radio range, and real multi-hop relay must be checked with two or three physical Android phones:

1. Install the build on two or three phones, grant Nearby Devices / Bluetooth permissions, and open **Offline messages** on each.
2. Turn off mobile data and Wi-Fi on all of them (keep Bluetooth on). Confirm each phone lists the others as nearby devices.
3. Send a text from phone A; confirm it appears on B and C, and that A changes from *Sent* to *Delivered*.
4. Move C out of range so only B sits between A and C. Send from A and confirm C receives a relayed message with a hop count.
5. Force-stop A, then reopen; confirm its queued messages survived and are retried.
6. Trigger an emergency while offline: contacts must receive the SMS, and nearby phones must receive the SOS message.
7. Restore data: confirm the app inbox refreshes as usual.

No satellite test is possible: the app does not expose a satellite transport.
