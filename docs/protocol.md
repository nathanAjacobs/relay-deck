# Relay Deck protocols

Relay Deck has three parts:

- **Core** (`relay-deck-core.exe`, Rust): runs as the logged-in Windows user. It owns the control library, each phone's arrangement, the paired phones, the TLS server, hotkey injection and the link to Voicemeeter.
- **Desktop GUI** (Flutter): edits the control library. It talks to the core over a local named pipe.
- **Mobile app** (Flutter): places the library's controls as widgets on its own pages, and asks the core to press buttons and move faders, over TLS on the local network.

```
 Flutter desktop ──named pipe (IPC)──▶ relay-deck-core ◀──TLS 1.3 (LAN)── Flutter mobile
                                       │  SendInput   │  VoicemeeterRemote64.dll
                                       ▼              ▼
                                    Windows       Voicemeeter
```

## Controls and widgets

The deck is split in two, like widgets on an Android home screen:

- **The library** belongs to the PC. The desktop app adds, edits and orders its controls. Each control has an id, a label, a color and a kind:

  | Kind | What it does | Value |
  |---|---|---|
  | `button` | presses a hotkey on the PC | none |
  | `vmGain` | a channel strip: the gain fader with the strip's or bus's buttons; `meter: true` draws its level beside it | `gain` in dB (−60 to +12), and each button 0 or 1 |
  | `vmMute` | toggles a strip's or bus's mute | `mute`: 0 or 1 |
  | `vmMeter` | shows a strip's or bus's level, read-only | none |

  Voicemeeter targets are `{ "kind": "strip" | "bus", "index": 0–7 }`.

  A channel strip's buttons depend on its target and on the running edition. The PC works them out (`strip_params` in `relay-voicemeeter`):

  | Target | Buttons |
  |---|---|
  | hardware input strip | `A1`…, `B1`…, `mono`, `solo`, `mute` |
  | virtual input strip | `A1`…, `B1`…, `solo`, `mute` |
  | bus | `mono`, `mute` |

  There is one routing button per bus: A1/B1 on Standard, A1–A3/B1–B2 on Banana, and A1–A5/B1–B3 on Potato. A parameter Voicemeeter refuses to read is left out.

- **An arrangement** belongs to one phone, and the PC stores it so it survives reinstalls. It is a snap grid of `cols × rows` cells (2–8 × 2–12, 4 × 6 by default) and up to 10 pages. Each widget places one control at `col`, `row` with a `width` and `height` in cells. Widgets on a page can't overlap or leave the grid, and the same control may be placed more than once. A new phone gets the template arrangement; deleting a control on the PC removes its widgets from every arrangement.

Both are versioned. The PC assigns the next version on each save. `protocol/fixtures/library.json` and `arrangement.json` are examples.

A v1 `layout.json` is migrated on first start: its buttons become the library, its grid becomes the template arrangement, and the old file is kept as `layout.v1.json`.

Message types are defined twice:
- in Rust: `core/crates/relay-model`;
- in Dart: `packages/relay_protocol`.

Both are tested against the same golden JSON in `protocol/fixtures`, so any drift fails the tests on both sides. All JSON uses camelCase keys. Binary values (nonces, proofs, MACs, secrets) are standard base64.

## GUI ↔ core IPC

**Transport.** The named pipe `\\.\pipe\RelayDeck.Core.<user SID>`. Its DACL grants access to the current user and SYSTEM only, and remote clients are rejected. The core creates it as the first instance, so a second core exits with code 2.

**Framing.** Each frame is a `u32` **little-endian** length followed by UTF-8 JSON. The maximum frame size is 1 MiB.

**Messages.**

```jsonc
// GUI → core
{ "id": 1, "method": "getState", "params": null }
// core → GUI, answering that id
{ "id": 1, "result": { ... } }        // or { "id": 1, "error": "message" }
// core → GUI, at any time
{ "event": "libraryChanged", "data": { "library": { ... } } }
```

| Method | Params | Result |
|---|---|---|
| `getState` | none | `{ library, devices[], server{id,name,port,thumbprint}, pairing?, audio }` |
| `getSupportedKeys` | none | `{ keys: [{name, group}] }` |
| `saveLibrary` | `{ library }` | `{ library }`. The core validates the library, assigns the next version, saves it, drops widgets of deleted controls from every arrangement, and pushes the changes to phones. |
| `testButton` | `{ action }` | `null`. The core runs the action on this PC. |
| `startPairing` | none | `{ code, qrPayload, expiresAt }` |
| `cancelPairing` | none | `null` |
| `removeDevice` | `{ deviceId }` | `null`. The device's live session is dropped. |
| `renameServer` | `{ name }` | `null` |

Events: `libraryChanged {library}`, `devicesChanged {devices}`, `pairingCompleted {deviceId,name}`, `pairingClosed`, `serverChanged {…server}`, `audioChanged {…audio}`.

`audio` is `{ state, edition?, strips[], buses[] }`:
- `state` is `notInstalled` (the Voicemeeter remote DLL wasn't found), `notRunning` or `connected`.
- `edition` is `standard`, `banana` or `potato`, while connected.
- Each strip and bus is `{ index, name, label, virtual }`, where `name` is Voicemeeter's fixed name (`Input 1`, `VAIO`, `A1`) and `label` is what the user typed in Voicemeeter. The editor uses these to name targets.

## Phone ↔ core

**Transport.** TCP port 47130 by default. If that port is taken, the core uses a random port and advertises it over mDNS.

**TLS.** TLS 1.3 only, using rustls with the ring provider.
- The PC's certificate is a self-signed ECDSA P-256 certificate. It is created on first run, and its private key is stored DPAPI-protected (current user) in `%APPDATA%\RelayDeck`.
- The certificate's identity is its **thumbprint**: the SHA-256 of its DER encoding, as uppercase hex.
- Phones **pin** the thumbprint. There are no client certificates: phones authenticate inside TLS with a per-device secret.

**Framing.** Each frame is a `u32` **big-endian** length followed by one JSON object, with `type` naming the message. The maximum frame size is 256 KiB.

**Discovery.** The core advertises the mDNS service `_relaydeck._tcp.local.` with these TXT records:

| Key | Value |
|---|---|
| `sid` | server id |
| `name` | PC name |
| `fp` | first 16 hex characters of the thumbprint |
| `pv` | protocol version |
| `pid` | only while pairing is open: the first 8 bytes, in hex, of `SHA-256("relaydeck-pairing-v1:" + code)` |

Phones also remember the last address that worked.

**Every connection starts with** this message from the PC:

`serverHello { protocolVersion, serverId, serverName, nonce }`

The `nonce` is 32 random bytes.

### Pairing

Pairing is adapted from VirtualKmSwitch.

1. On the PC, **Devices → Pair a phone** opens a pairing window. The window stays open for 5 minutes or 10 attempts, and closes on the first success.
2. The window has a 16-character code from a 32-symbol alphabet, which is 80 bits. It is shown as `XXXX-XXXX-XXXX-XXXX` and as a QR code with this payload:

   ```
   relaydeck://pair?v=1&h=<ipv4,…>&p=<port>&fp=<thumbprint>&c=<code>&n=<pc name>
   ```

3. **QR path:** the phone pins `fp` before connecting.
   **Typed-code path:** the phone finds the PC by `pid` over mDNS, or uses an address the user typed. It accepts any certificate and records the thumbprint it observes.
4. The exchange, where `tp` is the PC thumbprint *as observed by the verifier*:

   ```
   phone → pairRequest   { clientNonce, deviceName, platform }
   PC    → pairChallenge { proof = HMAC-SHA256(code, ["relaydeck-pair-v1","server",tp,clientNonce,serverNonce]) }
           phone verifies; a wrong code or a different certificate (a man in the middle) fails here
   phone → pairConfirm   { proof = HMAC-SHA256(code, ["relaydeck-pair-v1","client",tp,clientNonce,serverNonce]) }
   PC    → pairResult    { accepted, deviceId, deviceSecret }   // 32 random bytes
   ```

   - `[…]` is each field written as a `u32` little-endian length followed by its bytes.
   - The code used as the HMAC key is the normalized code: uppercase, without dashes.
   - `serverNonce` is the `serverHello` nonce.

5. The phone stores `{serverId, thumbprint, deviceId, deviceSecret, hosts, port}` in secure storage. The PC stores the secret DPAPI-protected in `devices.json`.

### Session

```
phone → auth  { deviceId, mac = HMAC-SHA256(deviceSecret, ["relaydeck-auth-v1",tp,nonce,deviceId]) }
PC    → authOk | authFailed { reason }
phone → hello { libraryVersion, arrangementVersion }
PC    → library { library }               // if the phone's copy is stale, and whenever it is saved
PC    → arrangement { arrangement }       // likewise, for this phone's arrangement
PC    → controlState { available, values } // right after hello, then whenever a value changes
phone → saveArrangement { arrangement }
PC    → saveArrangementResult { ok, error? } // on success, followed by the stored `arrangement`
phone → press { controlId, libraryVersion, param? } // buttons, mute toggles, and a channel strip's buttons (`param`)
PC    → pressResult { controlId, ok, error? }
phone → setValue { controlId, value }    // faders, in dB
phone → watchMeters { controlIds[] }     // at most 64; replaces the previous set
PC    → meters { levels: { controlId: [dB, …] } } // about 20 times a second, for watched ids only
phone → ping   PC → pong                  // every 15 s; the PC drops sessions idle for 45 s
```

**Phones send only control ids.** The PC looks up what a control does in its own library, so a phone can trigger configured controls but never arbitrary keystrokes or Voicemeeter parameters. If a press carries a stale `libraryVersion`, the PC refuses it and sends the current library. The PC clamps fader values to the gain range and ignores `setValue` for controls that aren't faders.

**Live values.** `controlState.values` maps each Voicemeeter control's id to its values by key. A `vmGain` control has `gain` plus a key per button it has (`mute`, `solo`, `mono`, `A1`, …), and a `vmMute` control has `mute`. Later messages carry only the keys that changed. The phone draws a channel strip's buttons from the keys it has received, so it needs no knowledge of editions. When the PC saves a library that redefines a control, the phone drops that control's values, and the PC then reports all of them again. A press with a `param` is accepted only for a channel strip, and only for a button its edition has. When `available` is false (Voicemeeter isn't running) the phone disables those widgets. The PC polls Voicemeeter every 20 ms, so changes made in the Voicemeeter window reach the phone too. While a finger is on a fader, and for 600 ms after, the phone ignores incoming values for it so its own echo doesn't make the knob jump; it sends at most one `setValue` per 40 ms while dragging.

**Meters.** A phone watches only the meters on the page it shows, and none while editing. The PC reads levels only while some phone watches them. Each level array has one entry per channel of the strip or bus (2 for hardware strips, 8 for virtual strips and buses), in dB with a floor of −60. Input strips report post-mute levels.

## Security notes

- **Protocol version 2** added the library, arrangements and Voicemeeter. A phone refuses a PC whose `serverHello` carries another version and tells the user to update. The pairing QR code is unchanged (`v=1`).
- **The pairing proof is not a PAKE.** The PC proves knowledge of the code first, so anyone on the LAN who connects while a window is open gets one HMAC they could attack offline. With an 80-bit code this is impractical, and the window is short-lived and single-use.
- **Revoking a phone** is done in the PC's Devices list. This deletes its secret and drops its session. "Forget this PC" on the phone only clears the phone's copy.
- **Elevated windows.** Windows blocks synthetic input to elevated (administrator) windows unless the core itself runs elevated, because of UIPI. Hotkeys aimed at such windows silently do nothing.
