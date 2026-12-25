import AppKit
import Combine
import SwiftUI

public enum ActiveSessionMode: Equatable {
    case none
    case desktop
    case remoteApp
}

public enum DesktopActivationPolicy {
    public static func shouldHideControlCenterForFullScreen(
        controlCenterVisible: Bool,
        controlCenterMiniaturized: Bool,
        controlCenterHasSheet: Bool,
        screenCount: Int,
        sameScreen: Bool
    ) -> Bool {
        guard controlCenterVisible,
              !controlCenterMiniaturized,
              !controlCenterHasSheet else {
            return false
        }
        return screenCount <= 1 || sameScreen
    }

    public static func shouldRestoreDesktopOnActivate(
        hasValidDesktopCandidate: Bool,
        suppressRestore: Bool,
        isDirectClickOnControlCenter: Bool
    ) -> Bool {
        hasValidDesktopCandidate && !suppressRestore && !isDirectClickOnControlCenter
    }

    public static func sanitizedControlCenterCollectionBehavior(
        _ current: NSWindow.CollectionBehavior
    ) -> NSWindow.CollectionBehavior {
        var next = current
        next.remove([.fullScreenPrimary, .fullScreenAuxiliary, .fullScreenAllowsTiling])
        next.insert(.fullScreenNone)
        return next
    }

    public static func fullScreenPresentationOptions(
        proposed: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        var next = proposed
        next.remove([.hideDock, .hideMenuBar])
        next.insert([.fullScreen, .autoHideDock, .autoHideMenuBar, .autoHideToolbar])
        return next
    }
}

public enum DesktopDisplayPolicy {
    public struct ClampedMonitorLayout: Equatable {
        public let requestedWidth: Int
        public let requestedHeight: Int
        public let sentWidth: Int
        public let sentHeight: Int
        public let scaleFactor: Int

        public init(
            requestedWidth: Int,
            requestedHeight: Int,
            sentWidth: Int,
            sentHeight: Int,
            scaleFactor: Int
        ) {
            self.requestedWidth = requestedWidth
            self.requestedHeight = requestedHeight
            self.sentWidth = sentWidth
            self.sentHeight = sentHeight
            self.scaleFactor = scaleFactor
        }
    }

    public static func shouldSendMonitorLayout(
        force: Bool,
        requestedWidth: Int,
        requestedHeight: Int,
        requestedScaleFactor: Int,
        currentRemoteSize: CGSize,
        appliedScaleFactor: Int,
        lastClampedLayout: ClampedMonitorLayout?
    ) -> Bool {
        if force {
            return true
        }
        if Int(currentRemoteSize.width) == requestedWidth,
           Int(currentRemoteSize.height) == requestedHeight,
           appliedScaleFactor == requestedScaleFactor {
            return false
        }
        if let clamped = lastClampedLayout,
           clamped.requestedWidth == requestedWidth,
           clamped.requestedHeight == requestedHeight,
           clamped.scaleFactor == requestedScaleFactor,
           Int(currentRemoteSize.width) == clamped.sentWidth,
           Int(currentRemoteSize.height) == clamped.sentHeight,
           appliedScaleFactor == clamped.scaleFactor {
            return false
        }
        return true
    }

    public static func validatedWindowFrame(
        saved: WindowFrameRect?,
        screenVisibleFrames: [CGRect],
        minSize: CGSize = CGSize(width: 640, height: 420)
    ) -> CGRect? {
        guard let saved,
              saved.width >= minSize.width,
              saved.height >= minSize.height,
              !screenVisibleFrames.isEmpty else {
            return nil
        }
        let candidate = CGRect(x: saved.x, y: saved.y, width: saved.width, height: saved.height)
        var bestFrame: CGRect?
        var bestArea: CGFloat = 0
        for visible in screenVisibleFrames {
            let overlap = visible.intersection(candidate)
            guard !overlap.isNull, overlap.width >= 120, overlap.height >= 80 else { continue }
            let area = overlap.width * overlap.height
            if area > bestArea {
                bestArea = area
                bestFrame = visible
            }
        }
        guard let targetVisible = bestFrame else { return nil }

        let minW = min(minSize.width, targetVisible.width)
        let minH = min(minSize.height, targetVisible.height)
        let clampedW = max(minW, min(candidate.width, targetVisible.width))
        let clampedH = max(minH, min(candidate.height, targetVisible.height))

        let clampedX = min(max(candidate.origin.x, targetVisible.minX), targetVisible.maxX - clampedW)
        let clampedY = min(max(candidate.origin.y, targetVisible.minY), targetVisible.maxY - clampedH)

        return CGRect(
            x: clampedX.rounded(),
            y: clampedY.rounded(),
            width: clampedW.rounded(),
            height: clampedH.rounded()
        )
    }
}

extension NSScreen {
    var winInMacDisplayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map {
            CGDirectDisplayID($0.uint32Value)
        }
    }

    static func isSameDisplay(_ lhs: NSScreen?, _ rhs: NSScreen?) -> Bool {
        guard let lhs, let rhs else { return false }
        if let lId = lhs.winInMacDisplayID, let rId = rhs.winInMacDisplayID {
            return lId == rId
        }
        return lhs == rhs
    }
}

@MainActor
public final class SessionWindowManager: ObservableObject {
    public static let shared = SessionWindowManager()

    @Published public private(set) var activeControllers: [UUID: RemoteSessionWindowController] = [:]
    @Published public private(set) var activeRailCoordinators: [UUID: RailSessionCoordinator] = [:]
    @Published public private(set) var sessionStates: [UUID: SessionState] = [:]
    @Published public private(set) var thumbnailRevision: Int = 0
    @Published public private(set) var focusedProfileID: UUID?
    private var lastActiveClipboardProfileID: UUID?
    private var lastRemoteClipboardWriteChangeCount: Int?
    private var lastRemoteClipboardWriteProfileID: UUID?
    private var stateCancellables: [UUID: AnyCancellable] = [:]
    private var changeCancellables: [UUID: AnyCancellable] = [:]

    private weak var controlCenterWindow: NSWindow?
    private weak var lastKeyDesktopController: RemoteSessionWindowController?
    private weak var desktopToRestoreOnActivate: RemoteSessionWindowController?
    private var isAppCurrentlyActive: Bool = true
    private var didHideControlCenterForFullScreen: Bool = false
    private var suppressNextActivationRestore: Bool = false
    private var isRestoringDesktopOnActivate: Bool = false
    private var openControlCenterWindowAction: (() -> Void)?
    nonisolated(unsafe) private var windowBecomeKeyObserver: NSObjectProtocol?
    nonisolated(unsafe) private var screenParametersObserver: NSObjectProtocol?
    nonisolated(unsafe) private var pendingSpaceChangeObserver: NSObjectProtocol?
    private var pendingControlCenterRestoreWorkItem: DispatchWorkItem?

    public init() {
        windowBecomeKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let keyWindow = notification.object as? NSWindow
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.isAppCurrentlyActive, !self.isRestoringDesktopOnActivate else { return }
                if let keyWindow {
                    let isDesktopOrOwnedSheet = (keyWindow.windowController is RemoteSessionWindowController)
                        || (keyWindow.sheetParent?.windowController is RemoteSessionWindowController)
                    if !isDesktopOrOwnedSheet {
                        self.lastKeyDesktopController = nil
                    }
                }
            }
        }
        screenParametersObserver = NotificationCenter.default.addObserver(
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
        pendingControlCenterRestoreWorkItem?.cancel()
        if let windowBecomeKeyObserver {
            NotificationCenter.default.removeObserver(windowBecomeKeyObserver)
        }
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
        if let pendingSpaceChangeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(pendingSpaceChangeObserver)
        }
    }

    private func configureControlCenterWindow(_ window: NSWindow) {
        window.titleVisibility = .hidden
        if !window.styleMask.contains(.fullScreen) {
            window.collectionBehavior = DesktopActivationPolicy.sanitizedControlCenterCollectionBehavior(
                window.collectionBehavior
            )
        }
    }

    private func cancelPendingControlCenterRestore() {
        pendingControlCenterRestoreWorkItem?.cancel()
        pendingControlCenterRestoreWorkItem = nil
        if let observer = pendingSpaceChangeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            pendingSpaceChangeObserver = nil
        }
    }

    private func handleScreenParametersChanged() {
        for controller in activeControllers.values where !controller.isClosed {
            controller.handleScreenParametersChanged()
        }
        guard didHideControlCenterForFullScreen else { return }
        guard let ccWin = resolveControlCenterWindow() else {
            didHideControlCenterForFullScreen = false
            return
        }
        let ccScreen = ccWin.screen ?? NSScreen.screens.first(where: { $0.frame.intersects(ccWin.frame) })
        guard !hasFullScreenDesktop(on: ccScreen) else { return }
        didHideControlCenterForFullScreen = false
        configureControlCenterWindow(ccWin)
        guard !ccWin.isVisible else { return }
        ccWin.orderBack(nil)
    }

    public func registerOpenControlCenterAction(_ action: @escaping () -> Void) {
        openControlCenterWindowAction = action
    }

    public func registerControlCenterWindow(_ window: NSWindow?) {
        guard let window else { return }
        configureControlCenterWindow(window)
        controlCenterWindow = window
    }

    private func resolveControlCenterWindow() -> NSWindow? {
        if let controlCenterWindow {
            return controlCenterWindow
        }
        return NSApp.windows.first { win in
            win.title == "WinInMac" &&
            !(win.windowController is RemoteSessionWindowController) &&
            !win.className.contains("RailNativeWindow")
        }
    }

    public func suppressNextDesktopActivationRestore() {
        desktopToRestoreOnActivate = nil
        if !isAppCurrentlyActive {
            suppressNextActivationRestore = true
        }
    }

    public func openControlCenter() {
        cancelPendingControlCenterRestore()
        suppressNextActivationRestore = !isAppCurrentlyActive
        didHideControlCenterForFullScreen = false
        lastKeyDesktopController = nil
        desktopToRestoreOnActivate = nil
        NSApp.activate(ignoringOtherApps: true)
        if let win = resolveControlCenterWindow() {
            configureControlCenterWindow(win)
            if win.styleMask.contains(.fullScreen) {
                win.toggleFullScreen(nil)
            }
            if win.isMiniaturized {
                win.deminiaturize(nil)
            }
            win.makeKeyAndOrderFront(nil)
            if !win.isVisible {
                openControlCenterWindowAction?()
            }
        } else {
            openControlCenterWindowAction?()
        }
    }

    public var focusedDesktopController: RemoteSessionWindowController? {
        if let focusedProfileID, let wc = activeControllers[focusedProfileID], !wc.isClosed {
            return wc
        }
        if let keyWC = NSApp.keyWindow?.windowController as? RemoteSessionWindowController, !keyWC.isClosed {
            return keyWC
        }
        if let last = lastKeyDesktopController, !last.isClosed {
            return last
        }
        return nil
    }

    public var isFocusedDesktopFullScreen: Bool {
        focusedDesktopController?.isInFullScreen == true
    }

    public var hasAnyFullScreenDesktop: Bool {
        activeControllers.values.contains { !$0.isClosed && $0.isInFullScreen }
    }

    private func hasFullScreenDesktop(on screen: NSScreen?) -> Bool {
        if NSScreen.screens.count <= 1 {
            return hasAnyFullScreenDesktop
        }
        guard let screen else { return hasAnyFullScreenDesktop }
        return activeControllers.values.contains {
            !$0.isClosed && $0.isInFullScreen && NSScreen.isSameDisplay($0.window?.screen, screen)
        }
    }

    public func toggleFocusedDesktopFullScreen() {
        focusedDesktopController?.toggleFullScreen()
    }

    public func disconnectFocusedSession() {
        if let focusedProfileID {
            if let rail = activeRailCoordinators[focusedProfileID] {
                rail.closeAll()
                return
            }
            if let desktop = activeControllers[focusedProfileID] {
                desktop.sessionController.disconnectUserInitiated()
                return
            }
        }
        if let rail = focusedRailCoordinator {
            rail.closeAll()
        } else if let desktop = focusedDesktopController {
            desktop.sessionController.disconnectUserInitiated()
        }
    }

    public func noteDesktopWindowDidBecomeKey(_ controller: RemoteSessionWindowController) {
        lastKeyDesktopController = controller
        suppressNextActivationRestore = false
        setFocused(profileID: controller.sessionController.profile.id)
        objectWillChange.send()
    }

    public func noteDesktopDidEnterFullScreen(_ controller: RemoteSessionWindowController) {
        cancelPendingControlCenterRestore()
        lastKeyDesktopController = controller
        suppressNextActivationRestore = false
        objectWillChange.send()
        guard let ccWin = resolveControlCenterWindow() else { return }
        configureControlCenterWindow(ccWin)
        let ccScreen = ccWin.screen ?? NSScreen.screens.first(where: { $0.frame.intersects(ccWin.frame) })
        let sameScreen = NSScreen.isSameDisplay(ccScreen, controller.window?.screen)
        if DesktopActivationPolicy.shouldHideControlCenterForFullScreen(
            controlCenterVisible: ccWin.isVisible,
            controlCenterMiniaturized: ccWin.isMiniaturized,
            controlCenterHasSheet: !ccWin.sheets.isEmpty,
            screenCount: NSScreen.screens.count,
            sameScreen: sameScreen
        ) {
            ccWin.orderOut(nil)
            didHideControlCenterForFullScreen = true
        }
    }

    public func noteDesktopDidExitFullScreen(_ controller: RemoteSessionWindowController) {
        cancelPendingControlCenterRestore()
        objectWillChange.send()
        guard didHideControlCenterForFullScreen else { return }
        guard let ccWin = resolveControlCenterWindow() else {
            didHideControlCenterForFullScreen = false
            return
        }
        let ccScreen = ccWin.screen ?? NSScreen.screens.first(where: { $0.frame.intersects(ccWin.frame) })
        guard !hasFullScreenDesktop(on: ccScreen) else { return }
        didHideControlCenterForFullScreen = false
        configureControlCenterWindow(ccWin)
        guard !ccWin.isVisible else { return }
        if let desktopWin = controller.window {
            ccWin.order(.below, relativeTo: desktopWin.windowNumber)
        } else {
            ccWin.orderBack(nil)
        }
    }

    public func noteDesktopDidClose(
        _ controller: RemoteSessionWindowController,
        bringControlCenterToFrontIfIdle: Bool,
        wasFullScreen: Bool? = nil
    ) {
        let closedFromFullScreen = wasFullScreen ?? controller.isInFullScreen
        if lastKeyDesktopController === controller {
            lastKeyDesktopController = nil
        }
        if desktopToRestoreOnActivate === controller {
            desktopToRestoreOnActivate = nil
        }
        let shouldRestoreControlCenter = didHideControlCenterForFullScreen || (
            bringControlCenterToFrontIfIdle &&
            activeControllers.isEmpty &&
            activeRailCoordinators.isEmpty &&
            resolveControlCenterWindow()?.isVisible != true
        )
        guard shouldRestoreControlCenter else { return }
        if closedFromFullScreen {
            scheduleControlCenterRestoreAfterFullScreenClose(bringToFrontIfIdle: bringControlCenterToFrontIfIdle)
        } else {
            restoreControlCenterAfterCloseIfNeeded(bringToFrontIfIdle: bringControlCenterToFrontIfIdle)
        }
    }

    private func scheduleControlCenterRestoreAfterFullScreenClose(bringToFrontIfIdle: Bool) {
        cancelPendingControlCenterRestore()
        let fireRestore: @MainActor () -> Void = { [weak self] in
            guard let self else { return }
            self.cancelPendingControlCenterRestore()
            self.restoreControlCenterAfterCloseIfNeeded(bringToFrontIfIdle: bringToFrontIfIdle)
        }
        pendingSpaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    fireRestore()
                }
            }
        }
        let fallback = DispatchWorkItem {
            Task { @MainActor in
                fireRestore()
            }
        }
        pendingControlCenterRestoreWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55, execute: fallback)
    }

    private func restoreControlCenterAfterCloseIfNeeded(bringToFrontIfIdle: Bool) {
        let shouldBringToFront = bringToFrontIfIdle && activeControllers.isEmpty && activeRailCoordinators.isEmpty
        guard didHideControlCenterForFullScreen || shouldBringToFront else { return }

        guard let ccWin = resolveControlCenterWindow() else {
            didHideControlCenterForFullScreen = false
            if shouldBringToFront {
                NSApp.activate(ignoringOtherApps: true)
                openControlCenterWindowAction?()
            }
            return
        }
        let ccScreen = ccWin.screen ?? NSScreen.screens.first(where: { $0.frame.intersects(ccWin.frame) })
        guard !hasFullScreenDesktop(on: ccScreen) else { return }
        didHideControlCenterForFullScreen = false
        configureControlCenterWindow(ccWin)
        if ccWin.styleMask.contains(.fullScreen) {
            ccWin.toggleFullScreen(nil)
        }
        if ccWin.isMiniaturized && shouldBringToFront {
            ccWin.deminiaturize(nil)
        }
        if shouldBringToFront {
            NSApp.activate(ignoringOtherApps: true)
            ccWin.makeKeyAndOrderFront(nil)
            if !ccWin.isVisible {
                openControlCenterWindowAction?()
            }
        } else if !ccWin.isVisible {
            ccWin.orderBack(nil)
        }
    }

    public func handleApplicationWillResignActive() {
        isAppCurrentlyActive = false
        let keyController = (NSApp.keyWindow?.windowController as? RemoteSessionWindowController)
            ?? (NSApp.keyWindow?.sheetParent?.windowController as? RemoteSessionWindowController)
        let candidate = keyController ?? lastKeyDesktopController
        if let wc = candidate,
           !wc.isClosed,
           let win = wc.window,
           win.isVisible,
           !win.isMiniaturized {
            desktopToRestoreOnActivate = wc
        } else {
            desktopToRestoreOnActivate = nil
        }
    }

    public func handleApplicationDidBecomeActive() {
        let candidate = desktopToRestoreOnActivate
        desktopToRestoreOnActivate = nil
        let suppress = suppressNextActivationRestore
        suppressNextActivationRestore = false
        isAppCurrentlyActive = true

        let clickedOtherWindow = candidate?.window.flatMap { directClickedOtherWinInMacWindow(excluding: $0) }
        let hasValidDesktop: Bool = {
            guard let wc = candidate,
                  !wc.isClosed,
                  let win = wc.window,
                  win.isVisible,
                  !win.isMiniaturized else {
                return false
            }
            return true
        }()

        guard DesktopActivationPolicy.shouldRestoreDesktopOnActivate(
            hasValidDesktopCandidate: hasValidDesktop,
            suppressRestore: suppress,
            isDirectClickOnControlCenter: clickedOtherWindow != nil
        ),
        let target = candidate,
        let targetWin = target.window else {
            if let clickedOtherWindow {
                if let clickedDesktop = (clickedOtherWindow.windowController as? RemoteSessionWindowController)
                    ?? (clickedOtherWindow.sheetParent?.windowController as? RemoteSessionWindowController) {
                    lastKeyDesktopController = clickedDesktop
                } else {
                    lastKeyDesktopController = nil
                }
            }
            return
        }

        lastKeyDesktopController = target
        if NSApp.keyWindow !== targetWin || !targetWin.isOnActiveSpace {
            isRestoringDesktopOnActivate = true
            targetWin.makeKeyAndOrderFront(nil)
            target.focusDesktopSurface()
            DispatchQueue.main.async { [weak self, weak target, weak targetWin] in
                defer {
                    self?.isRestoringDesktopOnActivate = false
                }
                guard let self,
                      let target,
                      let targetWin,
                      !target.isClosed,
                      targetWin.isVisible,
                      !targetWin.isMiniaturized else {
                    return
                }
                if NSApp.keyWindow !== targetWin || !targetWin.isOnActiveSpace {
                    targetWin.makeKeyAndOrderFront(nil)
                }
                target.focusDesktopSurface()
            }
        }
    }

    public func handleApplicationReopen(hasVisibleWindows: Bool) -> Bool {
        if let last = lastKeyDesktopController,
           !last.isClosed,
           let win = last.window,
           win.isVisible,
           !win.isMiniaturized {
            let ccVisible = resolveControlCenterWindow()?.isVisible == true
            if last.isInFullScreen || !ccVisible {
                last.focusWindow()
                return false
            }
        }
        if let fullScreenDesktop = activeControllers.values.first(where: {
            !$0.isClosed && $0.isInFullScreen && $0.window?.isVisible == true && $0.window?.isMiniaturized == false
        }) {
            fullScreenDesktop.focusWindow()
            return false
        }
        if !hasVisibleWindows {
            let hadWindow = resolveControlCenterWindow() != nil
            openControlCenter()
            return !hadWindow && openControlCenterWindowAction == nil
        }
        return true
    }

    private func directClickedOtherWinInMacWindow(excluding targetWin: NSWindow) -> NSWindow? {
        let event = NSApp.currentEvent
        let mouseDownTypes: [NSEvent.EventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let event, mouseDownTypes.contains(event.type), let evtWin = event.window {
            if evtWin !== targetWin && evtWin.sheetParent !== targetWin {
                return evtWin
            }
            return nil
        }

        let hasPointerActivity = NSEvent.pressedMouseButtons != 0
            || (event.map { mouseDownTypes.contains($0.type) } ?? false)
        guard hasPointerActivity else { return nil }

        let topNumber = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        guard topNumber > 0,
              let topWin = NSApp.window(withWindowNumber: topNumber),
              topWin !== targetWin,
              topWin.sheetParent !== targetWin else {
            return nil
        }
        return topWin
    }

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
        if let profileID {
            lastActiveClipboardProfileID = profileID
        }
        guard focusedProfileID != profileID else { return }
        focusedProfileID = profileID
    }

    public func clearFocusIfMatching(profileID: UUID) {
        if focusedProfileID == profileID {
            focusedProfileID = nil
        }
    }

    public func connectedClipboardProfileIDs() -> Set<UUID> {
        var ids = Set<UUID>()
        for (id, wc) in activeControllers where !wc.isClosed {
            if wc.sessionController.sessionState.isConnected && wc.sessionController.profile.clipboardEnabled {
                ids.insert(id)
            }
        }
        for (id, rail) in activeRailCoordinators {
            if rail.sessionController.sessionState.isConnected && rail.sessionController.profile.clipboardEnabled {
                ids.insert(id)
            }
        }
        return ids
    }

    public func isDesignatedClipboardOwner(for profileID: UUID) -> Bool {
        let connected = connectedClipboardProfileIDs()
        // Standalone controllers not registered in SessionWindowManager stay allowed.
        guard connected.contains(profileID) else { return true }
        return ClipboardPasteboardCoordinator.isDesignatedClipboardOwner(
            profileID: profileID,
            focusedProfileID: focusedProfileID,
            connectedClipboardProfileIDs: connected,
            lastActiveClipboardProfileID: lastActiveClipboardProfileID
        )
    }

    public func recordRemoteClipboardWrite(changeCount: Int, by profileID: UUID) {
        lastRemoteClipboardWriteChangeCount = changeCount
        lastRemoteClipboardWriteProfileID = profileID
        lastActiveClipboardProfileID = profileID
    }

    public func isPasteboardChangeOwnedByAnotherSession(_ changeCount: Int, for profileID: UUID) -> Bool {
        ClipboardPasteboardCoordinator.isChangeOwnedByAnotherSession(
            pasteboardChangeCount: changeCount,
            profileID: profileID,
            lastRemoteWriteChangeCount: lastRemoteClipboardWriteChangeCount,
            lastRemoteWriteProfileID: lastRemoteClipboardWriteProfileID
        )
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

    public func disconnectAllSessionsForUpdate() {
        _ = disconnectAllRemoteApps()
        for controller in Array(activeControllers.values) {
            controller.forceCloseAndDisconnect(captureThumbnail: false)
        }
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
        cancelPendingControlCenterRestore()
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
        if lastActiveClipboardProfileID == profileID {
            lastActiveClipboardProfileID = nil
        }
        if lastRemoteClipboardWriteProfileID == profileID {
            lastRemoteClipboardWriteProfileID = nil
            lastRemoteClipboardWriteChangeCount = nil
        }
    }

    public func status(for profileID: UUID) -> SessionState? {
        sessionStates[profileID]
    }

    public func activeSessionController(for profileID: UUID) -> (controller: RDPSessionController, mode: ActiveSessionMode)? {
        if let wc = activeControllers[profileID], !wc.isClosed {
            return (wc.sessionController, .desktop)
        }
        if let rail = activeRailCoordinators[profileID] {
            return (rail.sessionController, .remoteApp)
        }
        return nil
    }

    public func allActiveSessionSummaries() -> [IPCSessionSummary] {
        var result: [IPCSessionSummary] = []
        for (profileID, wc) in activeControllers where !wc.isClosed {
            let sc = wc.sessionController
            result.append(Self.makeSessionSummary(profileID: profileID, controller: sc, mode: "desktop"))
        }
        for (profileID, rail) in activeRailCoordinators where activeControllers[profileID] == nil {
            let sc = rail.sessionController
            result.append(Self.makeSessionSummary(profileID: profileID, controller: sc, mode: "remoteApp"))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func makeSessionSummary(
        profileID: UUID,
        controller: RDPSessionController,
        mode: String
    ) -> IPCSessionSummary {
        let stateLabel: String
        switch controller.sessionState {
        case .disconnected: stateLabel = "disconnected"
        case .connecting: stateLabel = "connecting"
        case .connected: stateLabel = "connected"
        case .reconnecting(let attempt, let maxAttempts, _): stateLabel = "reconnecting(\(attempt)/\(maxAttempts))"
        case .cannotRecover: stateLabel = "cannotRecover"
        case .failed: stateLabel = "failed"
        }
        let hasShare = (controller.profile.sharedFolderPath?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false)
        return IPCSessionSummary(
            profileID: profileID.uuidString,
            name: controller.profile.displayName,
            host: controller.profile.hostDisplay,
            mode: mode,
            state: stateLabel,
            remoteWidth: Int(controller.remoteSize.width),
            remoteHeight: Int(controller.remoteSize.height),
            railReady: controller.railReady,
            hasSharedFolder: hasShare
        )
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
public final class RemoteSessionWindowController: NSWindowController, NSWindowDelegate, NSToolbarDelegate, NSMenuDelegate {
    private enum ToolbarID {
        static let coherence = NSToolbarItem.Identifier("wininmac.toolbar.coherence")
        static let moreMenu = NSToolbarItem.Identifier("wininmac.toolbar.moreMenu")
        static let exitFullScreen = NSToolbarItem.Identifier("wininmac.toolbar.exitFullScreen")
    }

    public let sessionController: RDPSessionController
    private let desktopView: MetalDesktopView
    private let windowUIState = SessionWindowUIState()
    private let onProfileUpdated: (ConnectionProfile) -> Void
    private let onWindowClosed: (UUID) -> Void
    private var cancellables = Set<AnyCancellable>()
    private var hasNotifiedClosed = false
    private var frameSaveWorkItem: DispatchWorkItem?
    private weak var launcherSheetWindow: NSWindow?
    private weak var shortcutToggleMenuItem: NSMenuItem?
    private weak var clipboardToggleMenuItem: NSMenuItem?
    private weak var clipboardResyncMenuItem: NSMenuItem?
    private weak var fullScreenToggleMenuItem: NSMenuItem?

    public var isClosed: Bool { hasNotifiedClosed }
    public var isInFullScreen: Bool { window?.styleMask.contains(.fullScreen) == true }

    public init(
        sessionController: RDPSessionController,
        onProfileUpdated: @escaping (ConnectionProfile) -> Void = { _ in },
        onWindowClosed: @escaping (UUID) -> Void
    ) {
        self.sessionController = sessionController
        self.onProfileUpdated = onProfileUpdated
        self.onWindowClosed = onWindowClosed

        let restoredFrame = Self.validatedInitialFrame(from: sessionController.profile.savedWindowFrame)
        let initialRect = restoredFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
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
        if let restoredFrame {
            window.setFrame(restoredFrame, display: false)
        } else {
            window.center()
        }

        super.init(window: window)
        window.delegate = self

        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("WinInMac.DesktopToolbar.\(UUID().uuidString)"))
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        window.toolbar = toolbar

        desktopView.shortcutMappingEnabled = sessionController.profile.shortcutMappingEnabled
        desktopView.inputDelegate = self
        sessionController.desktopView = desktopView
        sessionController.liveDisplayMetricsProvider = { [weak self] in
            guard let self else { return nil }
            return (self.desktopView.bounds.size, self.window?.backingScaleFactor ?? 2.0)
        }

        setupContentHierarchy(in: window)
        observeState()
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

    public func toggleFullScreen() {
        window?.toggleFullScreen(nil)
    }

    public func exitFullScreenIfNeeded() {
        if isInFullScreen {
            window?.toggleFullScreen(nil)
        }
    }

    public func focusDesktopSurface() {
        window?.makeFirstResponder(desktopView)
    }

    public func forceCloseAndDisconnect(
        captureThumbnail: Bool = true,
        onTeardownComplete: (@MainActor @Sendable () -> Void)? = nil
    ) {
        let wasFullScreen = isInFullScreen || windowUIState.isFullScreen
        windowUIState.isFullScreen = false
        windowUIState.dismissFullScreenExitHint()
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
        SessionWindowManager.shared.noteDesktopDidClose(
            self,
            bringControlCenterToFrontIfIdle: false,
            wasFullScreen: wasFullScreen
        )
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

    private var interactiveOverlayRects: [CGRect] = []

    private func setupContentHierarchy(in window: NSWindow) {
        let container = NSView(frame: window.contentRect(forFrameRect: window.frame))
        container.autoresizingMask = [.width, .height]

        desktopView.frame = container.bounds
        desktopView.autoresizingMask = [.width, .height]
        container.addSubview(desktopView)

        weak var overlayHostingViewRef: PassThroughHostingView<SessionOverlayView>?
        let overlayView = PassThroughHostingView(
            rootView: SessionOverlayView(
                controller: sessionController,
                uiState: windowUIState,
                onInteractiveRectsChanged: { [weak self] rects in
                    self?.interactiveOverlayRects = rects
                },
                onExitFullScreen: { [weak self] in
                    self?.exitFullScreenIfNeeded()
                },
                onCloseWindow: { [weak self] in
                    self?.window?.performClose(nil)
                }
            )
        )
        overlayHostingViewRef = overlayView
        overlayView.isModalBlocking = { [weak self] in
            guard let self else { return false }
            return !self.sessionController.sessionState.isConnected
        }
        overlayView.interactiveRects = { [weak self] in
            _ = overlayHostingViewRef
            return self?.interactiveOverlayRects ?? []
        }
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
        }
        .store(in: &cancellables)
    }

    // MARK: - NSToolbarDelegate & Actions

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [
            .flexibleSpace,
            ToolbarID.coherence,
            ToolbarID.moreMenu
        ]
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar) + [ToolbarID.exitFullScreen]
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

        case ToolbarID.moreMenu:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.image = NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "更多操作")
            item.label = "更多"
            item.toolTip = "快捷键、剪贴板与显示选项"
            item.showsIndicator = false
            item.menu = buildMoreMenu()
            return item

        case ToolbarID.exitFullScreen:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            let button = NSButton()
            button.bezelStyle = .texturedRounded
            button.image = NSImage(systemSymbolName: "arrow.down.right.and.arrow.up.left", accessibilityDescription: "退出全屏")
            button.title = "退出全屏"
            button.imagePosition = .imageLeading
            button.font = .systemFont(ofSize: 12, weight: .medium)
            button.target = self
            button.action = #selector(handleExitFullScreenToolbar)
            button.sizeToFit()
            button.frame.size.width += 14
            button.frame.size.height = 24
            item.view = button
            item.label = "退出全屏"
            item.toolTip = "退出全屏 (⌃⌘F)"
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

    private func buildMoreMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        let shortcutItem = NSMenuItem(
            title: "Mac 快捷键映射 (⌘ → Ctrl)",
            action: #selector(handleToggleShortcutsToolbar),
            keyEquivalent: ""
        )
        shortcutItem.target = self
        shortcutToggleMenuItem = shortcutItem
        menu.addItem(shortcutItem)

        let clipboardItem = NSMenuItem(
            title: "双向剪贴板",
            action: #selector(handleToggleClipboardToolbar),
            keyEquivalent: ""
        )
        clipboardItem.target = self
        clipboardToggleMenuItem = clipboardItem
        menu.addItem(clipboardItem)

        let resyncClipboardItem = NSMenuItem(
            title: "重新同步剪贴板",
            action: #selector(handleResyncClipboardToolbar),
            keyEquivalent: ""
        )
        resyncClipboardItem.target = self
        clipboardResyncMenuItem = resyncClipboardItem
        menu.addItem(resyncClipboardItem)

        menu.addItem(.separator())

        let keysRoot = NSMenuItem(title: "发送 Windows 按键", action: nil, keyEquivalent: "")
        keysRoot.submenu = buildKeysMenu()
        menu.addItem(keysRoot)

        let fitItem = NSMenuItem(
            title: "适应窗口分辨率",
            action: #selector(handleFitResolutionToolbar),
            keyEquivalent: ""
        )
        fitItem.target = self
        menu.addItem(fitItem)

        menu.addItem(.separator())

        let fullScreenItem = NSMenuItem(
            title: isInFullScreen ? "退出全屏" : "进入全屏",
            action: #selector(handleToggleFullScreenToolbar),
            keyEquivalent: ""
        )
        fullScreenItem.target = self
        fullScreenToggleMenuItem = fullScreenItem
        menu.addItem(fullScreenItem)

        refreshMoreMenuStates()
        return menu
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

    private func refreshMoreMenuStates() {
        let profile = sessionController.profile
        shortcutToggleMenuItem?.state = profile.shortcutMappingEnabled ? .on : .off
        clipboardToggleMenuItem?.state = profile.clipboardEnabled ? .on : .off
        clipboardResyncMenuItem?.isEnabled = profile.clipboardEnabled && sessionController.sessionState.isConnected
        fullScreenToggleMenuItem?.title = isInFullScreen ? "退出全屏" : "进入全屏"
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        refreshMoreMenuStates()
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

    @objc private func handleResyncClipboardToolbar() {
        sessionController.reinitializeClipboardChannel()
    }

    @objc private func handleFitResolutionToolbar() {
        sessionController.fitToWindowNow()
    }

    @objc private func handleToggleFullScreenToolbar() {
        toggleFullScreen()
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

    @objc private func handleExitFullScreenToolbar() {
        exitFullScreenIfNeeded()
    }

    private func applyToolbarMode(isFullScreen: Bool) {
        guard let toolbar = window?.toolbar else { return }
        let desiredIdentifiers: [NSToolbarItem.Identifier] = isFullScreen
            ? [.flexibleSpace, ToolbarID.exitFullScreen]
            : [.flexibleSpace, ToolbarID.coherence, ToolbarID.moreMenu]

        for idx in stride(from: toolbar.items.count - 1, through: 0, by: -1) {
            let identifier = toolbar.items[idx].itemIdentifier
            if !desiredIdentifiers.contains(identifier) {
                toolbar.removeItem(at: idx)
            }
        }
        for (targetIndex, identifier) in desiredIdentifiers.enumerated() {
            if let existingIndex = toolbar.items.firstIndex(where: { $0.itemIdentifier == identifier }) {
                if existingIndex != targetIndex {
                    toolbar.removeItem(at: existingIndex)
                    toolbar.insertItem(withItemIdentifier: identifier, at: min(targetIndex, toolbar.items.count))
                }
            } else {
                toolbar.insertItem(withItemIdentifier: identifier, at: min(targetIndex, toolbar.items.count))
            }
        }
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
        DesktopDisplayPolicy.validatedWindowFrame(
            saved: saved,
            screenVisibleFrames: NSScreen.screens.map(\.visibleFrame)
        )
    }

    func handleScreenParametersChanged() {
        guard !hasNotifiedClosed, let win = window else { return }
        if !win.styleMask.contains(.fullScreen) && !win.isMiniaturized {
            let currentRect = WindowFrameRect(
                x: Double(win.frame.origin.x),
                y: Double(win.frame.origin.y),
                width: Double(win.frame.size.width),
                height: Double(win.frame.size.height)
            )
            if let clamped = DesktopDisplayPolicy.validatedWindowFrame(
                saved: currentRect,
                screenVisibleFrames: NSScreen.screens.map(\.visibleFrame)
            ) {
                if !win.frame.equalTo(clamped) {
                    win.setFrame(clamped, display: true)
                    scheduleWindowFramePersistence()
                }
            } else {
                win.center()
                scheduleWindowFramePersistence()
            }
        }
        let scale = win.backingScaleFactor
        desktopView.layer?.contentsScale = scale
        sessionController.requestResize(logicalSize: desktopView.bounds.size, backingScale: scale)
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

    public func window(
        _ window: NSWindow,
        willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions
    ) -> NSApplication.PresentationOptions {
        DesktopActivationPolicy.fullScreenPresentationOptions(proposed: proposedOptions)
    }

    public func windowWillEnterFullScreen(_ notification: Notification) {
        sessionController.releaseAllStuckKeys()
        applyToolbarMode(isFullScreen: true)
    }

    public func windowDidEnterFullScreen(_ notification: Notification) {
        windowUIState.isFullScreen = true
        windowUIState.presentFullScreenExitHint()
        SessionWindowManager.shared.noteDesktopDidEnterFullScreen(self)
        let scale = window?.backingScaleFactor ?? 2.0
        sessionController.requestResize(logicalSize: desktopView.bounds.size, backingScale: scale)
        window?.makeFirstResponder(desktopView)
    }

    public func windowWillExitFullScreen(_ notification: Notification) {
        sessionController.releaseAllStuckKeys()
        windowUIState.dismissFullScreenExitHint()
        applyToolbarMode(isFullScreen: false)
    }

    public func windowDidExitFullScreen(_ notification: Notification) {
        windowUIState.isFullScreen = false
        SessionWindowManager.shared.noteDesktopDidExitFullScreen(self)
        let scale = window?.backingScaleFactor ?? 2.0
        sessionController.requestResize(logicalSize: desktopView.bounds.size, backingScale: scale)
        window?.makeFirstResponder(desktopView)
    }

    public func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        windowUIState.isFullScreen = false
        windowUIState.dismissFullScreenExitHint()
        applyToolbarMode(isFullScreen: false)
    }

    public func windowDidFailToExitFullScreen(_ window: NSWindow) {
        let stillFullScreen = window.styleMask.contains(.fullScreen)
        windowUIState.isFullScreen = stillFullScreen
        applyToolbarMode(isFullScreen: stillFullScreen)
    }

    public func windowDidChangeBackingProperties(_ notification: Notification) {
        let scale = window?.backingScaleFactor ?? 2.0
        desktopView.layer?.contentsScale = scale
        sessionController.requestResize(logicalSize: desktopView.bounds.size, backingScale: scale)
    }

    public func windowDidChangeScreen(_ notification: Notification) {
        let scale = window?.backingScaleFactor ?? 2.0
        desktopView.layer?.contentsScale = scale
        scheduleWindowFramePersistence()
        sessionController.requestResize(logicalSize: desktopView.bounds.size, backingScale: scale)
    }

    public func windowDidResignKey(_ notification: Notification) {
        windowUIState.setFullScreenHintHovering(false)
        SessionWindowManager.shared.clearFocusIfMatching(profileID: sessionController.profile.id)
        sessionController.releaseAllStuckKeys()
        sessionController.captureThumbnailIfConnected(force: false)
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        SessionWindowManager.shared.noteDesktopWindowDidBecomeKey(self)
        sessionController.syncKeyboardLockState()
        sessionController.syncClipboardFromMacIfNeeded()
        window?.makeFirstResponder(desktopView)
    }

    public func windowWillClose(_ notification: Notification) {
        let wasFullScreen = isInFullScreen || windowUIState.isFullScreen
        windowUIState.isFullScreen = false
        windowUIState.dismissFullScreenExitHint()
        persistWindowFrameNow()
        guard !hasNotifiedClosed else { return }
        hasNotifiedClosed = true
        sessionController.disconnectUserInitiated()
        onWindowClosed(sessionController.profile.id)
        SessionWindowManager.shared.noteDesktopDidClose(
            self,
            bringControlCenterToFrontIfIdle: true,
            wasFullScreen: wasFullScreen
        )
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
    var isModalBlocking: () -> Bool = { false }
    var interactiveRects: () -> [CGRect] = { [] }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        if let hit, hit !== self {
            return hit
        }
        let localPoint = convert(point, from: superview)
        guard bounds.contains(localPoint) else { return nil }
        if isModalBlocking() {
            return self
        }
        let topDownY = isFlipped ? localPoint.y : (bounds.height - localPoint.y)
        let swiftUIPoint = CGPoint(x: localPoint.x, y: topDownY)
        if interactiveRects().contains(where: { $0.contains(swiftUIPoint) }) {
            return self
        }
        return nil
    }
}
