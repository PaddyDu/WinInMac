import SwiftUI

@main
public struct WinInMacApp: App {
    @StateObject private var store = ConnectionStore()
    @StateObject private var windowManager = SessionWindowManager.shared

    public init() {
        DispatchQueue.global(qos: .utility).async {
            ClipboardFileHelper.pruneStaleStagingDirectories()
        }
    }

    public var body: some Scene {
        WindowGroup("WinInMac") {
            ControlCenterView(store: store, windowManager: windowManager)
        }
        .defaultSize(width: 660, height: 470)
        .windowToolbarStyle(.unified)
        .commands {
            let focused = windowManager.focusedSessionController
            let canDisconnect: Bool = {
                guard let state = focused?.sessionState else { return false }
                switch state {
                case .connected, .connecting, .reconnecting:
                    return true
                case .disconnected, .cannotRecover, .failed:
                    return false
                }
            }()
            let canReconnect = focused != nil && focused?.sessionState != .connecting

            CommandMenu("会话") {
                Button("启动 Windows 应用…") {
                    windowManager.focusedRailCoordinator?.presentLauncherWindow()
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(windowManager.focusedRailCoordinator?.sessionController.railReady != true)

                Button("切换到完整桌面") {
                    windowManager.switchFocusedRailToDesktop()
                }
                .disabled(windowManager.focusedRailCoordinator == nil)

                Divider()

                Button("断开连接（保持 Windows 会话）") {
                    focused?.disconnectUserInitiated()
                }
                .disabled(!canDisconnect)

                Button("重新连接") {
                    focused?.reconnectNow()
                }
                .disabled(!canReconnect)
            }

            CommandMenu("输入") {
                Button(
                    focused?.profile.shortcutMappingEnabled == true
                        ? "⌘C/V/X/A/Z/S/F → Windows Ctrl（已开启）"
                        : "⌘C/V/X/A/Z/S/F → Windows Ctrl（已关闭）"
                ) {
                    focused?.toggleShortcutMapping()
                }
                .disabled(focused == nil)

                Divider()

                Button("发送 Ctrl+Alt+Del") {
                    focused?.sendCtrlAltDel()
                }
                .disabled(focused == nil)

                Button("发送 Win 键") {
                    focused?.sendWindowsKey()
                }
                .disabled(focused == nil)

                Button("发送 Alt+Tab") {
                    focused?.sendAltTab()
                }
                .disabled(focused == nil)

                Button("发送 Alt+F4") {
                    focused?.sendAltF4()
                }
                .disabled(focused == nil)

                Button("发送 PrintScreen") {
                    focused?.sendPrintScreen()
                }
                .disabled(focused == nil)

                Divider()

                Button("释放所有卡住按键") {
                    focused?.releaseAllStuckKeys()
                }
                .disabled(focused == nil)
            }

            CommandMenu("显示") {
                Button("适应窗口分辨率") {
                    focused?.fitToWindowNow()
                }
                .disabled(focused == nil)

                Button(
                    focused?.profile.clipboardEnabled == true
                        ? "双向剪贴板（已开启）"
                        : "双向剪贴板（已关闭）"
                ) {
                    focused?.toggleClipboard()
                }
                .disabled(focused == nil)
            }
        }
    }
}
