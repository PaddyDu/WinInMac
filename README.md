<div align="center">

<img src="Sources/WinInMac/Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="112" height="112" alt="WinInMac Icon" />

# WinInMac

**Native macOS Remote Windows Desktop & Coherence-Style RemoteApp Client for Apple Silicon**

*Work on remote Windows 10/11 Pro machines with Parallels-like fluidity — no local VM, no remote agent required.*

[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)
[![Platform: Apple Silicon](https://img.shields.io/badge/Platform-Apple%20Silicon%20(arm64)-black.svg)](#requirements)
[![macOS 14.0+](https://img.shields.io/badge/macOS-14.0%20Sonoma%2B-0A84FF.svg)](#requirements)
[![Built with Swift + Metal + FreeRDP 3](https://img.shields.io/badge/Engine-SwiftUI%20%2B%20Metal%20%2B%20FreeRDP%203-2E8B57.svg)](#architecture)

**English** | [简体中文](README.zh-CN.md)

</div>

---

## Highlights

### Coherence-Style RemoteApp Windows & macOS Dock Integration (`MS-RDPERP`)
- **Native Borderless Windows**: Launches individual Windows apps (`notepad.exe`, `explorer.exe`, `cmd.exe`, `powershell.exe`, `||alias`, or custom executables) as borderless macOS `NSWindow` instances sharing a single Metal framebuffer with dirty-rect-intersecting redraws.
- **macOS Dock Residency**: Automatically generates lightweight Dock proxy bundles in `~/Applications/WinInMac Apps/` via a zero-Homebrew-dependency helper (`WinInMacAppProxy`), extracting Windows icons (`WindowIcon`, `WindowCachedIcon`, `ClientGetAppIdRequest`) into 512×512 macOS-grid icons. Supports click-to-focus, `⌘Tab` switching, right-click window lists, **Keep in Dock**, and cold-launching directly from pinned Dock icons.
- **Quiet Menu Bar Control (`NSStatusItem`)**: Replaces intrusive floating bars with a native macOS menu bar item listing live Windows windows, recently used apps, quick Clipboard / Shortcut toggles, and 1-click switching back to Full Desktop.
- **Spotlight-Style Quick Launcher (`⌘⇧N`)**: Remembers recently launched apps with `⌘1`–`⌘6` instant launch shortcuts and an auto-focused `Win+R` command bar (`cmd`, `calc`, `notepad`, `powershell`, `explorer`, etc.).

### Smooth 120Hz Metal Rendering & Native Windows Cursors
- **Retina & Dynamic Resolution (`MS-RDPEDISP`)**: Renders BGRA32 textures in Metal (`preferredFramesPerSecond = 120`, non-transactional `CAMetalLayer`), automatically adapts remote resolution after window resize stops, remembers non-full-screen window frames per profile, and falls back to crisp aspect-ratio scaling with an explicit status indicator when dynamic resize is unsupported.
- **Native Windows Cursor Sync**: Hooks FreeRDP `rdpPointer` (`LARGE_POINTER_FLAG_96x96 | 384x384`) and converts BGRA32 cursor bitmaps to premultiplied-alpha Retina `NSCursor` instances (I-beam, resize arrows, hand, hidden cursor) without `NSCursor.hide()` state leaks.
- **Non-Blocking Input Dispatch**: Sends keyboard, wheel, and pointer events through a dedicated `.userInteractive` queue (`InputDispatcher`) with high-frequency mouse-move coalescing so network backpressure never stalls the UI thread.

### Parallels-Grade Mac Input Ergonomics
- **Comprehensive Mac-to-Windows Shortcut Mapping**: Maps everyday macOS `⌘` and `⌥` muscle memory to Windows equivalents (toggleable per connection) while passing macOS system shortcuts cleanly to macOS.
- **Trackpad & Multi-Button Mouse**: Smooth high-precision trackpad scrolling, **pinch-to-zoom** (`magnify` → `Ctrl+Wheel`), extended mouse **Back / Forward** side buttons, **Caps Lock synchronization** on window focus, and automatic modifier/key release on blur, sleep, or disconnect.

### Audio, Shared Folders, Clipboard & Finder Drag-and-Drop
- **Windows Audio Playback**: Streams Windows audio natively to macOS CoreAudio via `rdpsnd` (`sys:mac`, enabled per connection).
- **Shared Mac Folders (`rdpdr`)**: Optionally share **Downloads**, **Desktop**, or any custom Mac folder directly into Windows Explorer as a mapped drive.
- **Bidirectional Clipboard (Text, Images & Files)**: UTF-16LE plain text with `\n` ↔ `\r\n` conversion, `PNG` / `CF_DIB` images (up to 32 MB), and file/folder copy-paste (`FileGroupDescriptorW` / `FILECONTENTS`, up to 512 MB), individually toggleable per connection.
- **Finder Drag & Drop**: Drag files from Finder directly onto a Desktop or RemoteApp window to stage, focus, and paste them into Windows.

### Seamless Mode Switching & Honest Session Recovery
- **Compact Desktop Toolbar & Control Center**: Switch effortlessly between **Full Desktop** and **RemoteApp** windows with clean window teardown, in-memory session handoff, special-key actions (`Ctrl+Alt+Del`, `Win`, `Alt+Tab`, `Alt+F4`, `PrintScreen`), and one-click fit-to-window resolution.
- **Honest Reconnect State Machine**: Closing a window disconnects without logging off Windows. Handles sleep/wake and transient network drops with bounded exponential backoff, clearly distinguishing **restored original session** from **remote logoff/restart**.

### Security & Privacy by Design
- Requires **NLA + TLS** (legacy RDP security is disabled).
- Strict **TOFU SHA-256** certificate verification with explicit mismatch alerts — never silently bypassed.
- Passwords default to **never saved**; opt-in storage uses the macOS Keychain (`KeychainStore`) and can be purged upon profile deletion.
- Zero logging of passwords, credentials, or clipboard plaintext.

### AI & Automation CLI / Local IPC Mode
- **Menu-Bar Setup & One-Click AI Prompt**: Use the **AI → AI 接入设置…** menu (or Control Center toolbar button) to install/uninstall the `wininmac` CLI wrapper, add `~/.local/bin` to `~/.zshrc`, toggle local IPC, inspect the audit log, or copy a ready-to-paste AI Agent prompt directly via **AI → 复制 AI 提示词**.
- **SSH-First + Headless RDP Fallback**: Run `wininmac exec <host> "<PowerShell>"` without opening a desktop window. SSH enforces key/certificate-only authentication (`PasswordAuthentication=no`) with configurable per-host SSH ports (default `22`), private keys, and OpenSSH certificates, plus `wininmac ssh-keygen`, `wininmac test`, and `wininmac ssh-setup --apply` (which hardens remote `sshd_config` against password logins). Falls back to headless RemoteApp (`RAIL` + `rdpdr`) when SSH is unavailable.
- **Headless Screenshots & GUI Input**: Capture PNGs directly from the RDP framebuffer (`wininmac screenshot`, no Screen Recording permission required) and inject mouse/keyboard/Unicode input (`wininmac input ... --screenshot-after`), or attach to live GUI sessions over a mutually UID-authenticated local Unix socket. See [AI & CLI Guide](docs/AI-CLI-Guide.md).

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
- **Remote Host**: Windows 10/11 Pro with Remote Desktop (RDP + NLA) reachable over LAN or VPN

---

## Download

Download the latest `WinInMac-arm64.dmg` from [GitHub Releases](https://github.com/PaddyDu/WinInMac/releases/latest) (Apple Silicon `arm64`, macOS 14.0+), open the disk image, and drag **WinInMac.app** into **Applications**.

> Because open-source builds are currently ad-hoc signed rather than notarized with an Apple Developer ID, if macOS Gatekeeper blocks the first launch, run:
> ```bash
> xattr -cr /Applications/WinInMac.app
> ```

---

## Build from Source

1. Install Xcode 16+ and build-time tools (`cmake`, `ninja`, and `xcodegen`; `freerdp` from Homebrew is only needed if you run `xcodebuild test` without first running `scripts/build-deps.sh`):

```bash
brew install cmake ninja xcodegen
```

2. Build the self-contained macOS 14.0+ OpenSSL & FreeRDP 3 dependencies, generate the Xcode project, and run all 132 unit tests (with warnings treated as errors):

```bash
bash scripts/build-deps.sh
xcodegen generate
xcodebuild -project WinInMac.xcodeproj -scheme WinInMac -destination 'platform=macOS,arch=arm64' SWIFT_TREAT_WARNINGS_AS_ERRORS=YES test
```

3. Bundle the standalone `.app` (automatically builds/reuses `build/deps/prefix`, bundles minimal `macos 14.0+` dylibs, embeds `WinInMacAppProxy`, ad-hoc signs, audits compatibility, and packages a `.dmg`):

```bash
bash scripts/bundle-app.sh
```

Build outputs are placed at `build/WinInMac.app` and `build/WinInMac-arm64.dmg`.

---

## Architecture

```mermaid
flowchart LR
    UI["SwiftUI Control Center & Sheets"] --> WM["SessionWindowManager"]
    WM --> Desktop["RemoteSessionWindowController + MetalDesktopView"]
    WM --> Rail["RailSessionCoordinator + MetalRailSurfaceView"]
    Rail --> Dock["DockProxyManager & WinInMacAppProxy"]
    Desktop --> SC["RDPSessionController & InputDispatcher"]
    Rail --> SC
    SC --> Core["Core (Shortcuts, Cursors, Clipboard, Reconnect, Security)"]
    SC --> Bridge["Sources/RDPBridge (C Bridge -> FreeRDP 3)"]
```

| Path | Responsibility |
|---|---|
| [`Sources/RDPBridge/`](Sources/RDPBridge) | FreeRDP 3 C bridge: NLA/TLS & TOFU verification, GDI BGRA32 framebuffer, `disp`, `cliprdr` (text/image/files), `rdpsnd` audio, `rdpdr` drive share, `rdpPointer` cursors, `rail` RemoteApp + icon/AppID PDUs, extended/focus-in input |
| [`Sources/WinInMac/Core/`](Sources/WinInMac/Core) | Models, Keychain store, TOFU trust store, XT scancode mapper, Mac-to-Windows shortcut translator, BGRA→NSCursor decoder, coordinate mappers, clipboard codecs/file safety, Dock icon composer, Run Box resolver, reconnect state machine |
| [`Sources/WinInMac/Session/`](Sources/WinInMac/Session) | `RDPSessionController`, non-blocking `InputDispatcher`, clipboard sync loops, Finder drag-and-drop staging |
| [`Sources/WinInMac/Rendering/`](Sources/WinInMac/Rendering) | Metal BGRA32 views (`MetalDesktopView`, `MetalRailSurfaceView`, shared RAIL framebuffer) and shaders |
| [`Sources/WinInMac/Window/`](Sources/WinInMac/Window) | `SessionWindowManager`, `RemoteSessionWindowController` toolbar & frame persistence, `RailSessionCoordinator`, menu bar status item, `DockProxyManager` |
| [`Sources/WinInMac/UI/`](Sources/WinInMac/UI) | Control Center cards, Connection Editor (with shared folder & audio settings), Spotlight Quick Launcher (`⌘⇧N`), Password & Certificate sheets, status overlays |
| [`Sources/WinInMacAppProxy/`](Sources/WinInMacAppProxy) | Lightweight standalone Dock proxy helper (`Contents/Helpers/WinInMacAppProxy`, zero Homebrew dependencies) |
| [`Tests/WinInMacTests/`](Tests/WinInMacTests) | Unit tests covering shortcuts, scancodes, cursors, coordinate math, RAIL window models & Dock icons, clipboard codecs/safety, reconnect state machine, Keychain & certificate trust |

---

## Acknowledgements

- Powered by [FreeRDP 3](https://www.freerdp.com/) for core RDP, `MS-RDPEDISP`, `MS-RDPERP` (RemoteApp), `cliprdr`, `rdpsnd`, and `rdpdr` protocol support.
- Special thanks to the [LINUX DO](https://linux.do) community — *the new ideal community* — for open-source inspiration, technical discussions, and a welcoming space for developers.
- Join the discussion and share feedback on the [LINUX DO community thread](https://linux.do/t/topic/3307451).

## License

WinInMac is open-sourced under the [Apache License 2.0](LICENSE), aligned with FreeRDP 3.
