# Product

<!-- impeccable:product-schema 1 -->

## Platform

macos

## Stack

SwiftUI + AppKit + Metal + FreeRDP 3 + XcodeGen (Apple Silicon arm64, macOS 14.0+)

## Users

Mac users on Apple Silicon who work for extended periods on one or more remote Windows 10/11 Pro machines over LAN or VPN.

## Product Purpose

Deliver a native macOS remote Windows desktop client inspired by the responsiveness and ergonomics of Parallels Desktop without running a local VM or requiring a remote agent.

## Positioning

Unlike cross-platform or sluggish remote desktop clients, WinInMac prioritizes three everyday Mac-native habits: crisp window resizing via dynamic RDP display resolution, frictionless macOS-to-Windows shortcut ergonomics (`⌘C/V/X/A/Z/S/F`, `⌘⇧Z` → `Ctrl+Y`, while leaving `⌘Tab` and system shortcuts to macOS), and honest session recovery across sleep/wake and brief network drops.

## Operating Context

- Direct RDP connections over LAN or existing VPN to Windows 10/11 Pro (NLA + TLS required).
- First-party visual identity, icon, and naming (`WinInMac`, Apache-2.0 open source).
- Closing a session window disconnects without logging off Windows.

## Capabilities and Constraints

- Apple Silicon (`arm64`) only, macOS 14.0 Sonoma and later.
- P0 scope: connection & credential management (optional macOS Keychain storage, strict TLS/TOFU certificate verification), Retina & dynamic resolution (`MS-RDPEDISP`) with aspect-ratio scaled fallback, shortcut mapping & trackpad scrolling/right-click with stuck-key cleanup on blur/disconnect, per-connection toggleable bidirectional plain-text clipboard, and bounded reconnect with honest distinction between restoring the original session vs remote logoff/restart.
- Explicitly out of scope for v0.1: multi-monitor, RD Gateway, file/folder sharing, USB/printer forwarding, and Phase 2 RemoteApp/RAIL per-app windows.

## Brand Commitments

- Name: `WinInMac`
- License: `Apache-2.0`
- Original visual identity and icon; no third-party trademark borrowing.

## Evidence on Hand

- Product requirements: `Mac-Windows-远程桌面-需求文档-v0.1.md`
- Real-machine validation against a live Windows 10/11 Pro machine is planned post-build.

## Product Principles

1. Let the remote Windows desktop lead; keep native Mac chrome quiet and purposeful.
2. Never lie about session state or security checks (no silent certificate bypass, no pretending a new session is restored).
3. Respect macOS muscle memory without stealing system shortcuts or leaving stuck modifier keys.
4. Keep credentials and clipboard data private (opt-in Keychain, zero secret logging).
