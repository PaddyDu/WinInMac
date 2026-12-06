import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

private final class RailNativeWindow: NSWindow {
    var allowKeyFocus: Bool = true
    var allowMainFocus: Bool = true
    var onCommandClose: (() -> Void)?

    override var canBecomeKey: Bool { allowKeyFocus }
    override var canBecomeMain: Bool { allowMainFocus }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if flags == .command && Int(event.keyCode) == kVK_ANSI_W {
            onCommandClose?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
private final class RailNativeWindowController: NSWindowController, NSWindowDelegate {
    let windowId: UInt32
    let surfaceView: MetalRailSurfaceView
    var isPopupOrToolWindow: Bool = false
    var ownerWindowId: UInt32 = 0

    private let onBecameKey: (UInt32, Bool) -> Void
    private let onResignedKey: (UInt32) -> Void
    private let onCommandClose: (UInt32) -> Void
    private let shouldOrderFrontWithoutActivating: () -> Bool
    private var suppressActivateEcho = false

    init(
        model: RailWindowModel,
        sharedFramebuffer: SharedMetalFramebuffer,
        shortcutTranslator: ShortcutTranslator,
        shortcutMappingEnabled: Bool,
        inputDelegate: MetalRailSurfaceViewDelegate,
        shouldOrderFrontWithoutActivating: @escaping () -> Bool,
        onBecameKey: @escaping (UInt32, Bool) -> Void,
        onResignedKey: @escaping (UInt32) -> Void,
        onCommandClose: @escaping (UInt32) -> Void
    ) {
        self.windowId = model.windowId
        self.shouldOrderFrontWithoutActivating = shouldOrderFrontWithoutActivating
        self.onBecameKey = onBecameKey
        self.onResignedKey = onResignedKey
        self.onCommandClose = onCommandClose

        self.surfaceView = MetalRailSurfaceView(
            frame: NSRect(x: 0, y: 0, width: 400, height: 300),
            windowId: model.windowId,
            sharedFramebuffer: sharedFramebuffer,
            shortcutTranslator: shortcutTranslator
        )
        self.surfaceView.shortcutMappingEnabled = shortcutMappingEnabled
        self.surfaceView.inputDelegate = inputDelegate

        let window = RailNativeWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.managed, .fullScreenAuxiliary]
        window.contentView = surfaceView
        surfaceView.autoresizingMask = [.width, .height]

        super.init(window: window)
        window.delegate = self
        window.onCommandClose = { [weak self] in
            guard let self else { return }
            self.onCommandClose(self.windowId)
        }
        apply(model: model, desktopSize: .zero, screenVisibleFrame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(model: RailWindowModel, desktopSize: CGSize, screenVisibleFrame: CGRect) {
        guard let window = self.window as? RailNativeWindow else { return }
        isPopupOrToolWindow = model.isPopupOrToolWindow
        ownerWindowId = model.ownerWindowId
        window.allowKeyFocus = !model.isNonActivating
        window.allowMainFocus = !model.isNonActivating && !model.isPopupOrToolWindow
        if !model.title.isEmpty {
            window.title = model.title
        }

        if model.isTopMost {
            window.level = model.isNonActivating ? .popUpMenu : .floating
        } else if model.isPopupOrToolWindow && model.isNonActivating {
            window.level = .popUpMenu
        } else {
            window.level = .normal
        }

        let effectiveRect = RailCoordinateMapper.clampedRemoteRect(for: model.remoteRect, in: desktopSize)
        surfaceView.remoteWindowRect = effectiveRect

        let mappedFrame = RailCoordinateMapper.macScreenFrame(
            forRemoteRect: model.remoteRect,
            remoteDesktopSize: desktopSize,
            screenVisibleFrame: screenVisibleFrame
        )
        if mappedFrame.width >= 1 && mappedFrame.height >= 1 {
            if !window.frame.equalTo(mappedFrame) {
                window.setFrame(mappedFrame, display: true)
            }
            if window.isMiniaturized && model.isVisibleOnMac {
                window.deminiaturize(nil)
            }
            if model.isVisibleOnMac {
                if !window.isVisible {
                    suppressActivateEcho = true
                    if model.isNonActivating || shouldOrderFrontWithoutActivating() {
                        window.orderFront(nil)
                    } else {
                        window.makeKeyAndOrderFront(nil)
                        window.makeFirstResponder(surfaceView)
                    }
                    suppressActivateEcho = false
                }
                surfaceView.markSharedFrameDirty()
            } else if model.isMinimized && window.isVisible {
                window.orderOut(nil)
                surfaceView.resetMouseInsideState()
            } else if window.isVisible {
                window.orderOut(nil)
                surfaceView.resetMouseInsideState()
            }
        } else if window.isVisible {
            window.orderOut(nil)
            surfaceView.resetMouseInsideState()
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        window?.makeFirstResponder(surfaceView)
        onBecameKey(windowId, suppressActivateEcho)
    }

    func windowDidResignKey(_ notification: Notification) {
        onResignedKey(windowId)
    }
}

@MainActor
private final class RailMenuBarController: NSObject, NSMenuDelegate {
    private weak var coordinator: RailSessionCoordinator?
    private let menu = NSMenu()
    private var statusItem: NSStatusItem?

    init(coordinator: RailSessionCoordinator) {
        self.coordinator = coordinator
        super.init()

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            let img = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: "WinInMac RemoteApp")
            img?.isTemplate = true
            button.image = img
            button.toolTip = "\(coordinator.sessionController.profile.displayName) · RemoteApp"
        }
        menu.delegate = self
        item.menu = menu
        self.statusItem = item
    }

    func invalidate() {
        menu.delegate = nil
        menu.removeAllItems()
        if let statusItem {
            statusItem.menu = nil
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let coordinator else { return }
        let controller = coordinator.sessionController

        let statusItem = NSMenuItem(
            title: "\(controller.profile.displayName) · \(coordinator.menuBarStatusSummary)",
            action: nil,
            keyEquivalent: ""
        )
        statusItem.isEnabled = false
        menu.addItem(statusItem)
        menu.addItem(.separator())

        let launcherItem = NSMenuItem(
            title: "启动 Windows 应用…",
            action: #selector(handleOpenLauncher),
            keyEquivalent: ""
        )
        launcherItem.target = self
        launcherItem.isEnabled = controller.railReady
        menu.addItem(launcherItem)

        let runningWindows = controller.railWindows.values
            .filter(\.isDockEligibleAppWindow)
            .sorted { lhs, rhs in
                if lhs.title != rhs.title {
                    return lhs.title < rhs.title
                }
                return lhs.windowId < rhs.windowId
            }
        if !runningWindows.isEmpty {
            menu.addItem(.separator())
            for model in runningWindows.prefix(8) {
                let winTitle = model.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let item = NSMenuItem(
                    title: winTitle.isEmpty ? "窗口 #\(model.windowId)" : winTitle,
                    action: #selector(handleFocusRunningWindow(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = model.windowId
                menu.addItem(item)
            }
        }

        let quickApps = Array(controller.profile.quickLaunchRemoteApps.prefix(5))
        if !quickApps.isEmpty {
            menu.addItem(.separator())
            for app in quickApps {
                let item = NSMenuItem(
                    title: "\(app.name)  (\(app.shortDisplayHint))",
                    action: #selector(handleQuickLaunch(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.representedObject = app
                item.isEnabled = controller.railReady
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())

        let clipboardToggle = NSMenuItem(
            title: "双向剪贴板",
            action: #selector(handleToggleClipboard),
            keyEquivalent: ""
        )
        clipboardToggle.target = self
        clipboardToggle.state = controller.profile.clipboardEnabled ? .on : .off
        menu.addItem(clipboardToggle)

        let shortcutToggle = NSMenuItem(
            title: "Mac 快捷键映射",
            action: #selector(handleToggleShortcuts),
            keyEquivalent: ""
        )
        shortcutToggle.target = self
        shortcutToggle.state = controller.profile.shortcutMappingEnabled ? .on : .off
        menu.addItem(shortcutToggle)

        menu.addItem(.separator())

        switch controller.sessionState {
        case .failed:
            let retryItem = NSMenuItem(
                title: controller.lastFailureWasAuth ? "重输密码并重连…" : "重新连接",
                action: #selector(handleRetryConnection),
                keyEquivalent: ""
            )
            retryItem.target = self
            menu.addItem(retryItem)
        case .cannotRecover:
            let retryItem = NSMenuItem(
                title: "重新连接",
                action: #selector(handleRetryConnection),
                keyEquivalent: ""
            )
            retryItem.target = self
            menu.addItem(retryItem)
        default:
            break
        }

        let ccItem = NSMenuItem(
            title: "打开 WinInMac 控制中心",
            action: #selector(handleOpenControlCenter),
            keyEquivalent: ""
        )
        ccItem.target = self
        menu.addItem(ccItem)

        let desktopItem = NSMenuItem(
            title: "切换到完整桌面",
            action: #selector(handleSwitchToDesktop),
            keyEquivalent: ""
        )
        desktopItem.target = self
        menu.insertItem(desktopItem, at: menu.items.count - 1)

        let disconnectItem = NSMenuItem(
            title: "断开 RemoteApp 会话",
            action: #selector(handleDisconnect),
            keyEquivalent: ""
        )
        disconnectItem.target = self
        menu.addItem(disconnectItem)
    }

    @objc private func handleOpenLauncher() {
        coordinator?.presentLauncherWindow()
    }

    @objc private func handleQuickLaunch(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? RemoteAppDefinition else { return }
        coordinator?.launchFromMenu(app)
    }

    @objc private func handleFocusRunningWindow(_ sender: NSMenuItem) {
        guard let winId = sender.representedObject as? UInt32 else { return }
        coordinator?.focusSpecificWindow(winId)
    }

    @objc private func handleToggleClipboard() {
        coordinator?.sessionController.toggleClipboard()
    }

    @objc private func handleToggleShortcuts() {
        coordinator?.sessionController.toggleShortcutMapping()
    }

    @objc private func handleRetryConnection() {
        guard let controller = coordinator?.sessionController else { return }
        if case .failed = controller.sessionState, controller.lastFailureWasAuth {
            controller.showingPasswordReentry = true
        } else {
            controller.startFreshConnection()
        }
    }

    @objc private func handleOpenControlCenter() {
        coordinator?.openControlCenter()
    }

    @objc private func handleSwitchToDesktop() {
        guard let profileID = coordinator?.sessionController.profile.id else { return }
        SessionWindowManager.shared.switchRailToDesktop(profileID: profileID)
    }

    @objc private func handleDisconnect() {
        coordinator?.closeAll()
    }
}

private final class TransientModalWindowDelegate: NSObject, NSWindowDelegate {
    private let onClose: () -> Void

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
        super.init()
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }
}

@MainActor
public final class RailSessionCoordinator {
    public let sessionController: RDPSessionController
    public let onProfileUpdated: (ConnectionProfile) -> Void
    @Published public private(set) var visibleWindowCount: Int = 0

    private let sharedFramebuffer = SharedMetalFramebuffer()
    private let sharedShortcutTranslator = ShortcutTranslator()
    private var windowControllers: [UInt32: RailNativeWindowController] = [:]
    private var menuBarController: RailMenuBarController?
    private var launcherWindow: NSWindow?
    private var launcherWindowDelegate: TransientModalWindowDelegate?
    private var certificateWindow: NSWindow?
    private var certificateWindowDelegate: TransientModalWindowDelegate?
    private var passwordWindow: NSWindow?
    private var passwordWindowDelegate: TransientModalWindowDelegate?
    private var execErrorWindow: NSWindow?
    private var execErrorWindowDelegate: TransientModalWindowDelegate?
    private var referenceDisplayID: CGDirectDisplayID?
    private var referenceScreenFrame: CGRect
    private var referenceScale: CGFloat
    private var lastSyncedDesktopSize: CGSize = .zero
    private var cancellables: Set<AnyCancellable> = []
    private var isClosed = false
    private let onClosed: (UUID) -> Void

    private struct PendingAppLaunch {
        let app: RemoteAppDefinition
        let shouldRemember: Bool
    }

    private var currentCursorState: RemoteCursorState = .defaultArrow
    private var launchedApps: [String: RemoteAppDefinition] = [:]
    private var lastLaunchedAppKey: String?
    private var pendingAppLaunches: [PendingAppLaunch] = []
    private var deferredAppsToExecute: [RemoteAppDefinition] = []
    private var windowAppKeys: [UInt32: String] = [:]
    private var windowAppIds: [UInt32: String] = [:]
    private var windowIcons: [UInt32: (image: CGImage, isBig: Bool)] = [:]
    private var appIcons: [String: (image: CGImage, isBig: Bool, revision: Int)] = [:]
    private var requestedAppIdWindows: Set<UInt32> = []
    nonisolated(unsafe) private var screenParamsObserver: NSObjectProtocol?

    private var modalWindows: [NSWindow] {
        [launcherWindow, certificateWindow, passwordWindow, execErrorWindow].compactMap { $0 }.filter(\.isVisible)
    }

    private var isModalWindowKey: Bool {
        guard let keyWindow = NSApp.keyWindow else { return false }
        return modalWindows.contains { $0 === keyWindow }
    }

    public init(
        profile: ConnectionProfile,
        initialApp: RemoteAppDefinition,
        rememberInitialApp: Bool = true,
        onProfileUpdated: @escaping (ConnectionProfile) -> Void,
        onClosed: @escaping (UUID) -> Void
    ) {
        let initialScreen = NSApp.keyWindow?.screen ?? NSScreen.screens.first ?? NSScreen.main
        self.referenceDisplayID = initialScreen?.winInMacDisplayID
        self.referenceScreenFrame = initialScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        self.referenceScale = initialScreen?.backingScaleFactor ?? 2.0
        self.onProfileUpdated = onProfileUpdated
        self.onClosed = onClosed

        let resolvedInitial = initialApp.normalizedForExecution()
        self.sessionController = RDPSessionController(
            profile: profile,
            launchMode: .remoteApp(resolvedInitial),
            onProfileUpdated: onProfileUpdated
        )
        self.sessionController.railShortcutTranslator = sharedShortcutTranslator
        self.sessionController.liveDisplayMetricsProvider = { [weak self] in
            guard let self, !self.isClosed else { return nil }
            if let screen = self.resolveTargetScreen(preferExisting: true) {
                self.referenceDisplayID = screen.winInMacDisplayID
                self.referenceScreenFrame = screen.visibleFrame
                self.referenceScale = screen.backingScaleFactor
            }
            return (self.referenceScreenFrame.size, self.referenceScale)
        }

        let initialKey = resolvedInitial.stableAppKey
        self.launchedApps[initialKey] = resolvedInitial
        self.lastLaunchedAppKey = initialKey
        self.pendingAppLaunches.append(PendingAppLaunch(app: resolvedInitial, shouldRemember: rememberInitialApp))

        wireControllerCallbacks()
        self.menuBarController = RailMenuBarController(coordinator: self)
        self.screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleScreenParametersChanged()
            }
        }
    }

    deinit {
        if let screenParamsObserver {
            NotificationCenter.default.removeObserver(screenParamsObserver)
        }
    }

    private func resolveTargetScreen(preferExisting: Bool) -> NSScreen? {
        if preferExisting {
            if let refID = referenceDisplayID,
               let matched = NSScreen.screens.first(where: { $0.winInMacDisplayID == refID }) {
                return matched
            }
            if let visibleWinScreen = windowControllers.values.first(where: { $0.window?.isVisible == true })?.window?.screen {
                return visibleWinScreen
            }
            return NSScreen.screens.first ?? NSScreen.main
        }
        return NSApp.keyWindow?.screen ?? NSScreen.screens.first ?? NSScreen.main
    }

    private func handleScreenParametersChanged() {
        guard !isClosed else { return }
        if let screen = resolveTargetScreen(preferExisting: true) {
            let newDisplayID = screen.winInMacDisplayID
            let newFrame = screen.visibleFrame
            let newScale = screen.backingScaleFactor
            let changed = (newDisplayID != referenceDisplayID)
                || !newFrame.equalTo(referenceScreenFrame)
                || abs(newScale - referenceScale) > 0.01
            referenceDisplayID = newDisplayID
            referenceScreenFrame = newFrame
            referenceScale = newScale
            if changed {
                sessionController.requestResize(logicalSize: referenceScreenFrame.size, backingScale: referenceScale)
                reconcileWindows(sessionController.railWindows)
            }
        } else {
            reconcileWindows(sessionController.railWindows)
        }
    }

    public var menuBarStatusSummary: String {
        switch sessionController.sessionState {
        case .connecting:
            return "正在连接 RemoteApp…"
        case .reconnecting(let attempt, let max, _):
            return "重连中 (\(attempt)/\(max))"
        case .connected:
            let count = sessionController.railWindows.values.filter(\.isDockEligibleAppWindow).count
            if !sessionController.railReady {
                return "正在初始化通道…"
            }
            return count > 0 ? "\(count) 个运行中应用" : "已就绪"
        case .failed(let msg):
            return msg
        case .cannotRecover(let reason):
            return reason
        case .disconnected:
            return "已断开"
        }
    }

    public func startConnection(password: String) {
        if let screen = resolveTargetScreen(preferExisting: true) {
            referenceDisplayID = screen.winInMacDisplayID
            referenceScreenFrame = screen.visibleFrame
            referenceScale = screen.backingScaleFactor
        }

        sessionController.connect(
            password: password,
            initialLogicalSize: referenceScreenFrame.size,
            backingScale: referenceScale
        )
    }

    public func presentLauncherWindow() {
        guard !isClosed else { return }
        if let existing = launcherWindow {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let launcherView = RemoteAppLauncherSheet(
            profile: sessionController.profile,
            onLaunch: { [weak self] updatedProfile, selectedApp, rememberInHistory in
                guard let self else { return }
                self.closeLauncherWindow()
                if updatedProfile != self.sessionController.profile {
                    self.sessionController.updateProfileSettings(updatedProfile)
                }
                self.executeApp(selectedApp, rememberInHistory: rememberInHistory)
            },
            onProfileChanged: { [weak self] updatedProfile in
                self?.sessionController.updateProfileSettings(updatedProfile)
            },
            onCancel: { [weak self] in
                self?.closeLauncherWindow()
            }
        )

        let (win, del) = makeModalWindow(
            title: "启动 Windows 应用",
            rootView: launcherView,
            width: 500,
            height: 468
        ) { [weak self] in
            self?.launcherWindow = nil
            self?.launcherWindowDelegate = nil
        }
        launcherWindow = win
        launcherWindowDelegate = del
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    public func launchFromMenu(_ app: RemoteAppDefinition) {
        executeApp(app, rememberInHistory: true)
    }

    public func openControlCenter() {
        SessionWindowManager.shared.openControlCenter()
    }

    public func focusAllVisibleWindows() -> Bool {
        guard !isClosed else { return false }
        let liveWindows = windowControllers.values.filter { $0.window != nil }
        guard !liveWindows.isEmpty else { return false }

        NSApp.activate(ignoringOtherApps: true)
        var targetKey: RailNativeWindowController?
        for wc in liveWindows {
            guard let win = wc.window else { continue }
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            if win.isVisible {
                win.orderFront(nil)
            }
            if win.canBecomeKey && (targetKey == nil || !wc.isPopupOrToolWindow) {
                targetKey = wc
            }
        }
        if let targetKey, let win = targetKey.window {
            win.makeKeyAndOrderFront(nil)
            win.makeFirstResponder(targetKey.surfaceView)
        }
        return true
    }

    public func executeApp(_ app: RemoteAppDefinition, rememberInHistory: Bool = true) {
        let resolved = app.normalizedForExecution()
        let key = resolved.stableAppKey
        launchedApps[key] = resolved
        lastLaunchedAppKey = key
        enqueuePendingLaunch(resolved, rememberInHistory: rememberInHistory)

        if sessionController.sessionState.isConnected && sessionController.railReady {
            sessionController.executeRemoteApp(resolved)
            if sessionController.railExecError != nil, !pendingAppLaunches.isEmpty {
                pendingAppLaunches.removeLast()
            }
        } else {
            deferredAppsToExecute.append(resolved)
            switch sessionController.sessionState {
            case .disconnected, .failed, .cannotRecover:
                sessionController.reconnectNow()
            default:
                break
            }
        }
        focusMostRecentWindow()
    }

    public func launchAdditionalApp(_ app: RemoteAppDefinition, rememberInHistory: Bool = true) {
        executeApp(app, rememberInHistory: rememberInHistory)
    }

    internal func enqueuePendingLaunchForTesting(_ app: RemoteAppDefinition, rememberInHistory: Bool) {
        let resolved = app.normalizedForExecution()
        let key = resolved.stableAppKey
        launchedApps[key] = resolved
        lastLaunchedAppKey = key
        enqueuePendingLaunch(resolved, rememberInHistory: rememberInHistory)
    }

    private func enqueuePendingLaunch(_ app: RemoteAppDefinition, rememberInHistory: Bool) {
        pendingAppLaunches.append(PendingAppLaunch(app: app, shouldRemember: rememberInHistory))
        if pendingAppLaunches.count > 16 {
            pendingAppLaunches.removeFirst(pendingAppLaunches.count - 16)
        }
    }

    internal func handleRailExecResult(execResult: UInt16, exeOrFile: String) {
        guard !isClosed else { return }

        let matched: PendingAppLaunch?
        let trimmedExe = exeOrFile.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedExe.isEmpty,
           let idx = pendingAppLaunches.firstIndex(where: { pending in
               pending.app.program.caseInsensitiveCompare(trimmedExe) == .orderedSame
                   || RemoteAppDefinition.normalizeAppKey(program: trimmedExe) == pending.app.stableAppKey
           }) {
            matched = pendingAppLaunches.remove(at: idx)
        } else if !pendingAppLaunches.isEmpty {
            matched = pendingAppLaunches.removeFirst()
        } else {
            matched = nil
        }

        if execResult == 0 {
            if let matched, matched.shouldRemember {
                var updated = sessionController.profile
                updated.recordRemoteAppLaunch(matched.app)
                sessionController.updateProfileSettings(updated)
            }
        } else if let matched {
            let key = matched.app.stableAppKey
            if !windowAppKeys.values.contains(key) {
                launchedApps.removeValue(forKey: key)
                if lastLaunchedAppKey == key {
                    lastLaunchedAppKey = nil
                }
            }
        }
    }

    public func hasVisibleWindow(forAppKey appKey: String) -> Bool {
        sessionController.railWindows.values.contains { model in
            model.isDockEligibleAppWindow && resolvedAppKey(for: model) == appKey
        }
    }

    public func hasActiveOrPendingLaunch(forAppKey appKey: String) -> Bool {
        if hasVisibleWindow(forAppKey: appKey) {
            return true
        }
        return pendingAppLaunches.contains { $0.app.stableAppKey == appKey }
            || deferredAppsToExecute.contains { $0.stableAppKey == appKey }
    }

    public func focusApp(appKey: String, specificWindowId: UInt32?) {
        guard !isClosed else { return }
        if let specificWindowId {
            if sessionController.railWindows[specificWindowId]?.isMinimized == true {
                sessionController.restoreRailWindow(specificWindowId)
                sessionController.activateRailWindow(specificWindowId, enabled: true)
                return
            }
            if let wc = windowControllers[specificWindowId], let win = wc.window {
                if win.isMiniaturized {
                    win.deminiaturize(nil)
                }
                win.makeKeyAndOrderFront(nil)
                win.makeFirstResponder(wc.surfaceView)
                sessionController.activateRailWindow(specificWindowId, enabled: true)
                return
            }
        }

        let matchingIds = sessionController.railWindows.values
            .filter { $0.isDockEligibleAppWindow && resolvedAppKey(for: $0) == appKey }
            .map(\.windowId)
        for id in matchingIds {
            if sessionController.railWindows[id]?.isMinimized == true {
                sessionController.restoreRailWindow(id)
                sessionController.activateRailWindow(id, enabled: true)
                return
            }
            if let wc = windowControllers[id], let win = wc.window {
                if win.isMiniaturized {
                    win.deminiaturize(nil)
                }
                win.makeKeyAndOrderFront(nil)
                win.makeFirstResponder(wc.surfaceView)
                sessionController.activateRailWindow(id, enabled: true)
                return
            }
        }
        focusMostRecentWindow()
    }

    public func closeApp(appKey: String) {
        guard !isClosed else { return }
        let matchingIds = sessionController.railWindows.values
            .filter { $0.isDockEligibleAppWindow && resolvedAppKey(for: $0) == appKey }
            .map(\.windowId)
        for id in matchingIds {
            sessionController.closeRailWindow(id)
        }
    }

    public func focusSpecificWindow(_ windowId: UInt32) {
        guard !isClosed else { return }
        NSApp.activate(ignoringOtherApps: true)
        if sessionController.railWindows[windowId]?.isMinimized == true {
            sessionController.restoreRailWindow(windowId)
            sessionController.activateRailWindow(windowId, enabled: true)
            return
        }
        if let wc = windowControllers[windowId], let win = wc.window {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
            win.makeFirstResponder(wc.surfaceView)
        }
        sessionController.activateRailWindow(windowId, enabled: true)
    }

    public func focusMostRecentWindow() {
        for wc in windowControllers.values {
            if let win = wc.window, win.isVisible, win.canBecomeKey {
                win.makeKeyAndOrderFront(nil)
                win.makeFirstResponder(wc.surfaceView)
                return
            }
        }
    }

    public func closeAll(onTeardownComplete: (@MainActor @Sendable () -> Void)? = nil) {
        guard !isClosed else {
            onTeardownComplete?()
            return
        }
        isClosed = true

        if let observer = screenParamsObserver {
            NotificationCenter.default.removeObserver(observer)
            screenParamsObserver = nil
        }

        menuBarController?.invalidate()
        menuBarController = nil
        closeLauncherWindow()
        closeCertificateWindow()
        closePasswordWindow()
        closeExecErrorWindow()

        for wc in windowControllers.values {
            wc.surfaceView.resetMouseInsideState()
            wc.window?.delegate = nil
            wc.surfaceView.inputDelegate = nil
            wc.window?.orderOut(nil)
            wc.window?.close()
        }
        windowControllers.removeAll()
        visibleWindowCount = 0
        launchedApps.removeAll()
        lastLaunchedAppKey = nil
        pendingAppLaunches.removeAll()
        deferredAppsToExecute.removeAll()
        windowAppKeys.removeAll()
        windowAppIds.removeAll()
        windowIcons.removeAll()
        appIcons.removeAll()
        requestedAppIdWindows.removeAll()

        DockProxyManager.shared.terminateAllProxies(for: sessionController.profile.id)

        sessionController.onRailFrameDirty = nil
        sessionController.onRailWindowsUpdated = nil
        sessionController.onRailZOrderChanged = nil
        sessionController.onRailWindowIconUpdated = nil
        sessionController.onRailAppIdReceived = nil
        sessionController.onRailExecResult = nil
        sessionController.onRailShortcutMappingChanged = nil
        sessionController.onRailCursorUpdated = nil
        sessionController.onRailCapsLockSynced = nil
        cancellables.removeAll()

        sharedFramebuffer.reset()
        onClosed(sessionController.profile.id)
        sessionController.disconnectUserInitiated(onTeardownComplete: onTeardownComplete)
    }

    private func wireControllerCallbacks() {
        sessionController.onRailFrameDirty = { [weak self] in
            self?.handleFrameDirty()
        }
        sessionController.onRailWindowsUpdated = { [weak self] windows in
            self?.reconcileWindows(windows)
        }
        sessionController.onRailZOrderChanged = { [weak self] activeId, orderedIds in
            self?.applyZOrder(activeWindowId: activeId, orderedIds: orderedIds)
        }
        sessionController.onRailWindowIconUpdated = { [weak self] windowId, cgImage, isBig in
            self?.handleRailIconUpdated(windowId: windowId, image: cgImage, isBig: isBig)
        }
        sessionController.onRailAppIdReceived = { [weak self] windowId, appId in
            self?.handleRailAppIdReceived(windowId: windowId, appId: appId)
        }
        sessionController.onRailExecResult = { [weak self] execResult, _, exeOrFile in
            self?.handleRailExecResult(execResult: execResult, exeOrFile: exeOrFile)
        }
        sessionController.onRailShortcutMappingChanged = { [weak self] enabled in
            guard let self else { return }
            for wc in self.windowControllers.values {
                wc.surfaceView.shortcutMappingEnabled = enabled
            }
        }
        sessionController.onRailCursorUpdated = { [weak self] state in
            guard let self else { return }
            self.currentCursorState = state
            for wc in self.windowControllers.values {
                wc.surfaceView.updateRemoteCursor(state)
            }
        }
        sessionController.onRailCapsLockSynced = { [weak self] capsOn in
            self?.sharedShortcutTranslator.syncCapsLockState(capsOn)
        }
        sessionController.$remoteSize
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newSize in
                guard let self, newSize.width > 0, newSize.height > 0 else { return }
                self.lastSyncedDesktopSize = newSize
                self.reconcileWindows(self.sessionController.railWindows)
            }
            .store(in: &cancellables)
        sessionController.$pendingCertificateChallenge
            .receive(on: DispatchQueue.main)
            .sink { [weak self] challenge in
                self?.syncCertificateWindow(challenge: challenge)
            }
            .store(in: &cancellables)
        sessionController.$showingPasswordReentry
            .receive(on: DispatchQueue.main)
            .sink { [weak self] showing in
                self?.syncPasswordWindow(showing: showing)
            }
            .store(in: &cancellables)
        sessionController.$railExecError
            .receive(on: DispatchQueue.main)
            .sink { [weak self] error in
                self?.syncExecErrorWindow(error: error)
            }
            .store(in: &cancellables)
        sessionController.$railReady
            .receive(on: DispatchQueue.main)
            .sink { [weak self] ready in
                guard let self, !self.isClosed, ready else { return }
                self.flushDeferredApps()
            }
            .store(in: &cancellables)
    }

    private func flushDeferredApps() {
        guard sessionController.sessionState.isConnected, sessionController.railReady else { return }
        let queued = deferredAppsToExecute
        deferredAppsToExecute.removeAll()
        for app in queued {
            sessionController.executeRemoteApp(app)
        }
    }

    private func makeModalWindow<Content: View>(
        title: String,
        rootView: Content,
        width: CGFloat,
        height: CGFloat?,
        onClose: @escaping () -> Void
    ) -> (NSWindow, TransientModalWindowDelegate) {
        let hosting = NSHostingView(rootView: rootView)
        let targetHeight = height ?? max(160, hosting.fittingSize.height)
        let originX = referenceScreenFrame.midX - width / 2.0
        let originY = referenceScreenFrame.midY - targetHeight / 2.0
        let win = NSWindow(
            contentRect: NSRect(x: originX, y: originY, width: width, height: targetHeight),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        win.title = title
        win.isReleasedWhenClosed = false
        win.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        win.contentView = hosting
        let del = TransientModalWindowDelegate(onClose: onClose)
        win.delegate = del
        return (win, del)
    }

    private func closeLauncherWindow() {
        launcherWindowDelegate = nil
        launcherWindow?.delegate = nil
        launcherWindow?.close()
        launcherWindow = nil
    }

    private func closeCertificateWindow() {
        certificateWindowDelegate = nil
        certificateWindow?.delegate = nil
        certificateWindow?.close()
        certificateWindow = nil
    }

    private func closePasswordWindow() {
        passwordWindowDelegate = nil
        passwordWindow?.delegate = nil
        passwordWindow?.close()
        passwordWindow = nil
    }

    private func closeExecErrorWindow() {
        execErrorWindowDelegate = nil
        execErrorWindow?.delegate = nil
        execErrorWindow?.close()
        execErrorWindow = nil
    }

    private func syncCertificateWindow(challenge: CertificateChallenge?) {
        guard !isClosed, let challenge else {
            closeCertificateWindow()
            return
        }
        closeCertificateWindow()
        let certView = CertificateTrustSheet(
            challenge: challenge,
            onTrust: { [weak self] in
                self?.sessionController.resolveCertificateChallenge(trustAndSave: true)
            },
            onCancel: { [weak self] in
                self?.sessionController.resolveCertificateChallenge(trustAndSave: false)
            }
        )
        let (win, del) = makeModalWindow(
            title: "验证远端主机证书",
            rootView: certView,
            width: 500,
            height: nil
        ) { [weak self] in
            self?.certificateWindow = nil
            self?.certificateWindowDelegate = nil
            self?.sessionController.cancelPendingCertificateChallengeIfNeeded()
        }
        certificateWindow = win
        certificateWindowDelegate = del
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private func syncPasswordWindow(showing: Bool) {
        guard !isClosed, showing else {
            closePasswordWindow()
            return
        }
        if let existing = passwordWindow {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }
        let prompt = PasswordPromptSheet(
            profile: sessionController.profile,
            onSubmit: { [weak self] enteredPassword, shouldSave in
                self?.closePasswordWindow()
                self?.sessionController.updatePasswordAndReconnect(enteredPassword, saveToKeychain: shouldSave)
            },
            onCancel: { [weak self] in
                self?.closePasswordWindow()
                self?.sessionController.showingPasswordReentry = false
            }
        )
        let (win, del) = makeModalWindow(
            title: "输入连接密码",
            rootView: prompt,
            width: 390,
            height: nil
        ) { [weak self] in
            self?.passwordWindow = nil
            self?.passwordWindowDelegate = nil
            self?.sessionController.showingPasswordReentry = false
        }
        passwordWindow = win
        passwordWindowDelegate = del
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private func syncExecErrorWindow(error: RailExecError?) {
        guard !isClosed, let error else {
            closeExecErrorWindow()
            return
        }
        closeExecErrorWindow()
        let alertView = RailExecErrorModalView(
            execError: error,
            onClose: { [weak self] in
                self?.sessionController.clearRailExecError()
            }
        )
        let (win, del) = makeModalWindow(
            title: "RemoteApp 启动提示",
            rootView: alertView,
            width: 520,
            height: nil
        ) { [weak self] in
            self?.execErrorWindow = nil
            self?.execErrorWindowDelegate = nil
            self?.sessionController.clearRailExecError()
        }
        execErrorWindow = win
        execErrorWindowDelegate = del
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }

    private func handleFrameDirty() {
        guard !isClosed else { return }
        if let result = sharedFramebuffer.uploadPendingFrame(from: sessionController.activeRDPSessionPointer) {
            if sharedFramebuffer.remoteDesktopSize.width > 0 && sharedFramebuffer.remoteDesktopSize.height > 0 {
                if sharedFramebuffer.remoteDesktopSize != lastSyncedDesktopSize {
                    lastSyncedDesktopSize = sharedFramebuffer.remoteDesktopSize
                    reconcileWindows(sessionController.railWindows)
                }
            }
            for wc in windowControllers.values where wc.window?.isVisible == true {
                if result.fullRefresh || wc.surfaceView.remoteWindowRect.intersects(result.dirtyRect) {
                    wc.surfaceView.markSharedFrameDirty()
                }
            }
        }
    }

    private func effectiveDesktopSize() -> CGSize {
        if sharedFramebuffer.remoteDesktopSize.width > 0 && sharedFramebuffer.remoteDesktopSize.height > 0 {
            return sharedFramebuffer.remoteDesktopSize
        }
        if sessionController.remoteSize.width > 0 && sessionController.remoteSize.height > 0 {
            return sessionController.remoteSize
        }
        let normalized = CoordinateMapper.normalizeRemoteDimensions(
            logicalSize: referenceScreenFrame.size,
            backingScaleFactor: referenceScale,
            retinaEnabled: sessionController.profile.retinaEnabled
        )
        return CGSize(width: normalized.width, height: normalized.height)
    }

    private func reconcileWindows(_ windows: [UInt32: RailWindowModel]) {
        guard !isClosed else { return }
        let desktopSize = effectiveDesktopSize()

        let existingIds = Set(windowControllers.keys)
        let incomingIds = Set(windows.keys)
        for removedId in existingIds.subtracting(incomingIds) {
            windowAppKeys.removeValue(forKey: removedId)
            windowAppIds.removeValue(forKey: removedId)
            windowIcons.removeValue(forKey: removedId)
            requestedAppIdWindows.remove(removedId)
            if let wc = windowControllers.removeValue(forKey: removedId) {
                wc.window?.orderOut(nil)
                wc.surfaceView.resetMouseInsideState()
                wc.window?.delegate = nil
                wc.surfaceView.inputDelegate = nil
                wc.window?.close()
            }
        }

        for (id, model) in windows {
            if let wc = windowControllers[id] {
                wc.apply(
                    model: model,
                    desktopSize: desktopSize,
                    screenVisibleFrame: referenceScreenFrame
                )
            } else if model.isVisibleOnMac {
                let wc = RailNativeWindowController(
                    model: model,
                    sharedFramebuffer: sharedFramebuffer,
                    shortcutTranslator: sharedShortcutTranslator,
                    shortcutMappingEnabled: sessionController.profile.shortcutMappingEnabled,
                    inputDelegate: self,
                    shouldOrderFrontWithoutActivating: { [weak self] in
                        guard let self else { return true }
                        return !NSApp.isActive || self.isModalWindowKey
                    },
                    onBecameKey: { [weak self] winId, suppressActivateEcho in
                        guard let self, !self.isClosed else { return }
                        SessionWindowManager.shared.setFocused(profileID: self.sessionController.profile.id)
                        self.sessionController.syncKeyboardLockState()
                        self.sessionController.syncClipboardFromMacIfNeeded()
                        if !suppressActivateEcho {
                            self.sessionController.activateRailWindow(winId, enabled: true)
                        }
                    },
                    onResignedKey: { [weak self] resignedWindowId in
                        guard let self, !self.isClosed else { return }
                        DispatchQueue.main.async { [weak self] in
                            guard let self, !self.isClosed else { return }
                            let keyWin = NSApp.keyWindow
                            let stillInsideRail = self.windowControllers.values.contains { $0.window === keyWin }
                            if !stillInsideRail {
                                SessionWindowManager.shared.clearFocusIfMatching(profileID: self.sessionController.profile.id)
                                self.sessionController.releaseAllStuckKeys()
                                self.sessionController.activateRailWindow(resignedWindowId, enabled: false)
                            }
                        }
                    },
                    onCommandClose: { [weak self] winId in
                        self?.sessionController.closeRailWindow(winId)
                    }
                )
                wc.surfaceView.updateRemoteCursor(currentCursorState)
                windowControllers[id] = wc
                wc.apply(
                    model: model,
                    desktopSize: desktopSize,
                    screenVisibleFrame: referenceScreenFrame
                )
            }
        }

        // Attach child/owned popups smoothly above their owner when visible.
        for (id, model) in windows where model.isVisibleOnMac && model.ownerWindowId != 0 {
            if let childWin = windowControllers[id]?.window,
               let ownerWin = windowControllers[model.ownerWindowId]?.window,
               ownerWin.isVisible {
                childWin.order(.above, relativeTo: ownerWin.windowNumber)
            }
        }
        for modalWin in modalWindows {
            modalWin.orderFront(nil)
        }

        visibleWindowCount = windowControllers.values.filter { $0.window?.isVisible == true }.count
        if visibleWindowCount > 0 && sharedFramebuffer.texture == nil {
            handleFrameDirty()
        }

        for model in windows.values where model.isDockEligibleAppWindow {
            if !requestedAppIdWindows.contains(model.windowId), sessionController.railReady {
                requestedAppIdWindows.insert(model.windowId)
                sessionController.requestRailAppId(model.windowId)
            }
            _ = resolvedAppKey(for: model)
        }
        syncDockApps()
    }

    private func shouldPreferIcon(_ candidate: CGImage, isBig: Bool, over existing: (image: CGImage, isBig: Bool)) -> Bool {
        if candidate === existing.image {
            return false
        }
        if isBig != existing.isBig {
            return isBig
        }
        return candidate.width * candidate.height > existing.image.width * existing.image.height
    }

    private func handleRailIconUpdated(windowId: UInt32, image: CGImage, isBig: Bool) {
        guard !isClosed else { return }
        if let existing = windowIcons[windowId], !shouldPreferIcon(image, isBig: isBig, over: existing) {
            return
        }
        windowIcons[windowId] = (image, isBig)

        let appKey: String
        if let model = sessionController.railWindows[windowId] {
            if model.isDockEligibleAppWindow {
                appKey = resolvedAppKey(for: model)
            } else if model.ownerWindowId != 0,
                      let ownerModel = sessionController.railWindows[model.ownerWindowId],
                      ownerModel.isDockEligibleAppWindow {
                appKey = resolvedAppKey(for: ownerModel)
            } else {
                // Keep icon in windowIcons only until this window is confirmed Dock-eligible.
                return
            }
        } else {
            return
        }

        if let existingAppIcon = appIcons[appKey],
           !shouldPreferIcon(image, isBig: isBig, over: (existingAppIcon.image, existingAppIcon.isBig)) {
            return
        }
        let nextRev = (appIcons[appKey]?.revision ?? 0) + 1
        appIcons[appKey] = (image, isBig, nextRev)
        syncDockApps()
    }

    private func handleRailAppIdReceived(windowId: UInt32, appId: String) {
        guard !isClosed else { return }
        windowAppIds[windowId] = appId
        let derivedKey = deriveAppKey(fromAppId: appId)
        windowAppKeys[windowId] = derivedKey
        if launchedApps[derivedKey] == nil {
            let modelTitle = sessionController.railWindows[windowId]?.title ?? ""
            let displayName = RemoteAppDefinition.derivedDisplayName(fromTitle: modelTitle, fallbackProgram: appId)
            launchedApps[derivedKey] = RemoteAppDefinition(
                name: displayName,
                program: appId
            ).normalizedForExecution()
        }
        if let model = sessionController.railWindows[windowId],
           model.isDockEligibleAppWindow,
           let wIcon = windowIcons[windowId] {
            let existing = appIcons[derivedKey]
            if existing == nil || shouldPreferIcon(wIcon.image, isBig: wIcon.isBig, over: (existing!.image, existing!.isBig)) {
                let nextRev = (existing?.revision ?? 0) + 1
                appIcons[derivedKey] = (wIcon.image, wIcon.isBig, nextRev)
            }
        }
        syncDockApps()
    }

    private func deriveAppKey(fromAppId appId: String) -> String {
        let exactKey = RemoteAppDefinition.normalizeAppKey(program: appId)
        if launchedApps[exactKey] != nil {
            return exactKey
        }
        let lowerAppId = appId.lowercased()
        let baseName = exactKey
        let baseStem = baseName.hasSuffix(".exe") ? String(baseName.dropLast(4)) : baseName
        let sortedKeys = launchedApps.keys.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }
        for existingKey in sortedKeys {
            let stem = existingKey.hasSuffix(".exe") ? String(existingKey.dropLast(4)) : existingKey
            guard !stem.isEmpty else { continue }
            if baseStem == stem || lowerAppId == stem {
                return existingKey
            }
            if lowerAppId.range(of: "(?:^|[\\\\/_!\\.])\(NSRegularExpression.escapedPattern(for: stem))(?:$|\\.exe|[\\\\/_!])", options: .regularExpression) != nil {
                return existingKey
            }
        }
        return exactKey
    }

    private func resolvedAppKey(for model: RailWindowModel) -> String {
        if let appId = windowAppIds[model.windowId] {
            let key = deriveAppKey(fromAppId: appId)
            windowAppKeys[model.windowId] = key
            return key
        }
        if let cached = windowAppKeys[model.windowId] {
            return cached
        }
        if model.ownerWindowId != 0, let ownerKey = windowAppKeys[model.ownerWindowId] {
            windowAppKeys[model.windowId] = ownerKey
            return ownerKey
        }
        let lowerTitle = model.title.lowercased()
        for (key, def) in launchedApps {
            if !def.name.isEmpty && lowerTitle.contains(def.name.lowercased()) {
                windowAppKeys[model.windowId] = key
                return key
            }
        }
        let fallbackKey = lastLaunchedAppKey ?? "remoteapp"
        windowAppKeys[model.windowId] = fallbackKey
        return fallbackKey
    }

    private func syncDockApps() {
        guard !isClosed else { return }
        let eligible = sessionController.railWindows.values.filter(\.isDockEligibleAppWindow)
        var grouped: [String: [RailWindowModel]] = [:]
        for model in eligible {
            let key = resolvedAppKey(for: model)
            grouped[key, default: []].append(model)
        }

        var snapshots: [DockAppSnapshot] = []
        for (key, models) in grouped {
            let sorted = models.sorted { $0.windowId < $1.windowId }
            let appDef = launchedApps[key] ?? RemoteAppDefinition(
                name: RemoteAppDefinition.derivedDisplayName(
                    fromTitle: sorted.first?.title ?? "",
                    fallbackProgram: key
                ),
                program: key
            )
            var bestIcon = appIcons[key].map { (image: $0.image, isBig: $0.isBig) }
            var iconUpdated = false
            for m in sorted {
                if let wIcon = windowIcons[m.windowId] {
                    if bestIcon == nil || shouldPreferIcon(wIcon.image, isBig: wIcon.isBig, over: bestIcon!) {
                        bestIcon = wIcon
                        iconUpdated = true
                    }
                }
            }
            if iconUpdated, let bestIcon {
                let nextRev = (appIcons[key]?.revision ?? 0) + 1
                appIcons[key] = (bestIcon.image, bestIcon.isBig, nextRev)
            }
            let finalIconInfo = appIcons[key]
            let winItems = sorted.map { ($0.windowId, $0.title) }
            snapshots.append(
                DockAppSnapshot(
                    profileID: sessionController.profile.id,
                    app: appDef,
                    windows: winItems,
                    icon: finalIconInfo?.image,
                    iconRevision: finalIconInfo?.revision ?? 0
                )
            )
        }

        DockProxyManager.shared.syncRunningApps(for: sessionController.profile, apps: snapshots)
    }

    private func applyZOrder(activeWindowId: UInt32, orderedIds: [UInt32]) {
        guard !isClosed, NSApp.isActive else { return }
        if !isModalWindowKey {
            for id in orderedIds.reversed() {
                if let win = windowControllers[id]?.window, win.isVisible {
                    win.orderFront(nil)
                }
            }
            if activeWindowId != 0,
               !orderedIds.contains(activeWindowId),
               let wc = windowControllers[activeWindowId],
               let win = wc.window,
               win.isVisible,
               win.canBecomeKey {
                win.orderFront(nil)
            }
            for (id, model) in sessionController.railWindows where model.isVisibleOnMac && model.ownerWindowId != 0 {
                if let childWin = windowControllers[id]?.window,
                   childWin.isVisible,
                   let ownerWin = windowControllers[model.ownerWindowId]?.window,
                   ownerWin.isVisible {
                    childWin.order(.above, relativeTo: ownerWin.windowNumber)
                }
            }
        }
        for modalWin in modalWindows {
            modalWin.orderFront(nil)
        }
    }
}

extension RailSessionCoordinator: MetalRailSurfaceViewDelegate {
    public func railSurfaceView(_ view: MetalRailSurfaceView, sendScancodeEvents events: [RDPKeyEvent]) {
        sessionController.sendScancodeEvents(events)
    }

    public func railSurfaceView(_ view: MetalRailSurfaceView, sendMouseFlags flags: UInt16, x: UInt16, y: UInt16) {
        sessionController.sendMouse(flags: flags, x: x, y: y)
    }

    public func railSurfaceView(_ view: MetalRailSurfaceView, sendExtendedMouseFlags flags: UInt16, x: UInt16, y: UInt16) {
        sessionController.sendExtendedMouse(flags: flags, x: x, y: y)
    }

    public func railSurfaceView(_ view: MetalRailSurfaceView, sendWheelFlags flags: UInt16, x: UInt16, y: UInt16) {
        sessionController.sendWheel(flags: flags, x: x, y: y)
    }

    public func railSurfaceView(_ view: MetalRailSurfaceView, didDropFiles urls: [URL], at remotePoint: (x: UInt16, y: UInt16)?) {
        sessionController.handleDroppedMacFiles(urls, at: remotePoint)
    }
}

private struct RailExecErrorModalView: View {
    let execError: RailExecError
    let onClose: () -> Void

    @State private var copiedFixCommand = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("无法启动远端 Windows 应用")
                        .font(.headline)
                    Text(execError.message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let cmd = execError.powershellFixCommand {
                VStack(alignment: .leading, spacing: 8) {
                    Text("请在 Windows PowerShell 中执行以下命令：")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(cmd)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    HStack {
                        Button(copiedFixCommand ? "已复制命令" : "复制命令") {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(cmd, forType: .string)
                            copiedFixCommand = true
                        }
                        .buttonStyle(.bordered)
                        Spacer()
                    }
                }
            }

            HStack {
                Spacer()
                Button("知道了") {
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
