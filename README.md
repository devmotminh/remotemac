<div align="center">

# RemoteMac

**One window for all your Windows servers on a Mac.**

A native macOS RDP client with a connection tree, one tab per session, and keyboard input that just works, including Vietnamese Telex and other input methods.

[Website](https://devmotminh.github.io/remotemac/) · [Build from source](#build-from-source) · [Architecture](docs/architecture.md) · [MIT License](LICENSE)

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000?logo=apple&logoColor=white)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-0a6cff)
![Swift](https://img.shields.io/badge/Swift-AppKit%20%2B%20Metal-F05138?logo=swift&logoColor=white)
![FreeRDP 3](https://img.shields.io/badge/FreeRDP-3.x-1f9d3a)
![License: MIT](https://img.shields.io/badge/license-MIT-blue)

<img src="docs/assets/screenshot-main.png" alt="RemoteMac main window: a sidebar tree of Prod and Test folders, session tabs tagged PROD and TEST, and a Windows desktop with Notepad showing Vietnamese text" width="920">

</div>

## Why

If you look after many Windows machines from a Mac, you end up with a pile of separate remote-desktop windows and keep hunting for the right one. RemoteMac keeps them in one window: folders on the left, open sessions as tabs, and ⌘1–9 or ⌘K to jump between them. Mac keyboard habits carry over, and text typed through a macOS input method arrives on Windows exactly as composed.

## Features

**Organize**
- Sidebar folder tree. Folders pass settings down (user name, domain, port, input mode, clipboard, audio, dynamic resolution, UDP), and each connection can override them.
- One tab per RDP session, with PROD/TEST environment tags and live status: connected, reconnecting, disconnected, error.
- Quick switcher (⌘K), ⌘1–9, ⌃Tab and ⌃⇧Tab.
- Mac targets live in the same tree and open in Apple Screen Sharing (`vnc://user@host`, never with a password).

**Type like on a Mac**
- Hybrid input: shortcuts and special keys go as scancodes, while text from an input method goes as Unicode. Marked-text updates are synced, so macOS Telex corrections ("tieengs" → "tiếng") land correctly, and ⌘C, ⌘V and ⌘Z keep working without switching modes.
- Key map: left ⌘ → Ctrl, right ⌘ → Win, ⌥ → Alt, ⌃ → Ctrl, ⌘⇧Z → Ctrl+Y. ⌘Q (with confirmation), ⌘H, ⌘M, ⌘⇧W, ⌘K, ⌘1–9 and ⌃⌘F stay on the Mac.

**Fast and quiet**
- FreeRDP 3 compiled in statically, frames shown with Metal, H.264/AVC444 decoded by VideoToolbox.
- Dynamic resolution that stays sharp on Retina displays.
- Hidden tabs stop receiving graphics (Suppress Output) and mute their audio.
- Dropped connections reconnect automatically with backoff (1, 2, 4 … 30 s, up to 10 attempts).

**Clipboard and audio**
- Text, images and files both ways. Only the focused session syncs the clipboard.
- Remote audio playback.

**Your data**
- Passwords live in the macOS Keychain. Server certificates use trust on first use.
- Import mRemoteNG `confCons.xml` (with passwords; modern AES-GCM and legacy files) and `.rdp` files.
- Export to an encrypted `.remotemac` file (AES-256-GCM, PBKDF2-SHA256 with 600k iterations) that imports back unchanged.

## Requirements

- macOS 14 Sonoma or later on Apple Silicon.
- To build: Xcode 16 or the matching Command Line Tools, plus Homebrew `cmake`, `ninja` and `pkg-config`.

There is no prebuilt download yet; build the app from source.

## Build from source

```bash
git clone https://github.com/devmotminh/remotemac.git
cd remotemac
brew install cmake ninja pkg-config
scripts/build-freerdp.sh   # once: builds OpenSSL 3.5 and FreeRDP 3.34 as static libraries into third_party/
swift test                 # unit tests; nothing connects to a remote host
scripts/build-app.sh       # produces out/RemoteMac.app
open out/RemoteMac.app
```

`build-app.sh` signs with your first Apple Development identity, or `CODESIGN_IDENTITY` when set, and falls back to ad-hoc signing. Sign with a team identity if you can: macOS ties saved Keychain passwords to the signing team, so an ad-hoc build asks for each password again after every rebuild. A free Apple ID added in Xcode → Settings → Accounts gives you a Personal Team. See [docs/architecture.md](docs/architecture.md#build) for details.

## Project layout

| Module | What it does |
|---|---|
| `InputEngine` | Mac → Windows key mapping and the scancode/Unicode decision. Pure Swift. |
| `ConnectionKit` | Connection tree, inheritance, Keychain, import and encrypted export. |
| `CFreeRDP` | Thin C bridge to FreeRDP callbacks. |
| `RDPSession` | One FreeRDP client per session: graphics, input, clipboard, audio, reconnect. |
| `RemoteMac` | The AppKit app: window, sidebar, tabs, Metal view, settings. |
| `RemoteMacE2E` | End-to-end harness against a real Windows host ([docs/e2e-testing.md](docs/e2e-testing.md)). |

`InputEngine` and `ConnectionKit` never import AppKit or FreeRDP, so their tests run fast. [docs/architecture.md](docs/architecture.md) documents the API seams.

## Contributing

Issues and pull requests are welcome. Before opening a PR:

```bash
swift build && swift test
"$(swift build --show-bin-path)/RemoteMacE2E" selftest
```

`scripts/ci-local.sh` runs the full local gate on a clean checkout: build, tests, harness self-test, app bundle and signature checks. Never commit real connection files, `.rdp` files or hostnames; `.gitignore` already excludes the usual ones.

Not in scope for now: SSH or embedded VNC tabs, split or grid view, Windows or Linux builds.

## License

RemoteMac is released under the [MIT License](LICENSE). Built apps statically link FreeRDP and OpenSSL, both under the Apache License 2.0; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

RemoteMac is not affiliated with Microsoft or Apple.
