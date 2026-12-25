import AppKit
import SwiftUI

@MainActor
final class WinInMacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let env = ProcessInfo.processInfo.environment
        if env["XCTestConfigurationFilePath"] == nil && env["XCTestBundlePath"] == nil {
            AIToolsManager.shared.applyIPCState()
            AIToolsManager.shared.refreshStatus()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        LocalIPCServer.shared.stop()
    }

    func applicationWillResignActive(_ notification: Notification) {
        SessionWindowManager.shared.handleApplicationWillResignActive()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        SessionWindowManager.shared.handleApplicationDidBecomeActive()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        SessionWindowManager.shared.handleApplicationReopen(hasVisibleWindows: flag)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

public struct WinInMacApp: App {
    @NSApplicationDelegateAdaptor(WinInMacAppDelegate.self) private var appDelegate
    @StateObject private var store = ConnectionStore()
    @StateObject private var windowManager = SessionWindowManager.shared

    public init() {
        DispatchQueue.global(qos: .utility).async {
            ClipboardFileHelper.pruneStaleStagingDirectories()
        }
    }

    public var body: some Scene {
        Window("WinInMac", id: "control-center") {
            ControlCenterView(store: store, windowManager: windowManager)
        }
        .defaultSize(width: 660, height: 470)
        .windowToolbarStyle(.unified)
        .commands {
            WinInMacCommands(store: store, windowManager: windowManager)
        }
    }
}

private struct WinInMacCommands: Commands {
    @ObservedObject var store: ConnectionStore
    @ObservedObject var windowManager: SessionWindowManager
    @ObservedObject private var updateManager = AppUpdateManager.shared
    @ObservedObject private var aiManager = AIToolsManager.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        let _ = windowManager.registerOpenControlCenterAction { [openWindow] in
            openWindow(id: "control-center")
        }
        let focused = windowManager.focusedSessionController
        let isFocusedConnected = focused?.sessionState.isConnected == true
        let isFocusedDesktopConnected = focused?.launchMode.isRemoteApp == false && isFocusedConnected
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

        CommandGroup(after: .appInfo) {
            Button(updateManager.availableUpdate.map { "更新到 \($0.displayVersion)…" } ?? "检查更新…") {
                let hasKnownUpdate = updateManager.availableUpdate != nil
                openWindow(id: "control-center")
                windowManager.openControlCenter()
                updateManager.requestManualCheckAndPresentSheet(forceRecheck: !hasKnownUpdate)
            }

            Button(aiManager.cliStatus.isInstalled ? "命令行工具设置…" : "安装命令行工具…") {
                openWindow(id: "control-center")
                windowManager.openControlCenter()
                aiManager.openSheet()
            }
        }

        CommandMenu("会话") {
            Button("显示连接列表") {
                openWindow(id: "control-center")
                windowManager.openControlCenter()
            }

            Divider()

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
                windowManager.disconnectFocusedSession()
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
            .disabled(!isFocusedConnected)

            Button("发送 Win 键") {
                focused?.sendWindowsKey()
            }
            .disabled(!isFocusedConnected)

            Button("发送 Alt+Tab") {
                focused?.sendAltTab()
            }
            .disabled(!isFocusedConnected)

            Button("发送 Alt+F4") {
                focused?.sendAltF4()
            }
            .disabled(!isFocusedConnected)

            Button("发送 PrintScreen") {
                focused?.sendPrintScreen()
            }
            .disabled(!isFocusedConnected)

            Divider()

            Button("释放所有卡住按键") {
                focused?.releaseAllStuckKeys()
            }
            .disabled(!isFocusedConnected)
        }

        CommandGroup(after: .toolbar) {
            Button("适应窗口分辨率") {
                focused?.fitToWindowNow()
            }
            .disabled(!isFocusedDesktopConnected)

            Button(
                focused?.profile.clipboardEnabled == true
                    ? "双向剪贴板（已开启）"
                    : "双向剪贴板（已关闭）"
            ) {
                focused?.toggleClipboard()
            }
            .disabled(focused == nil)

            Button("重新同步剪贴板") {
                focused?.reinitializeClipboardChannel()
            }
            .disabled(!(isFocusedConnected && focused?.profile.clipboardEnabled == true))
        }

        CommandGroup(replacing: .help) {}

        CommandMenu("AI") {
            Button("AI 接入设置…") {
                openWindow(id: "control-center")
                windowManager.openControlCenter()
                aiManager.openSheet()
            }

            Button("复制 AI 提示词") {
                aiManager.copyAgentPrompt(profiles: store.profiles)
            }

            Divider()

            Toggle("允许 AI 控制当前会话", isOn: $aiManager.ipcEnabled)
        }
    }
}
