# Relay Deck

[![CI](https://github.com/nathanAjacobs/relay-deck/actions/workflows/ci.yml/badge.svg)](https://github.com/nathanAjacobs/relay-deck/actions/workflows/ci.yml)

A Stream Deck–style controller for Windows. Create controls on your PC, then place and arrange them on your phone like home-screen widgets.

**Controls** are made in the desktop app:
- **Button:** presses a hotkey, meaning modifiers (Ctrl, Alt, Shift, Win) plus one key. Media and volume keys are included.
- **Program launcher:** runs a program on the PC with the arguments you give it, optionally in a chosen folder. It also opens documents, shortcuts and URLs.
- **Macro:** runs several steps in order with one tap: hotkeys, program launches, window switches, waits, OBS scene, record, stream, mute and show/hide steps, and Voicemeeter mutes. Mute, record and show/hide steps can turn something on, off, or over. The tile shows a spinner while steps after a wait are still running.
- **Window switcher:** brings a window to the front, restoring it if minimized. Pick an open window, or match one by its program and part of its title. Tapping again while it is in front moves on to the next matching window.
- **Voicemeeter channel strip:** a gain fader for an input strip or output bus, with mute, solo, mono and routing buttons (A1–A5, B1–B3 as your edition has them) and an optional level meter.
- **Voicemeeter mute:** toggles a strip's or bus's mute.
- **Voicemeeter level meter:** shows a strip's or bus's level.
- **OBS scene:** switches OBS to a scene, and lights up while it is on program.
- **OBS record / OBS stream:** starts or stops recording or streaming, and lights up while it runs.
- **OBS mute:** toggles an OBS audio source's mute.
- **OBS show/hide source:** shows or hides a source or group in one scene, and lights up while it is shown.

Voicemeeter controls stay in sync both ways: moving a slider in the Voicemeeter window moves it on the phone. They need Voicemeeter (Standard, Banana or Potato) running on the PC.

OBS controls need OBS Studio 28 or later with its WebSocket server on (**Tools → WebSocket Server Settings**). Turn on **Connect to OBS** on the desktop app's **OBS** page and enter the port and password from OBS's **Show Connect Info**. The password is stored encrypted for your Windows account.

**Widgets** are placed on the phone. Long-press an empty spot or tap the pencil to edit. Then drag widgets on a snap grid, resize them from the corner, add pages, and pick controls from **Add widget**. **New folder** adds a folder: tap a widget to move it into one, and tap the folder to open, rename or recolor it. Folders can hold folders. On the deck, tapping a folder opens its pages, and the back button (or the back gesture) returns. Each phone has its own arrangement, and the PC stores it.

## Layout of this repository

| Path | What it is |
|---|---|
| `core/` | Rust workspace. It builds `relay-deck-core.exe`, the background service that owns the controls and arrangements, pairing, the TLS server, hotkey injection, program launches and the Voicemeeter and OBS links. |
| `apps/desktop/` | Flutter Windows app: the control editor and device management. It talks to the core over a named pipe. |
| `apps/mobile/` | Flutter Android/iOS app: pairs with the PC, and places and runs the widgets. |
| `packages/relay_protocol/` | Dart package shared by both apps: models, framing, crypto, and the phone-side client. |
| `protocol/fixtures/` | Golden JSON and crypto vectors. Both the Rust and the Dart tests check against them. |
| `docs/protocol.md` | IPC and network protocol, pairing and security model. |

## Requirements

- Windows 10 or 11
- Rust (stable)
- Flutter 3.50+ with the Windows desktop toolchain (Visual Studio C++ workload)
- For the phone app: the Android SDK. iOS builds need a Mac.

## Build and run

1. Build the core. The desktop build copies it next to the GUI.

   ```powershell
   cd core; cargo build --release
   ```

2. Run the desktop app. It starts the core if it isn't running.

   ```powershell
   cd apps/desktop; flutter run -d windows
   ```

3. Run the phone app on a device on the same Wi-Fi network.

   ```powershell
   cd apps/mobile; flutter run
   ```

4. Pair the phone. On the PC, go to **Devices → Pair a phone**. On the phone, choose **Scan QR code**, or **Enter code** and type the code the PC shows.

5. Add controls on the PC under **Controls** and **Save** (Ctrl+S). On the phone, long-press an empty spot, tap **Add widget**, and place them.

**About the core process:**
- It shows a tray icon. **Quit Relay Deck** stops it and closes the desktop app.
- `relay-deck-core --no-tray` runs it in a console instead.
- Its data is in `%APPDATA%\RelayDeck`. Set `RELAYDECK_DATA_DIR` to use another folder.
- Its logs are in `%LOCALAPPDATA%\RelayDeck\logs`.
- Windows Firewall may ask to allow it on private networks the first time it runs. Allow it, or phones can't connect.

## Build script

`scripts\build.ps1` builds the core, the desktop app (with the core next to it) and the Android APK, and prints where each one ended up.

```powershell
.\scripts\build.ps1                      # everything, release
.\scripts\build.ps1 desktop -Mode debug  # the core and the desktop app, debug
.\scripts\build.ps1 mobile -Install      # the APK, installed on the connected phone
```

- Targets are `all` (the default), `core`, `desktop` and `mobile`. Several can be given, separated by commas.
- Building the core or the desktop app stops a running Relay Deck first, because it locks the files being replaced.

## Windows installer

Builds `dist\RelayDeck-Setup-<version>.exe` (version from `apps/desktop/pubspec.yaml`). Needs [Inno Setup 6](https://jrsoftware.org/isinfo.php) (`winget install JRSoftware.InnoSetup`).

```powershell
.\installer\windows\build.ps1
```

- It builds the core and the desktop app in release mode. `-SkipBuild` reuses the existing builds and `-Version 1.2.0` overrides the version.
- The installer bundles the Visual C++ runtime, so the target PC needs nothing else.
- It installs for the current user by default, with no admin prompt. Choosing all users installs to Program Files and adds a private-network firewall rule for the core.
- An option, on by default, starts the core at sign-in.
- Uninstalling keeps `%APPDATA%\RelayDeck`, so paired phones survive a reinstall.

## Tests

```powershell
cd core; cargo test --workspace; cargo clippy --workspace --all-targets -- -D warnings
```

```powershell
cd packages/relay_protocol; dart test
```

```powershell
cd apps/desktop; flutter test
```

```powershell
cd apps/mobile; flutter test
```

**End-to-end against the real core on this PC.** This tool acts as a phone: it pairs, syncs the library and its arrangement, saves an arrangement, and presses a harmless F24 button. Then it unpairs and restores the library.

```powershell
cd apps/desktop; dart run tool/phone_e2e.dart
```

## Known limitations

- Voicemeeter controls cover gain, mute, solo, mono, routing and level meters. They don't cover EQ, effects or other strip settings. Strips and buses beyond index 7 can't be targeted.
- Voicemeeter must be installed with its standard installer, because the core finds `VoicemeeterRemote64.dll` through its uninstall registry entry.
- OBS controls cover scenes, recording, streaming, audio mutes and showing or hiding top-level sources and groups. They don't reach sources inside groups, and don't cover studio mode transitions, replay buffer or virtual camera.
- Hotkeys can't reach elevated (administrator) windows unless the core runs elevated.
- The phone app pairs with one PC at a time.
- The core starts at sign-in only when installed with the installer's startup option.
