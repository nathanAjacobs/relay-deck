# Relay Deck protocols

Relay Deck has three parts:

- **Core** (`relay-deck-core.exe`, Rust): runs as the logged-in Windows user. It owns the control library, each phone's arrangement, the paired phones, the TLS server, hotkey injection, program launches and the links to Voicemeeter and OBS.
- **Desktop GUI** (Flutter): edits the control library. It talks to the core over a local named pipe.
- **Mobile app** (Flutter): places the library's controls as widgets on its own pages, and asks the core to press buttons and move faders, over TLS on the local network.

```
 Flutter desktop ──named pipe (IPC)──▶ relay-deck-core ◀──TLS 1.3 (LAN)── Flutter mobile
                                       │  SendInput   │  VoicemeeterRemote64.dll   │  obs-websocket 5
                                       ▼              ▼                            ▼
                                    Windows       Voicemeeter                  OBS Studio
```

## Controls and widgets

The deck is split in two, like widgets on an Android home screen:

- **The library** belongs to the PC. The desktop app adds, edits and orders its controls. Each control has an id, a label, a color and a kind:

  | Kind | What it does | Value |
  |---|---|---|
  | `button` | runs its `action` on the PC: `hotkey` presses `modifiers` + `key`; `launch` starts `program` (a path, a name on `PATH`, a document, a shortcut or a URL) with `arguments` passed as typed, in `workingDir` or else the program's own folder; `focus` brings to the front, restoring it if minimized, a window whose process is `program` (an executable name, `.exe` optional, or a full path) and whose title contains `title`, both ignoring case, an empty one matching any; pressed while a match is already in front, it brings the next match forward, so repeated presses cycle through them | none |
  | `vmGain` | a channel strip: the gain fader with the strip's or bus's buttons; `meter: true` draws its level beside it | `gain` in dB (−60 to +12), and each button 0 or 1 |
  | `vmMute` | toggles a strip's or bus's mute | `mute`: 0 or 1 |
  | `vmMeter` | shows a strip's or bus's level, read-only | none |
  | `obsScene` | switches OBS's program scene to `scene` | `active`: 1 while it is the program scene |
  | `obsRecord` | starts or stops recording | `active`: 1 while recording |
  | `obsStream` | starts or stops streaming | `active`: 1 while live |
  | `obsMute` | toggles the mute of the OBS audio source `input` | `mute`: 0 or 1 |
  | `obsVisibility` | shows or hides `source`, a source or group at the top level of `scene` | `visible`: 0 or 1 |
  | `macro` | runs its `steps` (1–50) in order, each after the one before has finished, stopping at the first that fails (see below) | `running`: 1 while its steps after a wait run |

  A macro step is one of:

  | Step | What it does |
  |---|---|
  | `action` | runs `action`, as a `button` would: `hotkey`, `launch` or `focus` |
  | `delay` | waits `ms` milliseconds (0–60000) |
  | `obsScene` | switches OBS's program scene to `scene` |
  | `obsRecord`, `obsStream` | starts (`mode: "on"`), stops (`"off"`) or toggles (`"toggle"`) recording or streaming |
  | `obsMute` | mutes (`on`), unmutes (`off`) or toggles the OBS audio source `input` |
  | `obsVisibility` | shows (`on`), hides (`off`) or toggles `source` in `scene` |
  | `vmMute` | mutes (`on`), unmutes (`off`) or toggles the Voicemeeter `target` |

  Turning on what is already on, or off what is already off, does nothing; starting a recording that already runs is not an error. When a phone presses a macro, the core runs the steps before its first `delay` at once and answers the press with the first one's error, as `step N failed: …`. It runs the rest in the background, reporting `running: 1` until they end; their errors are only logged. Pressing a macro that is still running fails. A macro cannot contain another, so it always ends.

  Voicemeeter targets are `{ "kind": "strip" | "bus", "index": 0–7 }`. OBS scenes and sources are named as OBS names them (1–256 characters).

  A channel strip's buttons depend on its target and on the running edition. The PC works them out (`strip_params` in `relay-voicemeeter`):

  | Target | Buttons |
  |---|---|
  | hardware input strip | `A1`…, `B1`…, `mono`, `solo`, `mute` |
  | virtual input strip | `A1`…, `B1`…, `solo`, `mute` |
  | bus | `mono`, `mute` |

  There is one routing button per bus: A1/B1 on Standard, A1–A3/B1–B2 on Banana, and A1–A5/B1–B3 on Potato. A parameter Voicemeeter refuses to read is left out.

- **An arrangement** belongs to one phone, and the PC stores it so it survives reinstalls. It is a snap grid of `cols × rows` cells (2–8 × 2–12, 4 × 6 by default) and up to 10 pages. Each widget places one control (`controlId`) or one folder (`folderId`), never both, at `col`, `row` with a `width` and `height` in cells. Widgets on a page can't overlap or leave the grid, and the same control may be placed more than once. A new phone gets the template arrangement; deleting a control on the PC removes its widgets from every arrangement, folders included.

  `folders` (left out when empty) lists up to 50 folders, each `{ id, name, color, pages }`: a name of up to 64 characters, a `#RRGGBB` color, and 1 to 10 pages on the same grid, holding widgets as the deck's pages do. Each folder is opened by exactly one widget, on the deck's pages or in another folder, and every folder must be reachable from the deck, so folders nest as a tree. Widget ids are unique across the deck and all folders. On the phone, tapping a folder shows its pages; the back button, the corner back button when the top bar is hidden, and the system back gesture return to the page it was opened from. Removing a folder's widget removes the folder and everything in it from the phone.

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
| `testMacro` | `{ steps }` | `null` once every step has run, or the first failure as `step N failed: …`. The core runs the steps on this PC. |
| `listWindows` | none | `{ windows: [{title, path}] }`: the windows Alt+Tab shows, front first, for picking a `focus` button's window. `path` is the executable's, empty if Windows would not say. |
| `startPairing` | none | `{ code, qrPayload, expiresAt }` |
| `cancelPairing` | none | `null` |
| `removeDevice` | `{ deviceId }` | `null`. The device's live session is dropped. |
| `renameServer` | `{ name }` | `null` |
| `setObsSettings` | `{ enabled, host, port, password? }` | `null`. The core saves the settings and reconnects; the outcome follows as `obsChanged`. An absent `password` keeps the saved one, and `""` clears it. |

Events: `libraryChanged {library}`, `devicesChanged {devices}`, `pairingCompleted {deviceId,name}`, `pairingClosed`, `serverChanged {…server}`, `audioChanged {…audio}`, `obsChanged {…obs}`.

`getState` also carries `obs`: `{ state, enabled, host, port, hasPassword, error?, scenes[], inputs[], sceneSources }`.
- `state` is `disabled`, `disconnected` (OBS isn't running, or its WebSocket server is off), `authFailed` or `connected`. `error` says why the last attempt failed.
- `scenes` are scene names, top first as OBS lists them, and `inputs` are the names of sources that have audio. `sceneSources` maps each scene to its top-level items, top first, as `{ name, group }`. Sources inside groups aren't listed. All are empty unless connected.
- The password never leaves the core. It is stored DPAPI-protected (current user) in `settings.json`.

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
PC    → controlState { available, obsAvailable, values } // right after hello, then whenever a value changes
phone → saveArrangement { arrangement }
PC    → saveArrangementResult { ok, error? } // on success, followed by the stored `arrangement`
phone → press { controlId, libraryVersion, param? } // buttons, toggles, OBS controls, and a channel strip's buttons (`param`)
PC    → pressResult { controlId, ok, error? }
phone → setValue { controlId, value }    // faders, in dB
phone → watchMeters { controlIds[] }     // at most 64; replaces the previous set
PC    → meters { levels: { controlId: [dB, …] } } // about 20 times a second, for watched ids only
phone → ping   PC → pong                  // every 15 s; the PC drops sessions idle for 45 s
```

**Phones send only control ids.** The PC looks up what a control does in its own library, so a phone can trigger configured controls but never arbitrary keystrokes or Voicemeeter parameters. If a press carries a stale `libraryVersion`, the PC refuses it and sends the current library. The PC clamps fader values to the gain range and ignores `setValue` for controls that aren't faders.

**Live values.** `controlState.values` maps each Voicemeeter control's id to its values by key. A `vmGain` control has `gain` plus a key per button it has (`mute`, `solo`, `mono`, `A1`, …), and a `vmMute` control has `mute`. Later messages carry only the keys that changed. The phone draws a channel strip's buttons from the keys it has received, so it needs no knowledge of editions. When the PC saves a library that redefines a control, the phone drops that control's values, and the PC then reports all of them again. A press with a `param` is accepted only for a channel strip, and only for a button its edition has. When `available` is false (Voicemeeter isn't running) the phone disables those widgets. OBS controls have `active` or `mute`, and `obsAvailable` likewise disables them while the core isn't connected to OBS. A macro has `running`, and is never disabled, since its steps may need neither. An `obsMute` for a source OBS doesn't have, or one without audio, has no value, and neither has an `obsVisibility` whose scene has no such top-level item. Visibility belongs to a source's item in one scene, so the same source in two scenes is two independent toggles. If a scene holds the source twice, the control follows the topmost. The PC polls Voicemeeter every 20 ms, so changes made in the Voicemeeter window reach the phone too. While a finger is on a fader, and for 600 ms after, the phone ignores incoming values for it so its own echo doesn't make the knob jump; it sends at most one `setValue` per 40 ms while dragging.

**OBS.** The core connects to obs-websocket 5 (built into OBS 28 and later; default port 4455), authenticating with the saved password, and subscribes to scene, input, output and scene item events. It retries every 3 seconds while OBS is unreachable, and every 30 after a refused password or right away when the settings change. Presses wait up to 3 seconds for OBS's answer, and OBS's refusal comes back as the `pressResult` error. OBS control is off until turned on in the desktop app.

**Meters.** A phone watches only the meters on the page it shows, and none while editing. The PC reads levels only while some phone watches them. Each level array has one entry per channel of the strip or bus (2 for hardware strips, 8 for virtual strips and buses), in dB with a floor of −60. Input strips report post-mute levels.

## Security notes

- **Protocol version 7** added folders to arrangements and `folderId` widgets. **Version 6** added the `macro` control and the `testMacro` request. **Version 5** added the `focus` button action. **Version 4** added the `launch` button action. **Version 3** added OBS controls and `controlState.obsAvailable`. **Version 2** added the library, arrangements and Voicemeeter. A phone refuses a PC whose `serverHello` carries another version and tells the user to update. The pairing QR code is unchanged (`v=1`).
- **The pairing proof is not a PAKE.** The PC proves knowledge of the code first, so anyone on the LAN who connects while a window is open gets one HMAC they could attack offline. With an 80-bit code this is impractical, and the window is short-lived and single-use.
- **Revoking a phone** is done in the PC's Devices list. This deletes its secret and drops its session. "Forget this PC" on the phone only clears the phone's copy.
- **Elevated windows.** Windows blocks synthetic input to elevated (administrator) windows unless the core itself runs elevated, because of UIPI. Hotkeys aimed at such windows silently do nothing.
- **Program launches.** A launch button runs whatever program the PC's owner set in the library, as the logged-in user. A phone can only press it; it cannot choose the program or its arguments. A program that asks for administrator rights shows the UAC prompt on the PC. The same holds for a macro's steps.
