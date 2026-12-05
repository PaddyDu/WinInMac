import AppKit
import Combine
import SwiftUI

public enum ActiveSessionMode: Equatable {
    case none
    case desktop
    case remoteApp
}

@MainActor
public final class SessionWindowManager: ObservableObject {
    public static let shared = SessionWindowManager()

    @Published public private(set) var activeControllers: [UUID: RemoteSessionWindowController] = [:]
    @Published public private(set) var activeRailCoordinators: [UUID: RailSessionCoordinator] = [:]
    @Published public private(set) var sessionStates: [UUID: SessionState] = [:]
    @Published public private(set) var thumbnailRevision: Int = 0
    @Published public private(set) var focusedProfileID: UUID?
    private var stateCancellables: [UUID: AnyCancellable] = [:]
    private var changeCancellables: [UUID: AnyCancellable] = [:]

    public var focusedController: RDPSessionController? {
        focusedSessionController
    }

    public var focusedSessionController: RDPSessionController? {
        if let focusedProfileID {
            if let wc = activeControllers[focusedProfileID] {
                return wc.sessionController
            }
            if let rail = activeRailCoordinators[focusedProfileID] {
                return rail.sessionController
            }
        }
        guard let keyWindow = NSApp.keyWindow,
              let wc = keyWindow.windowController as? RemoteSessionWindowController else {
            return nil
        }
        return wc.sessionController
    }

    public var focusedRailCoordinator: RailSessionCoordinator? {
        if let focusedProfileID, let rail = activeRailCoordinators[focusedProfileID] {
            return rail
        }
        return activeRailCoordinators.values.first
    }

    public func setFocused(profileID: UUID?) {
        guard focusedProfileID != profileID else { return }
        focusedProfileID = profileID
    }

    public func clearFocusIfMatching(profileID: UUID) {
        if focusedProfileID == profileID {
            focusedProfileID = nil
        }
    }

    public func syncUpdatedProfile(_ updated: ConnectionProfile, updatedPassword: String? = nil) {
        activeControllers[updated.id]?.sessionController.updateProfileSettings(updated, updatedPassword: updatedPassword)
        activeRailCoordinators[updated.id]?.sessionController.updateProfileSettings(updated, updatedPassword: updatedPassword)
    }

    public func activeMode(for profileID: UUID) -> ActiveSessionMode {
        if activeControllers[profileID] != nil {
            return .desktop
        }
        if activeRailCoordinators[profileID] != nil {
            return .remoteApp
        }
        return .none
    }

    public func activeSessionPassword(for profileID: UUID) -> String? {
        activeControllers[profileID]?.sessionController.inMemoryPasswordForModeSwitch
            ?? activeRailCoordinators[profileID]?.sessionController.inMemoryPasswordForModeSwitch
    }

    public func focusDesktop(for profileID: UUID) -> Bool {
        guard let existing = activeControllers[profileID] else { return false }
        if !activeRailCoordinators.isEmpty {
            _ = disconnectAllRemoteApps()
        }
        existing.focusWindow()
        return true
    }

    @discardableResult
    public func disconnectAllRemoteApps(onAllTeardownsComplete: (@MainActor @Sendable () -> Void)? = nil) -> Bool {
        DockProxyHostBridge.shared.pendingPasswordLaunch = nil
        let coordinators = Array(activeRailCoordinators.values)
        DockProxyManager.shared.terminateAllProxies(immediately: true)

        guard !coordinators.isEmpty else {
            onAllTeardownsComplete?()
            return false
        }

        @MainActor
        final class RemainingGate {
            var remaining: Int
            let onComplete: (@MainActor @Sendable () -> Void)?

            init(count: Int, onComplete: (@MainActor @Sendable () -> Void)?) {
                self.remaining = count
                self.onComplete = onComplete
            }

            func completeOne() {
                remaining -= 1
                if remaining == 0 {
                    onComplete?()
                }
            }
        }

        let gate = RemainingGate(count: coordinators.count, onComplete: onAllTeardownsComplete)
        for coordinator in coordinators {
            coordinator.closeAll {
                gate.completeOne()
            }
        }
        return true
    }

    public func focusRemoteApp(for profileID: UUID) -> Bool {
        guard let rail = activeRailCoordinators[profileID] else { return false }
        return rail.focusAllVisibleWindows()
    }

    public func switchRailToDesktop(profileID: UUID) {
        guard let rail = activeRailCoordinators[profileID] else { return }
        let profile = rail.sessionController.profile
        let onProfileUpdated = rail.onProfileUpdated
        var resolvedPassword = rail.sessionController.inMemoryPasswordForModeSwitch
        if resolvedPassword == nil && profile.savePassword {
            resolvedPassword = try? KeychainStore.shared.loadPassword(for: profile.id)
        }
        if let password = resolvedPassword, !password.isEmpty {
            openOrFocus(profile: profile, password: password, onProfileUpdated: onProfileUpdated)
        } else {
            rail.openControlCenter()
        }
    }

    public func switchFocusedRailToDesktop() {
        if let focusedProfileID, activeRailCoordinators[focusedProfileID] != nil {
            switchRailToDesktop(profileID: focusedProfileID)
            return
        }
        if let firstProfileID = activeRailCoordinators.keys.first {
            switchRailToDesktop(profileID: firstProfileID)
        }
    }

    private func runAfterTeardown(
        _ waitForTeardown: (@escaping @MainActor @Sendable () -> Void) -> Void,
        timeoutSeconds: TimeInterval = 0.35,
        then action: @escaping @MainActor () -> Void
    ) {
        @MainActor
        final class OnceGate {
            var fired = false
            var timeoutItem: DispatchWorkItem?
            func fire(_ block: () -> Void) {
                guard !fired else { return }
                fired = true
                timeoutItem?.cancel()
                timeoutItem = nil
                block()
            }
        }

        let gate = OnceGate()
        let timeoutItem = DispatchWorkItem {
            Task { @MainActor in
                gate.fire(action)
            }
        }
        gate.timeoutItem = timeoutItem
        DispatchQueue.main.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)

        waitForTeardown {
            gate.fire(action)
        }
    }

    public func openOrFocus(
        profile: ConnectionProfile,
        password: String,
        onProfileUpdated: @escaping (ConnectionProfile) -> Void
    ) {
        if let existing = activeControllers[profile.id] {
            _ = disconnectAllRemoteApps()
            existing.focusWindow()
            return
        }

        var completed = false
        var pendingContinuation: (@MainActor @Sendable () -> Void)?
        let hadActiveRemoteApps = disconnectAllRemoteApps {
            completed = true
            let cont = pendingContinuation
            pendingContinuation = nil
            cont?()
        }
        let teardownWaiter: ((@escaping @MainActor @Sendable () -> Void) -> Void)? = hadActiveRemoteApps ? { cont in
            if completed {
                cont()
            } else {
                pendingContinuation = cont
            }
        } : nil

        let controller = RDPSessionController(
            profile: profile,
            onProfileUpdated: onProfileUpdated
        )
        if teardownWaiter != nil {
            controller.prepareForDeferredConnect()
        }
        observeSession(controller: controller, for: profile.id)

        weak var createdController: RemoteSessionWindowController?
        let windowController = RemoteSessionWindowController(
            sessionController: controller,
            onProfileUpdated: onProfileUpdated,
            onWindowClosed: { [weak self] closedId in
                guard let self else { return }
                if let createdController, self.activeControllers[closedId] === createdController {
                    self.activeControllers.removeValue(forKey: closedId)
                } else if createdController == nil {
                    self.activeControllers.removeValue(forKey: closedId)
                }
                self.cleanupObservationsIfIdle(for: closedId)
            }
        )
        createdController = windowController
        activeControllers[profile.id] = windowController
        sessionStates[profile.id] = controller.sessionState
        focusedProfileID = profile.id
        windowController.focusWindow()

        if let teardownWaiter {
            runAfterTeardown(teardownWaiter, timeoutSeconds: 1.5) { [weak self, weak windowController] in
                guard let self,
                      let windowController,
                      !windowController.isClosed,
                      self.activeControllers[profile.id] === windowController else {
                    return
                }
                windowController.startInitialConnection(password: password)
            }
        } else {
            windowController.startInitialConnection(password: password)
        }
    }

    public func openRemoteApp(
        profile: ConnectionProfile,
        password: String,
        app: RemoteAppDefinition,
        rememberInHistory: Bool = true,
        onProfileUpdated: @escaping (ConnectionProfile) -> Void
    ) {
        let resolvedApp = app.normalizedForExecution()
        if let existingRail = activeRailCoordinators[profile.id] {
            existingRail.executeApp(resolvedApp, rememberInHistory: rememberInHistory)
            return
        }

        var teardownWaiter: ((@escaping @MainActor @Sendable () -> Void) -> Void)?
        if let existingDesktop = activeControllers[profile.id] {
            var completed = false
            var pendingContinuation: (@MainActor @Sendable () -> Void)?
            existingDesktop.forceCloseAndDisconnect {
                completed = true
                let cont = pendingContinuation
                pendingContinuation = nil
                cont?()
            }
            teardownWaiter = { cont in
                if completed {
                    cont()
                } else {
                    pendingContinuation = cont
                }
            }
        }

        weak var createdCoordinator: RailSessionCoordinator?
        let coordinator = RailSessionCoordinator(
            profile: profile,
            initialApp: resolvedApp,
            rememberInitialApp: rememberInHistory,
            onProfileUpdated: onProfileUpdated,
            onClosed: { [weak self] closedId in
                guard let self else { return }
                if let createdCoordinator, self.activeRailCoordinators[closedId] === createdCoordinator {
                    self.activeRailCoordinators.removeValue(forKey: closedId)
                } else if createdCoordinator == nil {
                    self.activeRailCoordinators.removeValue(forKey: closedId)
                }
                self.cleanupObservationsIfIdle(for: closedId)
            }
        )
        createdCoordinator = coordinator
        if teardownWaiter != nil {
            coordinator.sessionController.prepareForDeferredConnect()
        }
        observeSession(controller: coordinator.sessionController, for: profile.id)
        activeRailCoordinators[profile.id] = coordinator
        sessionStates[profile.id] = coordinator.sessionController.sessionState
        focusedProfileID = profile.id

        if let teardownWaiter {
            runAfterTeardown(teardownWaiter, timeoutSeconds: 1.5) { [weak self, weak coordinator] in
                guard let self,
                      let coordinator,
                      self.activeRailCoordinators[profile.id] === coordinator else {
                    return
                }
                coordinator.startConnection(password: password)
            }
        } else {
            coordinator.startConnection(password: password)
        }
    }

    private func observeSession(controller: RDPSessionController, for profileID: UUID) {
        stateCancellables[profileID] = controller.$sessionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                self?.sessionStates[profileID] = state
            }
        changeCancellables[profileID] = controller.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if self.focusedProfileID == profileID || self.focusedRailCoordinator?.sessionController === controller {
                    self.objectWillChange.send()
                }
            }
    }

    private func cleanupObservationsIfIdle(for profileID: UUID) {
        guard activeControllers[profileID] == nil, activeRailCoordinators[profileID] == nil else {
            return
        }
        sessionStates.removeValue(forKey: profileID)
        stateCancellables.removeValue(forKey: profileID)
        changeCancellables.removeValue(forKey: profileID)
        clearFocusIfMatching(profileID: profileID)
    }

    public func status(for profileID: UUID) -> SessionState? {
        sessionStates[profileID]
    }

    public func disconnect(for profileID: UUID) {
        activeControllers[profileID]?.forceCloseAndDisconnect()
        activeRailCoordinators[profileID]?.closeAll()
    }

    public func closeWindow(for profileID: UUID, captureThumbnail: Bool = true) {
        activeControllers[profileID]?.forceCloseAndDisconnect(captureThumbnail: captureThumbnail)
        activeRailCoordinators[profileID]?.closeAll()
    }

    public func notifyThumbnailUpdated() {
        thumbnailRevision &+= 1
    }

    @discardableResult
    internal func createAndRegisterRailCoordinatorForTesting(
        profile: ConnectionProfile,
        app: RemoteAppDefinition
    ) -> RailSessionCoordinator {
        weak var createdCoordinator: RailSessionCoordinator?
        let coordinator = RailSessionCoordinator(
            profile: profile,
            initialApp: app,
            onProfileUpdated: { _ in },
            onClosed: { [weak self] closedId in
                guard let self else { return }
                if let createdCoordinator, self.activeRailCoordinators[closedId] === createdCoordinator {
                    self.activeRailCoordinators.removeValue(forKey: closedId)
                } else if createdCoordinator == nil {
                    self.activeRailCoordinators.removeValue(forKey: closedId)
                }
                self.cleanupObservationsIfIdle(for: closedId)
            }
        )
        createdCoordinator = coordinator
        observeSession(controller: coordinator.sessionController, for: profile.id)
        activeRailCoordinators[profile.id] = coordinator
        sessionStates[profile.id] = coordinator.sessionController.sessionState
        return coordinator
    }

    @discardableResult
    internal func createAndRegisterDesktopControllerForTesting(
        profile: ConnectionProfile
    ) -> RemoteSessionWindowController {
        let session = RDPSessionController(profile: profile, onProfileUpdated: { _ in })
        weak var createdController: RemoteSessionWindowController?
        let windowController = RemoteSessionWindowController(
            sessionController: session,
            onProfileUpdated: { _ in },
            onWindowClosed: { [weak self] closedId in
                guard let self else { return }
                if let createdController, self.activeControllers[closedId] === createdController {
                    self.activeControllers.removeValue(forKey: closedId)
                } else if createdController == nil {
                    self.activeControllers.removeValue(forKey: closedId)
                }
                self.cleanupObservationsIfIdle(for: closedId)
            }
        )
        createdController = windowController
        observeSession(controller: session, for: profile.id)
        activeControllers[profile.id] = windowController
        sessionStates[profile.id] = session.sessionState
        return windowController
    }
}

@MainActor
public final class RemoteSessionWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate {
    private enum ToolbarID {
        static let coherence = NSToolbarItem.Identifier("wininmac.toolbar.coherence")
        static let shortcuts = NSToolbarItem.Identifier("wininmac.toolbar.shortcuts")
        static let clipboard = NSToolbarItem.Identifier("wininmac.toolbar.clipboard")
        static let keysMenu = NSToolbarItem.Identifier("wininmac.toolbar.keysMenu")
        static let fitResolution = NSToolbarItem.Identifier("wininmac.toolbar.fitResolution")
    }

    public let sessionController: RDPSessionController
    private let desktopView: MetalDesktopView
    private let onProfileUpdated: (ConnectionProfile) -> Void
    private let onWindowClosed: (UUID) -> Void
    private var cancellables = Set<AnyCancellable>()
    private var hasNotifiedClosed = false
    private var frameSaveWorkItem: DispatchWorkItem?
    private weak var launcherSheetWindow: NSWindow?
    private weak var shortcutsToolbarButton: NSButton?
    private weak var clipboardToolbarButton: NSButton?

    public var isClosed: Bool { hasNotifiedClosed }

    public init(
        sessionController: RDPSessionController,
        onProfileUpdated: @escaping (ConnectionProfile) -> Void = { _ in },
        onWindowClosed: @escaping (UUID) -> Void
    ) {
        self.sessionController = sessionController
        self.onProfileUpdated = onProfileUpdated
        self.onWindowClosed = onWindowClosed

        let initialRect = Self.validatedInitialFrame(from: sessionController.profile.savedWindowFrame)
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        self.desktopView = MetalDesktopView(frame: NSRect(origin: .zero, size: initialRect.size))

        let window = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = sessionController.profile.displayName
        window.subtitle = sessionController.profile.hostDisplay
        window.minSize = NSSize(width: 640, height: 420)
        window.collectionBehavior = [.fullScreenPrimary]
        window.toolbarStyle = .unifiedCompact
        window.backgroundColor = NSColor(calibratedRed: 0.06, green: 0.07, blue: 0.09, alpha: 1.0)
        if let restoredFrame = Self.validatedInitialFrame(from: sessionController.profile.savedWindowFrame) {
            window.setFrame(restoredFrame, display: false)
        } else {
            window.center()
        }

        super.init(window: window)
        window.delegate = self

        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("WinInMac.DesktopToolbar"))
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        window.toolbar = toolbar

        desktopView.shortcutMappingEnabled = sessionController.profile.shortcutMappingEnabled
        desktopView.inputDelegate = self
        sessionController.desktopView = desktopView

        setupContentHierarchy(in: window)
        observeState()
        refreshToolbarStates()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func focusWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let win = window {
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            showWindow(nil)
            win.makeKeyAndOrderFront(nil)
            win.makeFirstResponder(desktopView)
        }
    }

    public func forceCloseAndDisconnect(
        captureThumbnail: Bool = true,
        onTeardownComplete: (@MainActor @Sendable () -> Void)? = nil
    ) {
        if captureThumbnail {
            persistWindowFrameNow()
        } else {
            frameSaveWorkItem?.cancel()
            frameSaveWorkItem = nil
        }
        if let window {
            for sheet in window.sheets {
                window.endSheet(sheet)
            }
            window.delegate = nil
            window.orderOut(nil)
            window.close()
        }
        guard !hasNotifiedClosed else {
            onTeardownComplete?()
            return
        }
        hasNotifiedClosed = true
        onWindowClosed(sessionController.profile.id)
        sessionController.disconnectUserInitiated(
            captureThumbnail: captureThumbnail,
            onTeardownComplete: onTeardownComplete
        )
    }

    public func startInitialConnection(password: String) {
        let scale = window?.backingScaleFactor ?? 2.0
        let size = desktopView.bounds.size
        sessionController.connect(password: password, initialLogicalSize: size, backingScale: scale)
        window?.makeFirstResponder(desktopView)
    }

    private func setupContentHierarchy(in window: NSWindow) {
        let container = NSView(frame: window.contentRect(forFrameRect: window.frame))
        container.autoresizingMask = [.width, .height]

        desktopView.frame = container.bounds
        desktopView.autoresizingMask = [.width, .height]
        container.addSubview(desktopView)

        let overlayView = PassThroughHostingView(
            rootView: SessionOverlayView(
                controller: sessionController,
                onCloseWindow: { [weak self] in
                    self?.window?.performClose(nil)
                }
            )
        )
        overlayView.frame = container.bounds
        overlayView.autoresizingMask = [.width, .height]
        container.addSubview(overlayView)

        window.contentView = container
    }

    private func observeState() {
        Publishers.CombineLatest3(
            sessionController.$sessionState,
            sessionController.$profile,
            sessionController.$remoteSize
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] state, profile, remoteSize in
            guard let self, let window = self.window else { return }
            window.title = profile.displayName
            switch state {
            case .disconnected:
                window.subtitle = "\(profile.hostDisplay) · 已断开"
            case .connecting:
                window.subtitle = "\(profile.hostDisplay) · 连接中"
            case .connected(let displayMode, _):
                var parts: [String] = [profile.hostDisplay]
                if remoteSize.width > 0 && remoteSize.height > 0 {
                    parts.append("\(Int(remoteSize.width))×\(Int(remoteSize.height))")
                }
                if !profile.audioEnabled {
                    parts.append("静音")
                }
                if displayMode == .scaledFallback {
                    parts.append("缩放显示")
                }
                window.subtitle = parts.joined(separator: " · ")
                window.makeFirstResponder(self.desktopView)
            case .reconnecting(let attempt, let maxAttempts, _):
                window.subtitle = "重连中 (\(attempt)/\(maxAttempts))"
            case .cannotRecover:
                window.subtitle = "无法恢复原会话"
            case .failed:
                window.subtitle = "连接失败"
            }
            self.refreshToolbarStates()
        }
        .store(in: &cancellables)
    }

    // MARK: - NSToolbarDelegate & Actions

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .flexibleSpace,
            ToolbarID.coherence,
            ToolbarID.shortcuts,
            ToolbarID.clipboard,
            ToolbarID.keysMenu,
            ToolbarID.fitResolution
        ]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case ToolbarID.coherence:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let button = makeToolbarButton(
                symbol: "macwindow.on.rectangle",
                accessibility: "独立应用窗口",
                action: #selector(handleCoherenceToolbar)
            )
            item.view = button
            item.label = "融合模式"
            item.toolTip = "切换到独立应用窗口模式 (RemoteApp)"
            return item

        case ToolbarID.shortcuts:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let button = makeToolbarButton(
                symbol: "command",
                accessibility: "Mac 快捷键映射",
                action: #selector(handleToggleShortcutsToolbar)
            )
            shortcutsToolbarButton = button
            item.view = button
            item.label = "Mac 快捷键"
            refreshToolbarStates()
            return item

        case ToolbarID.clipboard:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let button = makeToolbarButton(
                symbol: "doc.on.clipboard",
                accessibility: "双向剪贴板",
                action: #selector(handleToggleClipboardToolbar)
            )
            clipboardToolbarButton = button
            item.view = button
            item.label = "剪贴板"
            refreshToolbarStates()
            return item

        case ToolbarID.keysMenu:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: "发送 Windows 按键")
            item.label = "特殊按键"
            item.toolTip = "发送 Windows 组合键"
            item.showsIndicator = false
            item.menu = buildKeysMenu()
            return item

        case ToolbarID.fitResolution:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let button = makeToolbarButton(
                symbol: "arrow.up.left.and.arrow.down.right",
                accessibility: "适应窗口分辨率",
                action: #selector(handleFitResolutionToolbar)
            )
            item.view = button
            item.label = "适应分辨率"
            item.toolTip = "立即同步桌面分辨率到当前窗口大小"
            return item

        default:
            return nil
        }
    }

    private func makeToolbarButton(symbol: String, accessibility: String, action: Selector) -> NSButton {
        let button = NSButton()
        button.bezelStyle = .texturedRounded
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibility)
        button.imagePosition = .imageOnly
        button.target = self
        button.action = action
        button.frame = NSRect(x: 0, y: 0, width: 32, height: 24)
        return button
    }

    private func buildKeysMenu() -> NSMenu {
        let menu = NSMenu()
        let items: [(String, Selector)] = [
            ("发送 Ctrl+Alt+Del", #selector(handleSendCtrlAltDel)),
            ("发送 Win 键", #selector(handleSendWinKey)),
            ("发送 Alt+Tab", #selector(handleSendAltTab)),
            ("发送 Alt+F4", #selector(handleSendAltF4)),
            ("发送 PrintScreen", #selector(handleSendPrintScreen))
        ]
        for (title, sel) in items {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let releaseItem = NSMenuItem(title: "释放所有卡住按键", action: #selector(handleReleaseStuckKeys), keyEquivalent: "")
        releaseItem.target = self
        menu.addItem(releaseItem)
        return menu
    }

    private func refreshToolbarStates() {
        let profile = sessionController.profile
        if let btn = shortcutsToolbarButton {
            btn.contentTintColor = profile.shortcutMappingEnabled ? .controlAccentColor : .secondaryLabelColor
            btn.toolTip = profile.shortcutMappingEnabled
                ? "Mac 快捷键映射已开启（点击关闭）"
                : "Mac 快捷键映射已关闭（点击开启）"
        }
        if let btn = clipboardToolbarButton {
            btn.contentTintColor = profile.clipboardEnabled ? .controlAccentColor : .secondaryLabelColor
            btn.toolTip = profile.clipboardEnabled
                ? "双向剪贴板已开启（点击关闭）"
                : "双向剪贴板已关闭（点击开启）"
        }
    }

    @objc private func handleCoherenceToolbar() {
        presentRemoteAppLauncherSheet()
    }

    @objc private func handleToggleShortcutsToolbar() {
        sessionController.toggleShortcutMapping()
    }

    @objc private func handleToggleClipboardToolbar() {
        sessionController.toggleClipboard()
    }

    @objc private func handleFitResolutionToolbar() {
        sessionController.fitToWindowNow()
    }

    @objc private func handleSendCtrlAltDel() {
        sessionController.sendCtrlAltDel()
    }

    @objc private func handleSendWinKey() {
        sessionController.sendWindowsKey()
    }

    @objc private func handleSendAltTab() {
        sessionController.sendAltTab()
    }

    @objc private func handleSendAltF4() {
        sessionController.sendAltF4()
    }

    @objc private func handleSendPrintScreen() {
        sessionController.sendPrintScreen()
    }

    @objc private func handleReleaseStuckKeys() {
        sessionController.releaseAllStuckKeys()
    }

    public func presentRemoteAppLauncherSheet() {
        guard let hostWindow = window, launcherSheetWindow == nil else { return }

        let sheetView = RemoteAppLauncherSheet(
            profile: sessionController.profile,
            onLaunch: { [weak self] updatedProfile, selectedApp, rememberInHistory in
                guard let self else { return }
                if let sheet = self.launcherSheetWindow {
                    hostWindow.endSheet(sheet)
                    self.launcherSheetWindow = nil
                }
                if updatedProfile != self.sessionController.profile {
                    self.sessionController.updateProfileSettings(updatedProfile)
                }
                let password = self.sessionController.inMemoryPasswordForModeSwitch
                    ?? (updatedProfile.savePassword ? (try? KeychainStore.shared.loadPassword(for: updatedProfile.id)) : nil)
                    ?? ""
                guard !password.isEmpty else { return }
                SessionWindowManager.shared.openRemoteApp(
                    profile: updatedProfile,
                    password: password,
                    app: selectedApp,
                    rememberInHistory: rememberInHistory,
                    onProfileUpdated: self.onProfileUpdated
                )
            },
            onProfileChanged: { [weak self] updatedProfile in
                self?.sessionController.updateProfileSettings(updatedProfile)
            },
            onCancel: { [weak self] in
                guard let self, let sheet = self.launcherSheetWindow else { return }
                hostWindow.endSheet(sheet)
                self.launcherSheetWindow = nil
            }
        )

        let hosting = NSHostingController(rootView: sheetView)
        let sheetWindow = NSWindow(contentViewController: hosting)
        sheetWindow.styleMask = [.titled]
        sheetWindow.setContentSize(NSSize(width: 500, height: 468))
        launcherSheetWindow = sheetWindow
        hostWindow.beginSheet(sheetWindow) { [weak self] _ in
            self?.launcherSheetWindow = nil
        }
    }

    private static func validatedInitialFrame(from saved: WindowFrameRect?) -> NSRect? {
        guard let saved, saved.width >= 640, saved.height >= 420 else { return nil }
        let candidate = NSRect(x: saved.x, y: saved.y, width: saved.width, height: saved.height)
        let isVisibleOnAnyScreen = NSScreen.screens.contains { screen in
            let overlap = screen.visibleFrame.intersection(candidate)
            return overlap.width >= 120 && overlap.height >= 80
        }
        return isVisibleOnAnyScreen ? candidate : nil
    }

    private func scheduleWindowFramePersistence() {
        frameSaveWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.persistWindowFrameNow()
        }
        frameSaveWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    private func persistWindowFrameNow() {
        frameSaveWorkItem?.cancel()
        frameSaveWorkItem = nil
        guard !hasNotifiedClosed,
              let win = window,
              !win.styleMask.contains(.fullScreen),
              !win.isMiniaturized,
              win.frame.width >= 640,
              win.frame.height >= 420 else {
            return
        }
        let rect = WindowFrameRect(
            x: Double(win.frame.origin.x.rounded()),
            y: Double(win.frame.origin.y.rounded()),
            width: Double(win.frame.size.width.rounded()),
            height: Double(win.frame.size.height.rounded())
        )
        sessionController.updateSavedWindowFrame(rect)
    }

    // MARK: - NSWindowDelegate

    public func windowDidResize(_ notification: Notification) {
        guard window?.inLiveResize == false else { return }
        let scale = window?.backingScaleFactor ?? 2.0
        sessionController.requestResize(logicalSize: desktopView.bounds.size, backingScale: scale)
    }

    public func windowDidEndLiveResize(_ notification: Notification) {
        persistWindowFrameNow()
        let scale = window?.backingScaleFactor ?? 2.0
        sessionController.requestResize(logicalSize: desktopView.bounds.size, backingScale: scale)
    }

    public func windowDidMove(_ notification: Notification) {
        scheduleWindowFramePersistence()
    }

    public func windowDidEnterFullScreen(_ notification: Notification) {
        let scale = window?.backingScaleFactor ?? 2.0
        sessionController.requestResize(logicalSize: desktopView.bounds.size, backingScale: scale)
    }

    public func windowDidExitFullScreen(_ notification: Notification) {
        let scale = window?.backingScaleFactor ?? 2.0
        sessionController.requestResize(logicalSize: desktopView.bounds.size, backingScale: scale)
    }

    public func windowDidChangeBackingProperties(_ notification: Notification) {
        let scale = window?.backingScaleFactor ?? 2.0
        sessionController.requestResize(logicalSize: desktopView.bounds.size, backingScale: scale)
    }

    public func windowDidResignKey(_ notification: Notification) {
        SessionWindowManager.shared.clearFocusIfMatching(profileID: sessionController.profile.id)
        sessionController.releaseAllStuckKeys()
        sessionController.captureThumbnailIfConnected(force: false)
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        SessionWindowManager.shared.setFocused(profileID: sessionController.profile.id)
        sessionController.syncKeyboardLockState()
        sessionController.syncClipboardFromMacIfNeeded()
        window?.makeFirstResponder(desktopView)
    }

    public func windowWillClose(_ notification: Notification) {
        persistWindowFrameNow()
        guard !hasNotifiedClosed else { return }
        hasNotifiedClosed = true
        sessionController.disconnectUserInitiated()
        onWindowClosed(sessionController.profile.id)
    }
}

extension RemoteSessionWindowController: MetalDesktopViewDelegate {
    public func desktopView(_ view: MetalDesktopView, handleKeyAction action: KeyAction) {
        if case .handled(let events) = action {
            sessionController.sendScancodeEvents(events)
        }
    }

    public func desktopView(_ view: MetalDesktopView, sendScancodeEvents events: [RDPKeyEvent]) {
        sessionController.sendScancodeEvents(events)
    }

    public func desktopView(_ view: MetalDesktopView, sendMouseFlags flags: UInt16, x: UInt16, y: UInt16) {
        sessionController.sendMouse(flags: flags, x: x, y: y)
    }

    public func desktopView(_ view: MetalDesktopView, sendExtendedMouseFlags flags: UInt16, x: UInt16, y: UInt16) {
        sessionController.sendExtendedMouse(flags: flags, x: x, y: y)
    }

    public func desktopView(_ view: MetalDesktopView, sendWheelFlags flags: UInt16, x: UInt16, y: UInt16) {
        sessionController.sendWheel(flags: flags, x: x, y: y)
    }

    public func desktopView(_ view: MetalDesktopView, didDropFiles urls: [URL], at remotePoint: (x: UInt16, y: UInt16)?) {
        sessionController.handleDroppedMacFiles(urls, at: remotePoint)
    }
}

/// Allows mouse and scroll events to reach MetalDesktopView directly when no interactive SwiftUI overlay control is hit.
private final class PassThroughHostingView<Content: View>: NSHostingView<Content> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return (hit === self) ? nil : hit
    }
}
