<div align="center">

<img src="Sources/WinInMac/Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="112" height="112" alt="WinInMac Icon" />

# WinInMac

**Native macOS Windows Desktop, Coherence-Style RemoteApp & AI-Ready CLI Client for Apple Silicon**

*Turn any remote Windows machine or cloud server into native macOS app windows — 120Hz Metal rendering, Parallels-grade ergonomics, and a built-in CLI for your AI Agents, with zero local VM overhead.*

[![Release](https://img.shields.io/github/v/release/PaddyDu/WinInMac?label=Release&color=0A84FF)](https://github.com/PaddyDu/WinInMac/releases/latest)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)
[![Platform: Apple Silicon](https://img.shields.io/badge/Platform-Apple%20Silicon%20(arm64)-black.svg)](#requirements)
[![macOS 14.0+](https://img.shields.io/badge/macOS-14.0%20Sonoma%2B-0A84FF.svg)](#requirements)
[![Built with Swift + Metal + FreeRDP 3](https://img.shields.io/badge/Engine-SwiftUI%20%2B%20Metal%20%2B%20FreeRDP%203-2E8B57.svg)](#architecture)
[![LINUX DO](https://img.shields.io/badge/Community-LINUX%20DO-1D2535.svg)](https://linux.do/t/topic/3307451)

**English** | [简体中文](README.zh-CN.md)

[Download](#download--quick-start) · [Why WinInMac](#why-wininmac) · [AI Agent CLI](#ai-agent-ready-wininmac-cli--local-ipc) · [Features](#highlights) · [Scope & Boundaries](#scope--boundaries) · [Shortcuts](#shortcuts--gestures) · [Build](#build-from-source)

</div>

---

## Why WinInMac?

Most Mac users either run heavy local VMs that drain battery and RAM, or settle for bare RDP viewers where Windows apps stay trapped in one window, `⌘C`/`⌘V` feels foreign, and AI coding agents have no clean way to inspect or operate remote Windows hosts. **WinInMac** bridges the gap:

| Capability | WinInMac | Typical RDP Clients | Local VM (Parallels / VMware) |
|---|---|---|---|
| **Local CPU / RAM / Disk** | ~100 MB client only | Lightweight | 16–64 GB disk + 4–16 GB RAM |
| **Coherence RemoteApp Windows (`MS-RDPERP`)** | Borderless native `NSWindow`s per app | Full desktop only or clunky rails | Yes (local VM only) |
| **macOS Dock Residency & App Icons** | Auto-extracted 512×512 Dock bundles (`~/Applications/WinInMac Apps/`) | No | Yes |
| **120Hz Metal + Dynamic Retina Scaling** | Native `CAMetalLayer` + `MS-RDPEDISP` resize + HiDPI `NSCursor` | Often 30/60 FPS or blurry scaling | Yes |
| **Mac Input Ergonomics** | `⌘`/`⌥` translation, `⌘⇧N` launcher, pinch-to-zoom, Finder drag-and-drop | Basic pass-through | Yes |
| **AI Agent Automation (`wininmac` CLI)** | Built-in CLI + key/cert SSH + headless screenshot & GUI input | No | Manual scripting only |
| **License & Dependencies** | **Apache-2.0**, self-contained `.app` (zero Homebrew runtime deps) | Proprietary / varied | Paid subscription |

---

## Download & Quick Start

1. Download **`WinInMac-arm64.dmg`** from [GitHub Releases](https://github.com/PaddyDu/WinInMac/releases/latest) (Apple Silicon `arm64`, macOS 14.0 Sonoma or later).
2. Drag **WinInMac.app** into **Applications**.
3. If macOS Gatekeeper warns on first launch (open-source builds use local ad-hoc signing rather than Apple notarization), run:
   ```bash
   xattr -cr /Applications/WinInMac.app
   ```
4. Already on `v0.1.4+`? Click the `new` badge next to the **WinInMac** title or choose **WinInMac → 检查更新…** to update directly inside the app.

---

## AI Agent Ready (`wininmac` CLI + Local IPC)

Manage remote Windows servers or desktops straight from **Claude Code**, **Codex**, **Cursor**, or terminal scripts — **without hijacking your interactive desktop session**.

### Guided 3-Step Setup in the Menu Bar

Open **AI → AI 接入设置…** (or click the **AI 接入** button in the Control Center toolbar):

1. **Install `wininmac` CLI**: Creates `~/.local/bin/wininmac` pointing to the signed app bundle (reusing saved profiles and macOS Keychain credentials) and optionally configures `~/.zshrc`.
2. **Enable Passwordless SSH on Windows (Recommended)**: Generates a dedicated Ed25519 key (`~/.ssh/wininmac_ed25519`), lets you pick any host & custom SSH port (default `22`), copies a hardened Windows PowerShell setup script (using language-neutral Well-Known SIDs and `sshd.exe -t` validation), and runs a one-click **SSH connectivity test** right inside the sheet.
3. **Copy Ready-to-Paste AI Prompt**: Copies a customized system prompt containing your configured hosts and strict safety guardrails directly to your clipboard.

### What Your AI Agent Can Do

```bash
# Discover configured hosts & inspect live GUI sessions
wininmac ls --json
wininmac status --json

# Run PowerShell / pwsh / cmd via key/cert SSH (UTF-16LE -EncodedCommand + UTF-8, never disrupts your RDP desktop)
wininmac exec "Office-PC" "Get-Service | Where-Object Status -eq Running | Select-Object -First 10 Name,Status | ConvertTo-Json" --json
wininmac exec "Office-PC" --file ./deploy.ps1 --cwd "C:\Apps\MyService" --timeout 60

# When SSH isn't open (3389 only) or GUI automation is needed: headless RDP RAIL, framebuffer screenshots & input
wininmac screenshot "Office-PC" --out /tmp/win.png --max-width 1280 --json
wininmac input "Office-PC" click 420 310 --headless --screenshot-after --out /tmp/after.png
wininmac input "Office-PC" type "你好 WinInMac" --headless
```

### AI Security Guardrails by Default

- **Key/Certificate-Only SSH**: Hardcodes `PasswordAuthentication=no`, `KbdInteractiveAuthentication=no`, `PreferredAuthentications=publickey`, plus per-host configurable SSH port, private key, and OpenSSH certificate (`*-cert.pub`). Disables `ControlMaster` multiplexing so stale `~/.ssh/config` socket directories never break automation.
- **No Plaintext Password Flags**: Rejects `--password` on argv (`WININMAC_PASSWORD`, `--password-env`, `--password-stdin`, or macOS Keychain only).
- **Zero Session Hijacking**: Refuses to kick out an active desktop session unless `--allow-hijack` is explicitly supplied; Local IPC (`~/Library/Caches/WinInMac/ipc.sock`) enforces `0700`/`0600` symlink-safe permissions and mutual UID verification.
- **Destructive Command Interception & Redacted Audit**: Blocks reboot/shutdown, firewall/SSH/RDP disabling, disk formatting, and recursive system deletes by default (exit code `4`, requires `--yes`), and logs sanitized actions to `~/Library/Application Support/WinInMac/cli-audit.jsonl` (`0600`).

See the full reference in [AI & CLI Guide](docs/AI-CLI-Guide.md).

---

## Highlights

### Coherence-Style RemoteApp Windows & macOS Dock Integration (`MS-RDPERP`)
- **Native Borderless Windows**: Launches individual Windows apps (`notepad.exe`, `explorer.exe`, `cmd.exe`, `powershell.exe`, `||alias`, or custom executables) as borderless macOS `NSWindow` instances sharing a single Metal framebuffer with dirty-rect-intersecting redraws.
- **macOS Dock Residency**: Automatically generates lightweight Dock proxy bundles in `~/Applications/WinInMac Apps/` via a zero-Homebrew-dependency helper (`WinInMacAppProxy`), extracting Windows icons (`WindowIcon`, `WindowCachedIcon`, `ClientGetAppIdRequest`) into 512×512 macOS-grid icons. Supports click-to-focus, `⌘Tab` switching, right-click window lists, **Keep in Dock**, and cold-launching directly from pinned Dock icons.
- **Quiet Menu Bar Control (`NSStatusItem`)**: Lists live Windows windows, recently used apps, quick Clipboard / Shortcut toggles, and 1-click switching back to Full Desktop without intrusive floating bars.
- **Spotlight-Style Quick Launcher (`⌘⇧N`)**: Remembers recently launched apps with `⌘1`–`⌘6` instant launch shortcuts and an auto-focused `Win+R` command bar (`cmd`, `calc`, `notepad`, `powershell`, `explorer`, etc.).

### Smooth 120Hz Metal Rendering & Native Windows Cursors
- **Retina & Dynamic Resolution (`MS-RDPEDISP`)**: Renders BGRA32 textures in Metal (`preferredFramesPerSecond = 120`, non-transactional `CAMetalLayer`), automatically adapts remote resolution after window resize stops, remembers non-full-screen window frames per profile, and falls back to crisp aspect-ratio scaling with an explicit status indicator when dynamic resize is unsupported.
- **Native Windows Cursor Sync**: Hooks FreeRDP `rdpPointer` (`LARGE_POINTER_FLAG_96x96 | 384x384`) and converts BGRA32 cursor bitmaps to premultiplied-alpha Retina `NSCursor` instances (I-beam, resize arrows, hand, hidden cursor) without `NSCursor.hide()` state leaks.
- **Non-Blocking Input Dispatch**: Sends keyboard, wheel, and pointer events through a dedicated `.userInteractive` queue (`InputDispatcher`) with high-frequency mouse-move coalescing so network backpressure never stalls the UI thread.

### Parallels-Grade Mac Input Ergonomics
- **Comprehensive Mac-to-Windows Shortcut Mapping**: Maps everyday macOS `⌘` and `⌥` muscle memory to Windows equivalents (toggleable per connection) while passing macOS system shortcuts cleanly to macOS.
- **Trackpad & Multi-Button Mouse**: Smooth high-precision trackpad scrolling, **pinch-to-zoom** (`magnify` → `Ctrl+Wheel`), extended mouse **Back / Forward** side buttons, **Caps Lock synchronization** on window focus, and automatic modifier/key release on blur, sleep, or disconnect.

### Audio, Shared Folders, Self-Healing Clipboard & Finder Drag-and-Drop
- **Windows Audio Playback**: Streams Windows audio natively to macOS CoreAudio via `rdpsnd` (`sys:mac`, toggleable per connection).
- **Shared Mac Folders (`rdpdr`)**: Optionally share **Downloads**, **Desktop**, or any custom Mac folder directly into Windows Explorer as a mapped drive.
- **Bidirectional Clipboard with Stall Recovery (Text, Images & Files)**: UTF-16LE plain text with `\n` ↔ `\r\n` conversion, `PNG` / `CF_DIB` images (up to 32 MB), and file/folder copy-paste (`FileGroupDescriptorW` / `FILECONTENTS`, up to 512 MB), toggleable per connection. Includes `ClipboardChannelMonitor` to detect stalled `cliprdr` handshakes/transfers, attempt protocol-level soft reinitialization, surface a non-blocking recovery banner when needed, and coordinate macOS pasteboard ownership across multiple open sessions.
- **Finder Drag & Drop**: Drag files from Finder directly onto a Desktop or RemoteApp window to stage, focus, and paste them into Windows.

### Immersive Full Screen, Mode Switching & Honest Session Recovery
- **Immersive Full Screen & Compact Toolbar**: Native full-screen mode automatically hides the macOS menu bar, Dock, and window toolbar (`autoHideMenuBar`, `autoHideDock`, `autoHideToolbar`). In windowed mode, the compact toolbar provides one-click switching between **Full Desktop** and **RemoteApp**, special-key actions (`Ctrl+Alt+Del`, `Win`, `Alt+Tab`, `Alt+F4`, `PrintScreen`), and fit-to-window resolution.
- **Honest Reconnect & Stale-Session Isolation**: Closing a window disconnects without logging off Windows. Handles sleep/wake and transient network drops with bounded exponential backoff, clearly distinguishing **restored original session** from **remote logoff/restart**. Detects `DISCONNECTED_BY_OTHER_CONNECTION` to stop automatic reconnects and clear stale cookies immediately so multiple profiles targeting the same host never ping-pong the session.

### Security & Privacy by Design
- Requires **NLA + TLS** (legacy RDP security is disabled).
- Strict **TOFU SHA-256** certificate verification with explicit mismatch alerts — never silently bypassed.
- Passwords default to **never saved**; opt-in storage uses the macOS Keychain (`KeychainStore`) and can be purged upon profile deletion.
- Zero telemetry, no mandatory account sign-in, and zero logging of passwords, credentials, or clipboard plaintext.

---

## Scope & Boundaries

WinInMac is built specifically for **Apple Silicon Macs connecting directly over LAN or VPN to Windows 10/11 Pro and Windows Server** with low overhead, Coherence-style RemoteApp windows, Mac input ergonomics, and AI CLI automation.

If your workflow depends on **RD Gateway, Azure Virtual Desktop / Windows 365 / Dev Box feeds, multi-monitor spanning, or USB / printer / microphone redirection**, Microsoft's official Windows App currently offers broader coverage for those enterprise scenarios.

---

## Shortcuts & Gestures

When **Mac Shortcut Mapping** is enabled for a connection:

| Category | macOS Input | Windows Action | Notes |
|---|---|---|---|
| **macOS Pass-Through** | `⌘Tab`, `⌘Q`, `⌘H`, `⌘M`, `⌘Space`, `⌘W`, `⌘,`, `⌘\``, `⌃⌘F`, `⌘⇧N` | Stays on macOS | `⌘W` closes the focused window |
| **Windows System Combos** | `⌘D`, `⌘R` | `Win+D`, `Win+R` | Show Desktop, Run dialog |
| **Editing & Productivity** | `⌘C`, `⌘V`, `⌘X`, `⌘A`, `⌘Z`, `⌘S`, `⌘F`, `⌘P`, `⌘T`, `⌘N`, `⌘L`, `⌘K`, `⌘O`, `⌘B`, `⌘I`, `⌘U` | `Ctrl+<Key>` | Works in apps & browsers |
| **Shifted Combos** | `⌘⇧Z` | `Ctrl+Y` | Redo |
| | `⌘⇧T`, `⌘⇧F`, `⌘⇧P`, `⌘⇧K` | `Ctrl+Shift+T/F/P/K` | Reopen tab / search / palette |
| **Zoom & View** | `⌘+`, `⌘-`, `⌘0`, `⌘/` | `Ctrl+=`, `Ctrl+-`, `Ctrl+0`, `Ctrl+/` | Zoom & comment |
| **History Navigation** | `⌘[`, `⌘]` | `Alt+←`, `Alt+→` | Explorer & browser back/forward |
| **Line & Document** | `⌘←`, `⌘→` (`+⇧`) | `Home`, `End` (`+Shift`) | Move / select to line edges |
| | `⌘↑`, `⌘↓` (`+⇧`) | `Ctrl+Home`, `Ctrl+End` (`+Shift`) | Move / select to doc edges |
| | `⌘⌫` | `Shift+Home` + `Backspace` | Delete to start of line |
| **Word Editing** | `⌥←`, `⌥→` (`+⇧`) | `Ctrl+←`, `Ctrl+→` (`+Shift`) | Word navigation / selection |
| | `⌥⌫`, `⌥⌦` | `Ctrl+Backspace`, `Ctrl+Delete` | Delete previous / next word |
| **Trackpad & Mouse** | Pinch in / out, Side Buttons 4/5 | `Ctrl+Wheel`, `PTR_XFLAGS_BUTTON1/2` | Zoom & Back/Forward |

---

## Windows 10/11 Pro RemoteApp Tip

Windows Server RDS enables RemoteApp out of the box. On **Windows 10/11 Pro**, if launching a standalone app returns `RAIL_EXEC_E_NOT_IN_ALLOWLIST`, run the following in an **elevated PowerShell** on the Windows host (WinInMac also offers a one-click copy dialog when this occurs):

```powershell
Start-Process reg -Verb RunAs -ArgumentList 'add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Terminal Server\TSAppAllowList" /v fDisabledAllowList /t REG_DWORD /d 1 /f'
```

---

## Requirements

- **Mac**: Apple Silicon (`arm64`)
- **OS**: macOS 14.0 Sonoma or later
- **Remote Host**: Windows 10/11 Pro or Windows Server with Remote Desktop (RDP + NLA) reachable over LAN or VPN (plus optional Windows OpenSSH Server for background AI CLI execution)

---

## Build from Source

1. Install Xcode 16+ and build-time tools (`cmake`, `ninja`, and `xcodegen`; `freerdp` from Homebrew is only needed if you run `xcodebuild test` without first running `scripts/build-deps.sh`):

```bash
brew install cmake ninja xcodegen
```

2. Build the self-contained macOS 14.0+ OpenSSL & FreeRDP 3 dependencies, generate the Xcode project, and run all 143 unit tests:

```bash
bash scripts/build-deps.sh
xcodegen generate
xcodebuild -project WinInMac.xcodeproj -scheme WinInMac -destination 'platform=macOS,arch=arm64' test
```

3. Bundle the standalone `.app` (automatically builds/reuses `build/deps/prefix`, bundles minimal `macOS 14.0+` dylibs, embeds `WinInMacAppProxy`, ad-hoc signs, audits compatibility, and packages a `.dmg`):

```bash
bash scripts/bundle-app.sh
```

Build outputs are placed at `build/WinInMac.app` and `build/WinInMac-arm64.dmg`.

---

## Architecture

```mermaid
flowchart LR
    UI["SwiftUI Control Center, Guided AI Setup & Sheets"] --> WM["SessionWindowManager"]
    CLI["wininmac CLI (WinInMacCLI)"] --> SSH["SSHPowerShellRunner (Key/Cert SSH)"]
    CLI --> IPC["LocalIPCServer (0600 UID Unix Socket)"]
    CLI --> Headless["HeadlessRDPSession"]
    IPC --> WM
    WM --> Desktop["RemoteSessionWindowController + MetalDesktopView"]
    WM --> Rail["RailSessionCoordinator + MetalRailSurfaceView"]
    Rail --> Dock["DockProxyManager & WinInMacAppProxy"]
    Desktop --> SC["RDPSessionController & InputDispatcher"]
    Rail --> SC
    Headless --> SC
    SC --> Core["Core (Shortcuts, Cursors, Clipboard, Reconnect, Security)"]
    SC --> Bridge["Sources/RDPBridge (C Bridge -> FreeRDP 3)"]
```

| Path | Responsibility |
|---|---|
| [`Sources/RDPBridge/`](Sources/RDPBridge) | FreeRDP 3 C bridge: NLA/TLS & TOFU verification, GDI BGRA32 framebuffer + headless export, `disp`, `cliprdr` (text/image/files), `rdpsnd` audio, `rdpdr` drive share, `rdpPointer` cursors, `rail` RemoteApp + icon/AppID PDUs, extended/focus-in input |
| [`Sources/WinInMac/Core/`](Sources/WinInMac/Core) | Models, Keychain & TOFU trust stores, XT scancode mapper, Mac shortcut translator, BGRA→`NSCursor` decoder, coordinate mappers, clipboard codecs/safety, Dock icon composer, Run Box resolver, reconnect state machine, in-app updater, and CLI/SSH/IPC core helpers ([`CLI/`](Sources/WinInMac/Core/CLI)) |
| [`Sources/WinInMac/CLI/`](Sources/WinInMac/CLI) | Single-binary `@main` CLI router and commands (`exec`, `ls`, `status`, `screenshot`, `input`, `rail`, `ssh-keygen`, `ssh-setup`, `test`, `prompt`, `install-cli`, `uninstall-cli`) |
| [`Sources/WinInMac/Session/`](Sources/WinInMac/Session) | `RDPSessionController`, non-blocking `InputDispatcher`, `HeadlessRDPSession`, UID-authenticated `LocalIPCServer`, clipboard sync, Finder drag-and-drop |
| [`Sources/WinInMac/Rendering/`](Sources/WinInMac/Rendering) | Metal BGRA32 views (`MetalDesktopView`, `MetalRailSurfaceView`, shared RAIL framebuffer) and shaders |
| [`Sources/WinInMac/Window/`](Sources/WinInMac/Window) | `SessionWindowManager`, `RemoteSessionWindowController` toolbar & frame persistence, `RailSessionCoordinator`, menu bar status item, `DockProxyManager` |
| [`Sources/WinInMac/UI/`](Sources/WinInMac/UI) | Control Center cards, Connection Editor (RDP + per-host SSH port/key settings), 3-step `AIToolsSheet`, Spotlight Quick Launcher (`⌘⇧N`), Password/Certificate/Update sheets |
| [`Sources/WinInMacAppProxy/`](Sources/WinInMacAppProxy) | Lightweight standalone Dock proxy helper (`Contents/Helpers/WinInMacAppProxy`, zero Homebrew dependencies) |
| [`Tests/WinInMacTests/`](Tests/WinInMacTests) | 143 unit tests covering shortcuts, scancodes, cursors, coordinates, RAIL/Dock icons, clipboard codecs/stall monitoring, full-screen activation, reconnect state machine, Keychain/TOFU trust, PowerShell encoding, CLI/IPC/SSH security |
| [`docs/AI-CLI-Guide.md`](docs/AI-CLI-Guide.md) | Detailed AI Agent & CLI usage and security guide |

---

## Acknowledgements

- Powered by [FreeRDP 3](https://www.freerdp.com/) for core RDP, `MS-RDPEDISP`, `MS-RDPERP` (RemoteApp), `cliprdr`, `rdpsnd`, and `rdpdr` protocol support.
- Special thanks to the [LINUX DO](https://linux.do) community — *the new ideal community* — for open-source inspiration, technical discussions, and a welcoming space for developers.
- Join the discussion and share feedback on the [LINUX DO community thread](https://linux.do/t/topic/3307451).

## License

WinInMac is open-sourced under the [Apache License 2.0](LICENSE), aligned with FreeRDP 3.
