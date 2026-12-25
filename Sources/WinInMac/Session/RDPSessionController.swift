import AppKit
import Combine
import Foundation
import Network
import RDPBridge

public struct CertificateChallenge: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let host: String
    public let port: Int
    public let commonName: String
    public let subject: String
    public let issuer: String
    public let fingerprint: String
    public let isMismatch: Bool
    public let previousFingerprint: String?
    public let previousTrustedAt: Date?
}

private final class CertDecisionGate: @unchecked Sendable {
    private let lock = NSLock()
    private var semaphore: DispatchSemaphore?
    private var result: UInt32 = 0
    private var isCancelled: Bool = false

    func waitForDecision(onPrompt: @escaping @MainActor @Sendable () -> Void) -> UInt32 {
        lock.lock()
        if isCancelled {
            lock.unlock()
            return 0
        }
        let sem = DispatchSemaphore(value: 0)
        semaphore = sem
        result = 0
        lock.unlock()

        Task { @MainActor in
            onPrompt()
        }
        sem.wait()

        lock.lock()
        let finalResult = isCancelled ? 0 : result
        if semaphore === sem {
            semaphore = nil
        }
        lock.unlock()
        return finalResult
    }

    func resolve(accepted: Bool) {
        lock.lock()
        result = accepted ? 2 : 0
        let sem = semaphore
        semaphore = nil
        lock.unlock()
        sem?.signal()
    }

    func cancelAll() {
        lock.lock()
        isCancelled = true
        result = 0
        let sem = semaphore
        semaphore = nil
        lock.unlock()
        sem?.signal()
    }
}

private final class CallbackProxy: @unchecked Sendable {
    weak var controller: RDPSessionController?
    let generation: UInt64
    let certGate = CertDecisionGate()

    init(controller: RDPSessionController, generation: UInt64) {
        self.controller = controller
        self.generation = generation
    }
}

private final class MainCleanupBox: @unchecked Sendable {
    let reconnectTimer: Timer?
    let clipboardPollTimer: Timer?
    let sleepObserver: NSObjectProtocol?
    let wakeObserver: NSObjectProtocol?

    init(
        reconnectTimer: Timer?,
        clipboardPollTimer: Timer?,
        sleepObserver: NSObjectProtocol?,
        wakeObserver: NSObjectProtocol?
    ) {
        self.reconnectTimer = reconnectTimer
        self.clipboardPollTimer = clipboardPollTimer
        self.sleepObserver = sleepObserver
        self.wakeObserver = wakeObserver
    }

    func cleanupOnMain() {
        reconnectTimer?.invalidate()
        clipboardPollTimer?.invalidate()
        if let sleepObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sleepObserver)
        }
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }
}

private final class SessionDestroyBox: @unchecked Sendable {
    let session: OpaquePointer
    let proxy: CallbackProxy?

    init(session: OpaquePointer, proxy: CallbackProxy?) {
        self.session = session
        self.proxy = proxy
    }
}

private final class InputDispatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "io.github.wininmac.input", qos: .userInteractive)
    private let lock = NSLock()
    private var session: OpaquePointer?
    private var sessionGeneration: UInt64 = 0
    private var acceptNewEvents = false
    private var pendingMove: (x: UInt16, y: UInt16)?
    private var moveDrainScheduled = false
    private var moveGeneration: UInt64 = 0
    private var lastSentMove: (x: UInt16, y: UInt16)?

    func attach(session: OpaquePointer?) {
        lock.lock()
        self.sessionGeneration &+= 1
        self.session = session
        self.acceptNewEvents = session != nil
        self.pendingMove = nil
        self.moveDrainScheduled = false
        self.moveGeneration &+= 1
        self.lastSentMove = nil
        lock.unlock()
    }

    func detachImmediately() {
        lock.lock()
        self.sessionGeneration &+= 1
        self.session = nil
        self.acceptNewEvents = false
        self.pendingMove = nil
        self.moveDrainScheduled = false
        self.moveGeneration &+= 1
        self.lastSentMove = nil
        lock.unlock()
    }

    func enqueueDetach() {
        lock.lock()
        let expectedSessionGen = self.sessionGeneration
        self.acceptNewEvents = false
        self.pendingMove = nil
        self.moveDrainScheduled = false
        self.moveGeneration &+= 1
        self.lastSentMove = nil
        lock.unlock()
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            if self.sessionGeneration == expectedSessionGen {
                self.session = nil
            }
            self.lock.unlock()
        }
    }

    func drainSync() {
        queue.sync {}
    }

    func enqueueMouseMove(x: UInt16, y: UInt16) {
        lock.lock()
        guard acceptNewEvents, session != nil else {
            lock.unlock()
            return
        }
        pendingMove = (x, y)
        guard !moveDrainScheduled else {
            lock.unlock()
            return
        }
        moveDrainScheduled = true
        let expectedGen = moveGeneration
        let expectedSessionGen = sessionGeneration
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let isSameSession = self.sessionGeneration == expectedSessionGen
            let activeSession = isSameSession ? self.session : nil
            let isCurrent = isSameSession && self.moveGeneration == expectedGen
            let target = isCurrent ? self.pendingMove : nil
            if isCurrent {
                self.pendingMove = nil
                self.moveDrainScheduled = false
            }
            let shouldSend: Bool
            if isCurrent, let target, self.lastSentMove.map({ $0 != target }) ?? true {
                self.lastSentMove = target
                shouldSend = true
            } else {
                shouldSend = false
            }
            self.lock.unlock()

            if shouldSend, let activeSession, let target {
                _ = wim_rdp_send_mouse(activeSession, 0x0800, target.x, target.y)
            }
        }
    }

    func enqueueMouse(flags: UInt16, x: UInt16, y: UInt16) {
        lock.lock()
        guard acceptNewEvents, session != nil else {
            lock.unlock()
            return
        }
        let expectedSessionGen = sessionGeneration
        pendingMove = nil
        moveDrainScheduled = false
        moveGeneration &+= 1
        lastSentMove = (x, y)
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let activeSession = (self.sessionGeneration == expectedSessionGen) ? self.session : nil
            self.lock.unlock()
            if let activeSession {
                _ = wim_rdp_send_mouse(activeSession, flags, x, y)
            }
        }
    }

    func enqueueExtendedMouse(flags: UInt16, x: UInt16, y: UInt16) {
        lock.lock()
        guard acceptNewEvents, session != nil else {
            lock.unlock()
            return
        }
        let expectedSessionGen = sessionGeneration
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let activeSession = (self.sessionGeneration == expectedSessionGen) ? self.session : nil
            self.lock.unlock()
            if let activeSession {
                _ = wim_rdp_send_extended_mouse(activeSession, flags, x, y)
            }
        }
    }

    func enqueueWheel(flags: UInt16, x: UInt16, y: UInt16) {
        lock.lock()
        guard acceptNewEvents, session != nil else {
            lock.unlock()
            return
        }
        let expectedSessionGen = sessionGeneration
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let activeSession = (self.sessionGeneration == expectedSessionGen) ? self.session : nil
            self.lock.unlock()
            if let activeSession {
                _ = wim_rdp_send_wheel(activeSession, flags, x, y)
            }
        }
    }

    func enqueueScancodes(_ events: [RDPKeyEvent]) {
        guard !events.isEmpty else { return }
        lock.lock()
        guard acceptNewEvents, session != nil else {
            lock.unlock()
            return
        }
        let expectedSessionGen = sessionGeneration
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let activeSession = (self.sessionGeneration == expectedSessionGen) ? self.session : nil
            self.lock.unlock()
            guard let activeSession else { return }
            for event in events {
                _ = wim_rdp_send_scancode(activeSession, event.scancode.code, event.scancode.extended, event.isDown)
            }
        }
    }

    func enqueueUnicode(codeUnit: UInt16, isDown: Bool) {
        lock.lock()
        guard acceptNewEvents, session != nil else {
            lock.unlock()
            return
        }
        let expectedSessionGen = sessionGeneration
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let activeSession = (self.sessionGeneration == expectedSessionGen) ? self.session : nil
            self.lock.unlock()
            if let activeSession {
                _ = wim_rdp_send_unicode(activeSession, codeUnit, isDown)
            }
        }
    }

    func enqueueUnicodeText(_ text: String) {
        guard !text.isEmpty else { return }
        lock.lock()
        guard acceptNewEvents, session != nil else {
            lock.unlock()
            return
        }
        let expectedSessionGen = sessionGeneration
        lock.unlock()

        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let activeSession = (self.sessionGeneration == expectedSessionGen) ? self.session : nil
            self.lock.unlock()
            guard let activeSession else { return }
            for scalar in normalized.unicodeScalars {
                if scalar == "\n" || scalar == "\r" {
                    _ = wim_rdp_send_scancode(activeSession, 0x1C, false, true)
                    _ = wim_rdp_send_scancode(activeSession, 0x1C, false, false)
                } else if scalar == "\t" {
                    _ = wim_rdp_send_scancode(activeSession, 0x0F, false, true)
                    _ = wim_rdp_send_scancode(activeSession, 0x0F, false, false)
                } else {
                    for unit in String(scalar).utf16 {
                        _ = wim_rdp_send_unicode(activeSession, unit, true)
                        _ = wim_rdp_send_unicode(activeSession, unit, false)
                    }
                }
            }
        }
    }

    func enqueueFocusIn(toggleFlags: UInt16) {
        lock.lock()
        guard acceptNewEvents, session != nil else {
            lock.unlock()
            return
        }
        let expectedSessionGen = sessionGeneration
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let activeSession = (self.sessionGeneration == expectedSessionGen) ? self.session : nil
            self.lock.unlock()
            if let activeSession {
                _ = wim_rdp_send_focus_in(activeSession, toggleFlags)
            }
        }
    }
}

private final class FrameTargetBox: @unchecked Sendable {
    private let lock = NSLock()
    private weak var desktopView: MetalDesktopView?
    private var railFrameDirtyHandler: (@MainActor @Sendable () -> Void)?

    func setDesktopView(_ view: MetalDesktopView?) {
        lock.lock()
        self.desktopView = view
        lock.unlock()
    }

    func setRailFrameDirtyHandler(_ handler: (@MainActor @Sendable () -> Void)?) {
        lock.lock()
        self.railFrameDirtyHandler = handler
        lock.unlock()
    }

    func markDirty() {
        lock.lock()
        let v = desktopView
        let railHandler = railFrameDirtyHandler
        lock.unlock()
        v?.markFrameDirty()
        if let railHandler {
            DispatchQueue.main.async {
                railHandler()
            }
        }
    }

    func clearSession() {
        lock.lock()
        let v = desktopView
        lock.unlock()
        v?.attachSession(nil)
    }
}

@MainActor
public final class RDPSessionController: ObservableObject {
    @Published public private(set) var profile: ConnectionProfile
    @Published public private(set) var sessionState: SessionState = .disconnected
    @Published public private(set) var remoteSize: CGSize = .zero
    @Published public private(set) var displayControlSupported: Bool = false
    @Published public private(set) var clipboardTransferStatus: String?
    @Published public private(set) var clipboardHealthState: ClipboardChannelHealthState = .idle
    @Published public private(set) var clipboardStallBannerDismissed: Bool = false
    @Published public private(set) var lastFailureWasAuth: Bool = false
    @Published public var showingPasswordReentry: Bool = false
    @Published public var pendingCertificateChallenge: CertificateChallenge?

    @Published public private(set) var railReady: Bool = false
    @Published public private(set) var railExecError: RailExecError?
    @Published public private(set) var railWindows: [UInt32: RailWindowModel] = [:]

    public let launchMode: SessionLaunchMode

    public weak var desktopView: MetalDesktopView? {
        didSet {
            frameTargetBox.setDesktopView(desktopView)
            desktopView?.attachSession(rdpSession)
        }
    }

    public weak var railShortcutTranslator: ShortcutTranslator?
    public var onRailFrameDirty: (@MainActor @Sendable () -> Void)? {
        didSet {
            frameTargetBox.setRailFrameDirtyHandler(onRailFrameDirty)
        }
    }
    public var onRailWindowsUpdated: (([UInt32: RailWindowModel]) -> Void)?
    public var onRailZOrderChanged: ((UInt32, [UInt32]) -> Void)?
    public var onRailWindowIconUpdated: ((UInt32, CGImage, Bool) -> Void)?
    public var onRailAppIdReceived: ((UInt32, String) -> Void)?
    public var onRailExecResult: ((UInt16, UInt32, String) -> Void)?
    public var onRailShortcutMappingChanged: ((Bool) -> Void)?
    public var onRailCursorUpdated: ((RemoteCursorState) -> Void)?
    public var onRailCapsLockSynced: ((Bool) -> Void)?
    public var liveDisplayMetricsProvider: (() -> (logicalSize: CGSize, backingScale: CGFloat)?)?

    public var activeRDPSessionPointer: OpaquePointer? {
        rdpSession
    }

    public var inMemoryPasswordForModeSwitch: String? {
        (activePassword.isEmpty || lastFailureWasAuth) ? nil : activePassword
    }

    private let stateMachine = ReconnectStateMachine()
    private let trustStore: CertificateTrustStore
    private let railIconCache = RailIconCache()
    private let clipboardFileIOQueue = DispatchQueue(label: "io.github.wininmac.clipboard.fileio", qos: .utility)
    private let onProfileUpdated: (ConnectionProfile) -> Void
    private var lastThumbnailCaptureAt: Date = .distantPast

    private var rdpSession: OpaquePointer?
    private var activeCallbackProxy: CallbackProxy?
    private var sessionGeneration: UInt64 = 0
    private var activePassword: String = ""
    private var userInitiatedDisconnect: Bool = false

    private var hasReconnectCookie: Bool = false
    private var reconnectLogonId: UInt32 = 0
    private var reconnectRandomBits = [UInt8](repeating: 0, count: 16)
    private var currentSessionId: UInt32?
    private var isReconnectAttempt: Bool = false
    private var usedReconnectCookieInCurrentAttempt: Bool = false

    private var desiredLogicalSize: CGSize = CGSize(width: 1440, height: 900)
    private var desiredBackingScale: CGFloat = 2.0
    private var appliedDesktopScaleFactor: Int = 100
    private var lastSentClampedLayout: DesktopDisplayPolicy.ClampedMonitorLayout?
    private var resizeDebounceWorkItem: DispatchWorkItem?
    private var resizeWatchdogWorkItem: DispatchWorkItem?
    private var lastLayoutSentAt: Date = .distantPast
    private var awaitingResizeTarget: (width: Int, height: Int)?

    private var reconnectTimer: Timer?
    private var wakeConnectWorkItem: DispatchWorkItem?
    private var pendingTeardownConnectWorkItem: DispatchWorkItem?
    private var noticeDismissWorkItem: DispatchWorkItem?
    private var pathMonitor: NWPathMonitor?
    private var lastNetworkStatus: NWPath.Status?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    private struct PendingFileRequest {
        let continuation: CheckedContinuation<Data?, Never>
        let timeoutWorkItem: DispatchWorkItem
    }

    // Clipboard sync state
    private let clipboardMonitor = ClipboardChannelMonitor()
    private var clipboardPollTimer: Timer?
    private var clipboardReadyReceived: Bool = false
    private var didLogBackgroundClipboardSkip: Bool = false
    private var lastPasteboardChangeCount: Int = NSPasteboard.general.changeCount
    private var lastInjectedFromWindowsText: String?
    private var lastInjectedFromWindowsFilePaths: [String]?
    private var lastInjectedFromWindowsImageDigest: Data?
    private var lastStagingDirectoryURL: URL?
    private var activeClipboardEnumerationTask: Task<Void, Never>?
    private var activeClipboardImageTask: Task<Void, Never>?
    private var activeFileTransferTask: Task<Void, Never>?
    private var clipboardStatusDismissTask: Task<Void, Never>?
    private var pendingFileStreams: [UInt32: PendingFileRequest] = [:]
    private var nextFileStreamId: UInt32 = 1
    private var nextClipLockId: UInt32 = 1

    // Certificate prompt & worker-thread framebuffer/input synchronization
    private var awaitingCertResolution: Bool = false
    private var activeCertGate: CertDecisionGate?
    private nonisolated let frameTargetBox = FrameTargetBox()
    private nonisolated let inputDispatcher = InputDispatcher()

    public init(
        profile: ConnectionProfile,
        launchMode: SessionLaunchMode = .desktop,
        trustStore: CertificateTrustStore = .shared,
        onProfileUpdated: @escaping (ConnectionProfile) -> Void
    ) {
        self.profile = profile
        self.launchMode = launchMode
        self.trustStore = trustStore
        self.onProfileUpdated = onProfileUpdated
        setupSystemObservers()
    }

    deinit {
        pathMonitor?.cancel()
        wakeConnectWorkItem?.cancel()
        pendingTeardownConnectWorkItem?.cancel()
        noticeDismissWorkItem?.cancel()
        activeClipboardEnumerationTask?.cancel()
        activeClipboardImageTask?.cancel()
        activeFileTransferTask?.cancel()
        clipboardStatusDismissTask?.cancel()
        let pending = pendingFileStreams
        pendingFileStreams.removeAll()
        for (_, req) in pending {
            req.timeoutWorkItem.cancel()
            req.continuation.resume(returning: nil)
        }
        activeCertGate?.cancelAll()
        activeCallbackProxy?.certGate.cancelAll()

        let mainBox = MainCleanupBox(
            reconnectTimer: reconnectTimer,
            clipboardPollTimer: clipboardPollTimer,
            sleepObserver: sleepObserver,
            wakeObserver: wakeObserver
        )
        let frameBox = frameTargetBox
        let dispatcher = inputDispatcher
        let proxy = activeCallbackProxy
        let destroyBox = rdpSession.map { SessionDestroyBox(session: $0, proxy: proxy) }
        rdpSession = nil
        activeCallbackProxy = nil

        let finishTeardown: @Sendable () -> Void = {
            mainBox.cleanupOnMain()
            frameBox.clearSession()
            dispatcher.detachImmediately()
            if let destroyBox {
                DispatchQueue.global(qos: .userInitiated).async {
                    wim_rdp_disconnect(destroyBox.session)
                    dispatcher.drainSync()
                    withExtendedLifetime(destroyBox.proxy) {
                        wim_rdp_session_destroy(destroyBox.session)
                    }
                }
            }
        }

        if Thread.isMainThread {
            finishTeardown()
        } else {
            DispatchQueue.main.async(execute: finishTeardown)
        }
    }

    // MARK: - Connection Lifecycle

    public func prepareForDeferredConnect() {
        userInitiatedDisconnect = false
        lastFailureWasAuth = false
        showingPasswordReentry = false
        stateMachine.startConnect()
        syncStateFromMachine()
    }

    public func connect(password: String, initialLogicalSize: CGSize, backingScale: CGFloat) {
        self.activePassword = password
        self.desiredLogicalSize = initialLogicalSize
        self.desiredBackingScale = backingScale
        self.appliedDesktopScaleFactor = CoordinateMapper.effectiveDesktopScaleFactor(
            backingScaleFactor: backingScale,
            retinaEnabled: profile.retinaEnabled
        )
        self.userInitiatedDisconnect = false
        self.lastFailureWasAuth = false
        self.showingPasswordReentry = false
        self.isReconnectAttempt = false
        self.usedReconnectCookieInCurrentAttempt = false
        self.hasReconnectCookie = false
        self.reconnectLogonId = 0
        self.reconnectRandomBits = [UInt8](repeating: 0, count: 16)
        self.currentSessionId = nil

        stateMachine.startConnect()
        syncStateFromMachine()
        beginRDPSession(usingReconnectCookie: false)
    }

    public func startFreshConnection() {
        if activePassword.isEmpty && profile.savePassword && !lastFailureWasAuth,
           let saved = try? KeychainStore.shared.loadPassword(for: profile.id),
           !saved.isEmpty {
            activePassword = saved
        }
        guard !activePassword.isEmpty else {
            showingPasswordReentry = true
            return
        }
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        wakeConnectWorkItem?.cancel()
        wakeConnectWorkItem = nil
        userInitiatedDisconnect = false
        lastFailureWasAuth = false
        showingPasswordReentry = false
        isReconnectAttempt = false
        usedReconnectCookieInCurrentAttempt = false
        hasReconnectCookie = false
        reconnectLogonId = 0
        reconnectRandomBits = [UInt8](repeating: 0, count: 16)
        currentSessionId = nil

        stateMachine.startConnect()
        syncStateFromMachine()
        beginRDPSession(usingReconnectCookie: false)
    }

    public func reconnectNow() {
        if activePassword.isEmpty && profile.savePassword && !lastFailureWasAuth,
           let saved = try? KeychainStore.shared.loadPassword(for: profile.id),
           !saved.isEmpty {
            activePassword = saved
        }
        guard !activePassword.isEmpty else {
            showingPasswordReentry = true
            return
        }
        if !stateMachine.hasEverConnected {
            startFreshConnection()
            return
        }
        switch sessionState {
        case .cannotRecover, .failed:
            startFreshConnection()
            return
        default:
            break
        }
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        userInitiatedDisconnect = false
        let useCookie = hasReconnectCookie && !clipboardHealthState.isStalled
        if clipboardHealthState.isStalled {
            AppLogger.clipboard.notice(
                "Manual reconnect while clipboard stalled (\(self.clipboardHealthState.diagnosticName, privacy: .public)); bypassing auto-reconnect cookie for clean channel reinit"
            )
        }
        isReconnectAttempt = true
        let action = stateMachine.retryNow()
        syncStateFromMachine()
        if action == .connectImmediately {
            beginRDPSession(usingReconnectCookie: useCookie)
        }
    }

    public func cancelReconnect() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        wakeConnectWorkItem?.cancel()
        wakeConnectWorkItem = nil
        userInitiatedDisconnect = true
        _ = stateMachine.cancelReconnect()
        syncStateFromMachine()
        teardownRDPSession()
    }

    public func disconnectUserInitiated(
        captureThumbnail: Bool = true,
        onTeardownComplete: (@MainActor @Sendable () -> Void)? = nil
    ) {
        if captureThumbnail {
            captureThumbnailIfConnected(force: true)
        }
        userInitiatedDisconnect = true
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        wakeConnectWorkItem?.cancel()
        wakeConnectWorkItem = nil
        releaseAllStuckKeys()
        _ = stateMachine.didDisconnect(
            userInitiated: true,
            isRemoteLogoff: false,
            isAuthFailure: false,
            isCertRejected: false,
            errorMessage: nil
        )
        syncStateFromMachine()
        teardownRDPSession(flushPendingInput: true, onComplete: onTeardownComplete)
    }

    public func captureThumbnailIfConnected(force: Bool = false) {
        guard !launchMode.isRemoteApp else { return }
        guard sessionState.isConnected, let session = rdpSession else { return }
        if !force && Date().timeIntervalSince(lastThumbnailCaptureAt) < 10.0 {
            return
        }
        var snapshot: (data: Data, width: Int, height: Int, stride: Int)?
        withUnsafeMutablePointer(to: &snapshot) { boxPtr in
            _ = wim_rdp_with_framebuffer(session, { rawCtx, pixels, w, h, stride in
                guard let rawCtx, let pixels, w > 0, h > 0, stride >= w * 4 else { return }
                let totalBytes = Int(h) * Int(stride)
                let data = Data(bytes: pixels, count: totalBytes)
                let ptr = rawCtx.assumingMemoryBound(to: (data: Data, width: Int, height: Int, stride: Int)?.self)
                ptr.pointee = (data: data, width: Int(w), height: Int(h), stride: Int(stride))
            }, boxPtr)
        }
        guard let captured = snapshot else { return }
        lastThumbnailCaptureAt = Date()
        let profileID = profile.id
        DispatchQueue.global(qos: .utility).async {
            let saved = ThumbnailStore.shared.saveThumbnail(
                fromBGRXData: captured.data,
                width: captured.width,
                height: captured.height,
                stride: captured.stride,
                for: profileID
            )
            if saved {
                Task { @MainActor in
                    SessionWindowManager.shared.notifyThumbnailUpdated()
                }
            }
        }
    }

    public func updatePasswordAndReconnect(_ newPassword: String, saveToKeychain: Bool) {
        showingPasswordReentry = false
        lastFailureWasAuth = false
        activePassword = newPassword
        if saveToKeychain {
            do {
                try KeychainStore.shared.savePassword(newPassword, for: profile.id)
                var updated = profile
                updated.savePassword = true
                profile = updated
                onProfileUpdated(updated)
            } catch {
                AppLogger.security.error("Failed to save re-entered password to keychain: \(error.localizedDescription, privacy: .public)")
            }
        }
        startFreshConnection()
    }

    public func updateProfileSettings(_ updated: ConnectionProfile, updatedPassword: String? = nil) {
        if let updatedPassword, !updatedPassword.isEmpty {
            activePassword = updatedPassword
            lastFailureWasAuth = false
        }
        let retinaChanged = updated.retinaEnabled != profile.retinaEnabled
        let clipboardBecameEnabled = !profile.clipboardEnabled && updated.clipboardEnabled
        self.profile = updated
        desktopView?.shortcutMappingEnabled = updated.shortcutMappingEnabled
        onRailShortcutMappingChanged?(updated.shortcutMappingEnabled)
        if let session = rdpSession {
            wim_rdp_set_clipboard_enabled(session, updated.clipboardEnabled)
        }
        clipboardMonitor.setClipboardEnabled(updated.clipboardEnabled)
        syncClipboardHealthState()
        if updated.clipboardEnabled {
            startClipboardPollingIfNeeded()
            if clipboardBecameEnabled && sessionState.isConnected {
                syncClipboardFromMacIfNeeded(force: true)
            }
        } else {
            stopClipboardPolling()
        }
        if retinaChanged && sessionState.isConnected {
            requestResize(logicalSize: desiredLogicalSize, backingScale: desiredBackingScale)
        }
        onProfileUpdated(updated)
    }

    public func toggleShortcutMapping() {
        var updated = profile
        updated.shortcutMappingEnabled.toggle()
        updateProfileSettings(updated)
    }

    public func toggleClipboard() {
        var updated = profile
        updated.clipboardEnabled.toggle()
        updateProfileSettings(updated)
    }

    public func dismissClipboardStallBanner() {
        clipboardStallBannerDismissed = true
    }

    public func reinitializeClipboardChannel() {
        guard profile.clipboardEnabled, sessionState.isConnected, let session = rdpSession else {
            showClipboardStatus("当前会话未连接或未开启剪贴板")
            return
        }
        clipboardStallBannerDismissed = false
        let sent = wim_rdp_clipboard_reinitialize(session)
        let currentReason = clipboardMonitor.state.stallReason
        clipboardMonitor.didSendSoftReinitialize(ok: sent, reason: currentReason)
        syncClipboardHealthState()
        AppLogger.clipboard.info(
            "Manual clipboard reinitialize requested gen=\(self.sessionGeneration, privacy: .public) sent=\(sent, privacy: .public) state=\(self.clipboardMonitor.state.diagnosticName, privacy: .public)"
        )
        if sent {
            showClipboardStatus("正在重新同步剪贴板通道...")
        } else {
            showClipboardStatus("剪贴板通道未就绪，请尝试重新连接或在 Windows 重启 rdpclip.exe")
        }
    }

    public func updateSavedWindowFrame(_ rect: WindowFrameRect) {
        guard profile.savedWindowFrame != rect else { return }
        var updated = profile
        updated.savedWindowFrame = rect
        self.profile = updated
        onProfileUpdated(updated)
    }

    public func dismissNotice() {
        noticeDismissWorkItem?.cancel()
        noticeDismissWorkItem = nil
        stateMachine.clearNotice()
        syncStateFromMachine()
    }

    // MARK: - Certificate Challenge Resolution

    public func resolveCertificateChallenge(trustAndSave: Bool) {
        guard let challenge = pendingCertificateChallenge else { return }
        awaitingCertResolution = false
        if trustAndSave {
            trustStore.trust(
                host: challenge.host,
                port: challenge.port,
                commonName: challenge.commonName,
                subject: challenge.subject,
                issuer: challenge.issuer,
                fingerprint: challenge.fingerprint
            )
        }
        pendingCertificateChallenge = nil
        let gate = activeCertGate
        activeCertGate = nil
        gate?.resolve(accepted: trustAndSave)
    }

    public func cancelPendingCertificateChallengeIfNeeded() {
        if pendingCertificateChallenge != nil {
            resolveCertificateChallenge(trustAndSave: false)
        } else if awaitingCertResolution {
            awaitingCertResolution = false
            let gate = activeCertGate
            activeCertGate = nil
            gate?.resolve(accepted: false)
        }
    }

    // MARK: - Dynamic Resolution & Display

    public func requestResize(logicalSize: CGSize, backingScale: CGFloat) {
        guard logicalSize.width >= 200, logicalSize.height >= 200 else { return }
        desiredLogicalSize = logicalSize
        desiredBackingScale = backingScale

        guard sessionState.isConnected else { return }

        resizeDebounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.sendCurrentMonitorLayout()
        }
        resizeDebounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.30, execute: item)
    }

    public func fitToWindowNow() {
        refreshDesiredDisplayMetricsFromLiveProvider()
        sendCurrentMonitorLayout(force: true)
    }

    private func refreshDesiredDisplayMetricsFromLiveProvider() {
        guard let live = liveDisplayMetricsProvider?(),
              live.logicalSize.width >= 200,
              live.logicalSize.height >= 200,
              live.backingScale > 0 else {
            return
        }
        desiredLogicalSize = live.logicalSize
        desiredBackingScale = live.backingScale
    }

    private func sendCurrentMonitorLayout(force: Bool = false) {
        guard let session = rdpSession, sessionState.isConnected else { return }
        let normalized = CoordinateMapper.normalizeRemoteDimensions(
            logicalSize: desiredLogicalSize,
            backingScaleFactor: desiredBackingScale,
            retinaEnabled: profile.retinaEnabled
        )

        let shouldSend = DesktopDisplayPolicy.shouldSendMonitorLayout(
            force: force,
            requestedWidth: normalized.width,
            requestedHeight: normalized.height,
            requestedScaleFactor: normalized.desktopScaleFactor,
            currentRemoteSize: remoteSize,
            appliedScaleFactor: appliedDesktopScaleFactor,
            lastClampedLayout: lastSentClampedLayout
        )
        if !shouldSend {
            stateMachine.updateDisplayMode(.native)
            syncStateFromMachine()
            return
        }

        guard displayControlSupported else {
            stateMachine.updateDisplayMode(.scaledFallback)
            syncStateFromMachine()
            return
        }

        let elapsed = Date().timeIntervalSince(lastLayoutSentAt)
        if !force && elapsed < 0.5 {
            resizeDebounceWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.sendCurrentMonitorLayout()
            }
            resizeDebounceWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + (0.5 - elapsed), execute: item)
            return
        }

        lastLayoutSentAt = Date()
        var sentW: UInt32 = 0
        var sentH: UInt32 = 0
        var sentScale: UInt32 = 0

        let sent = wim_rdp_send_monitor_layout(
            session,
            UInt32(normalized.width),
            UInt32(normalized.height),
            UInt32(normalized.desktopScaleFactor),
            &sentW,
            &sentH,
            &sentScale
        )
        let targetW = sentW > 0 ? Int(sentW) : normalized.width
        let targetH = sentH > 0 ? Int(sentH) : normalized.height
        let targetScale = sentScale > 0 ? Int(sentScale) : normalized.desktopScaleFactor
        AppLogger.rdp.info("SendMonitorLayout req=\(normalized.width, privacy: .public)x\(normalized.height, privacy: .public) actual=\(targetW, privacy: .public)x\(targetH, privacy: .public) scale=\(targetScale, privacy: .public) current=\(Int(self.remoteSize.width), privacy: .public)x\(Int(self.remoteSize.height), privacy: .public) sent=\(sent, privacy: .public)")

        if !sent {
            awaitingResizeTarget = nil
            stateMachine.updateDisplayMode(.scaledFallback)
            syncStateFromMachine()
            return
        }

        appliedDesktopScaleFactor = targetScale
        if targetW != normalized.width || targetH != normalized.height {
            lastSentClampedLayout = DesktopDisplayPolicy.ClampedMonitorLayout(
                requestedWidth: normalized.width,
                requestedHeight: normalized.height,
                sentWidth: targetW,
                sentHeight: targetH,
                scaleFactor: targetScale
            )
        } else {
            lastSentClampedLayout = nil
        }

        if targetW == Int(remoteSize.width) && targetH == Int(remoteSize.height) {
            awaitingResizeTarget = nil
            resizeWatchdogWorkItem?.cancel()
            stateMachine.updateDisplayMode(.native)
            syncStateFromMachine()
            return
        }

        awaitingResizeTarget = (targetW, targetH)
        resizeWatchdogWorkItem?.cancel()
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if let target = self.awaitingResizeTarget,
               Int(self.remoteSize.width) != target.width || Int(self.remoteSize.height) != target.height {
                self.awaitingResizeTarget = nil
                self.stateMachine.updateDisplayMode(.scaledFallback)
                self.syncStateFromMachine()
            }
        }
        resizeWatchdogWorkItem = watchdog
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: watchdog)
    }

    // MARK: - Input & Clipboard

    public func sendScancodeEvents(_ events: [RDPKeyEvent]) {
        guard rdpSession != nil, sessionState.isConnected else { return }
        inputDispatcher.enqueueScancodes(events)
    }

    public func sendUnicodeText(_ text: String) {
        guard rdpSession != nil, sessionState.isConnected else { return }
        inputDispatcher.enqueueUnicodeText(text)
    }

    public func capturePNGSnapshot(maxWidth: Int? = nil) -> EncodedPNGSnapshot? {
        guard sessionState.isConnected, let session = rdpSession else { return nil }
        var snapshot: (data: Data, width: Int, height: Int, stride: Int)?
        withUnsafeMutablePointer(to: &snapshot) { boxPtr in
            _ = wim_rdp_with_framebuffer(session, { rawCtx, pixels, w, h, stride in
                guard let rawCtx, let pixels, w > 0, h > 0, stride >= w * 4 else { return }
                let totalBytes = Int(h) * Int(stride)
                let data = Data(bytes: pixels, count: totalBytes)
                let ptr = rawCtx.assumingMemoryBound(to: (data: Data, width: Int, height: Int, stride: Int)?.self)
                ptr.pointee = (data: data, width: Int(w), height: Int(h), stride: Int(stride))
            }, boxPtr)
        }
        guard let captured = snapshot else { return nil }
        return FramebufferImageEncoder.encodePNG(
            fromBGRXData: captured.data,
            width: captured.width,
            height: captured.height,
            stride: captured.stride,
            maxWidth: maxWidth
        )
    }

    public func sendMouse(flags: UInt16, x: UInt16, y: UInt16) {
        guard rdpSession != nil, sessionState.isConnected else { return }
        if flags == 0x0800 {
            inputDispatcher.enqueueMouseMove(x: x, y: y)
        } else {
            inputDispatcher.enqueueMouse(flags: flags, x: x, y: y)
        }
    }

    public func sendExtendedMouse(flags: UInt16, x: UInt16, y: UInt16) {
        guard rdpSession != nil, sessionState.isConnected else { return }
        inputDispatcher.enqueueExtendedMouse(flags: flags, x: x, y: y)
    }

    public func sendWheel(flags: UInt16, x: UInt16 = 0, y: UInt16 = 0) {
        guard rdpSession != nil, sessionState.isConnected else { return }
        inputDispatcher.enqueueWheel(flags: flags, x: x, y: y)
    }

    public func syncKeyboardLockState() {
        guard rdpSession != nil, sessionState.isConnected else { return }
        let capsLockOn = NSEvent.modifierFlags.contains(.capsLock)
        desktopView?.syncCapsLockState(capsLockOn)
        onRailCapsLockSynced?(capsLockOn)
        let toggleFlags: UInt16 = capsLockOn ? 0x0004 : 0x0000
        inputDispatcher.enqueueFocusIn(toggleFlags: toggleFlags)
    }

    public func handleDroppedMacFiles(_ urls: [URL], at remotePoint: (x: UInt16, y: UInt16)?) {
        let localURLs = urls.filter(\.isFileURL)
        guard !localURLs.isEmpty else { return }
        guard profile.clipboardEnabled else {
            showClipboardStatus("请先开启双向剪贴板以拖放文件")
            return
        }
        guard let session = rdpSession, sessionState.isConnected, clipboardReadyReceived else {
            showClipboardStatus("Windows 会话或剪贴板未就绪")
            return
        }

        let itemCount = localURLs.count
        cancelPendingFileTransfers()
        let expectedGen = sessionGeneration
        activeClipboardEnumerationTask = Task { [weak self] in
            let entries = await Task.detached(priority: .userInitiated) {
                ClipboardFileHelper.enumerateLocalFiles(from: localURLs)
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.sessionGeneration == expectedGen,
                  self.profile.clipboardEnabled,
                  self.sessionState.isConnected,
                  let activeSession = self.rdpSession,
                  activeSession == session,
                  !entries.isEmpty else {
                return
            }
            self.announceLocalFiles(entries, on: activeSession)
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled,
                  self.sessionGeneration == expectedGen,
                  self.sessionState.isConnected else {
                return
            }
            if let remotePoint {
                self.sendMouse(flags: 0x0800, x: remotePoint.x, y: remotePoint.y)
                self.sendMouse(flags: 0x8000 | 0x1000, x: remotePoint.x, y: remotePoint.y)
                self.sendMouse(flags: 0x1000, x: remotePoint.x, y: remotePoint.y)
                try? await Task.sleep(nanoseconds: 80_000_000)
                guard !Task.isCancelled,
                      self.sessionGeneration == expectedGen,
                      self.sessionState.isConnected else {
                    return
                }
            }
            self.sendScancodeEvents([
                RDPKeyEvent(scancode: .lCtrl, isDown: true),
                RDPKeyEvent(scancode: .keyV, isDown: true),
                RDPKeyEvent(scancode: .keyV, isDown: false),
                RDPKeyEvent(scancode: .lCtrl, isDown: false)
            ])
            self.showClipboardStatus("已拖放 \(itemCount) 个项目到 Windows（已自动粘贴）")
        }
    }

    public func releaseAllStuckKeys() {
        let events = desktopView?.shortcutTranslator.releaseAllKeys()
            ?? railShortcutTranslator?.releaseAllKeys()
            ?? []
        sendScancodeEvents(events)
    }

    // MARK: - RemoteApp / RAIL Control

    public func executeRemoteApp(_ app: RemoteAppDefinition) {
        guard let session = rdpSession, sessionState.isConnected, launchMode.isRemoteApp else { return }
        let resolvedApp = app.normalizedForExecution()
        railExecError = nil
        let sent = resolvedApp.program.withCString { progC in
            resolvedApp.workingDirectory.withCString { dirC in
                resolvedApp.arguments.withCString { argsC in
                    wim_rdp_rail_execute(session, progC, dirC, argsC)
                }
            }
        }
        AppLogger.rdp.info("RAIL ClientExecute sent=\(sent, privacy: .public)")
        if !sent {
            railExecError = RailExecError(execResult: 0x0006, rawResult: 0, exeOrFile: resolvedApp.program)
        }
    }

    public func activateRailWindow(_ windowId: UInt32, enabled: Bool) {
        guard let session = rdpSession, sessionState.isConnected, launchMode.isRemoteApp else { return }
        _ = wim_rdp_rail_activate_window(session, windowId, enabled)
    }

    public func moveRailWindow(_ windowId: UInt32, remoteRect: CGRect) {
        guard let session = rdpSession, sessionState.isConnected, launchMode.isRemoteApp else { return }
        let left = Int16(clamping: Int(remoteRect.minX.rounded()))
        let top = Int16(clamping: Int(remoteRect.minY.rounded()))
        let right = Int16(clamping: Int(remoteRect.maxX.rounded()))
        let bottom = Int16(clamping: Int(remoteRect.maxY.rounded()))
        _ = wim_rdp_rail_window_move(session, windowId, left, top, right, bottom)
    }

    public func closeRailWindow(_ windowId: UInt32) {
        guard let session = rdpSession, sessionState.isConnected, launchMode.isRemoteApp else { return }
        _ = wim_rdp_rail_syscommand(session, windowId, RailWindowFieldFlags.scClose)
    }

    public func minimizeRailWindow(_ windowId: UInt32) {
        guard let session = rdpSession, sessionState.isConnected, launchMode.isRemoteApp else { return }
        _ = wim_rdp_rail_syscommand(session, windowId, RailWindowFieldFlags.scMinimize)
    }

    public func restoreRailWindow(_ windowId: UInt32) {
        guard let session = rdpSession, sessionState.isConnected, launchMode.isRemoteApp else { return }
        _ = wim_rdp_rail_syscommand(session, windowId, RailWindowFieldFlags.scRestore)
    }

    public func clearRailExecError() {
        railExecError = nil
    }

    public func requestRailAppId(_ windowId: UInt32) {
        guard let session = rdpSession, sessionState.isConnected, launchMode.isRemoteApp, windowId != 0 else { return }
        _ = wim_rdp_rail_get_appid(session, windowId)
    }

    public func sendCtrlAltDel() {
        sendScancodeEvents(ShortcutTranslator.ctrlAltDelSequence())
    }

    public func sendWindowsKey() {
        sendScancodeEvents(ShortcutTranslator.windowsKeySequence())
    }

    public func sendAltTab() {
        sendScancodeEvents(ShortcutTranslator.altTabSequence())
    }

    public func sendAltF4() {
        sendScancodeEvents(ShortcutTranslator.altF4Sequence())
    }

    public func sendPrintScreen() {
        sendScancodeEvents(ShortcutTranslator.printScreenSequence())
    }

    public func syncClipboardFromMacIfNeeded(force: Bool = false) {
        guard profile.clipboardEnabled,
              sessionState.isConnected,
              clipboardReadyReceived,
              let session = rdpSession else { return }

        let isOwner = SessionWindowManager.shared.isDesignatedClipboardOwner(for: profile.id)
        if !isOwner {
            if !didLogBackgroundClipboardSkip {
                didLogBackgroundClipboardSkip = true
                AppLogger.clipboard.info(
                    "Deferring Mac->Windows clipboard sync on non-active session gen=\(self.sessionGeneration, privacy: .public)"
                )
            }
            return
        }
        didLogBackgroundClipboardSkip = false

        let pb = NSPasteboard.general
        let currentChangeCount = pb.changeCount
        guard force || currentChangeCount != lastPasteboardChangeCount else { return }

        if !clipboardMonitor.canSendClientFormatListImmediately {
            clipboardMonitor.markDeferredOutgoingSync()
            return
        }

        lastPasteboardChangeCount = currentChangeCount

        let fileURLs = (pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL])?.filter(\.isFileURL) ?? []

        if !fileURLs.isEmpty {
            lastInjectedFromWindowsText = nil
            lastInjectedFromWindowsImageDigest = nil
            let normalizedPaths = fileURLs.map { $0.standardizedFileURL.path }
            if normalizedPaths == lastInjectedFromWindowsFilePaths {
                return
            }
            lastInjectedFromWindowsFilePaths = nil

            cancelPendingFileTransfers()
            let expectedGen = sessionGeneration
            activeClipboardEnumerationTask = Task { [weak self] in
                let entries = await Task.detached(priority: .userInitiated) {
                    ClipboardFileHelper.enumerateLocalFiles(from: fileURLs)
                }.value
                guard !Task.isCancelled,
                      let self,
                      self.sessionGeneration == expectedGen,
                      self.profile.clipboardEnabled,
                      self.sessionState.isConnected,
                      let activeSession = self.rdpSession,
                      activeSession == session,
                      !entries.isEmpty else {
                    return
                }
                self.announceLocalFiles(entries, on: activeSession)
            }
            return
        }

        lastInjectedFromWindowsFilePaths = nil
        if let text = pb.string(forType: .string) {
            lastInjectedFromWindowsImageDigest = nil
            if text == lastInjectedFromWindowsText {
                if !force {
                    lastInjectedFromWindowsText = nil
                }
                return
            }
            lastInjectedFromWindowsText = nil

            cancelPendingFileTransfers()
            guard let utf16Data = ClipboardTextCodec.encodeForWindowsIfWithinLimit(text) else {
                AppLogger.clipboard.notice("Skipped outgoing clipboard text exceeding size limit")
                return
            }
            var sent = false
            utf16Data.withUnsafeBytes { rawBuffer in
                guard let ptr = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return }
                sent = wim_rdp_clipboard_announce_utf16(session, ptr, utf16Data.count)
            }
            clipboardMonitor.didSendClientFormatList(ok: sent)
            syncClipboardHealthState()
            return
        }

        lastInjectedFromWindowsText = nil
        let rawPng = pb.data(forType: .png)
        guard let rawImageData = rawPng ?? pb.data(forType: .tiff) ?? pb.data(forType: NSPasteboard.PasteboardType("public.jpeg")) else {
            return
        }

        if let rawPng, ClipboardImageCodec.sha256Digest(rawPng) == lastInjectedFromWindowsImageDigest {
            if !force {
                lastInjectedFromWindowsImageDigest = nil
            }
            return
        }

        cancelPendingFileTransfers()
        let expectedGen = sessionGeneration
        activeClipboardImageTask = Task { [weak self] in
            let encoded = await Task.detached(priority: .userInitiated) {
                ClipboardImageCodec.encodeForWindows(imageData: rawImageData)
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.sessionGeneration == expectedGen,
                  self.profile.clipboardEnabled,
                  self.sessionState.isConnected,
                  let activeSession = self.rdpSession,
                  activeSession == session else {
                return
            }
            guard let encoded else {
                AppLogger.clipboard.notice("Skipped outgoing clipboard image exceeding limits or unsupported format")
                return
            }
            let encodedDigest = ClipboardImageCodec.sha256Digest(encoded.pngData)
            if encodedDigest == self.lastInjectedFromWindowsImageDigest {
                if !force {
                    self.lastInjectedFromWindowsImageDigest = nil
                }
                return
            }
            self.lastInjectedFromWindowsImageDigest = nil
            var sent = false
            encoded.pngData.withUnsafeBytes { pngBuf in
                encoded.dibData.withUnsafeBytes { dibBuf in
                    guard let pngPtr = pngBuf.bindMemory(to: UInt8.self).baseAddress,
                          let dibPtr = dibBuf.bindMemory(to: UInt8.self).baseAddress else {
                        return
                    }
                    sent = wim_rdp_clipboard_announce_image(
                        activeSession,
                        pngPtr,
                        encoded.pngData.count,
                        dibPtr,
                        encoded.dibData.count
                    )
                }
            }
            self.clipboardMonitor.didSendClientFormatList(ok: sent)
            self.syncClipboardHealthState()
        }
    }

    private func announceLocalFiles(_ entries: [LocalClipboardFileEntry], on session: OpaquePointer) {
        var cStrings: [(UnsafeMutablePointer<CChar>, UnsafeMutablePointer<CChar>)] = []
        var cEntries: [WIMLocalClipboardFile] = []
        cStrings.reserveCapacity(entries.count)
        cEntries.reserveCapacity(entries.count)

        for entry in entries {
            guard let lp = strdup(entry.localPath) else { continue }
            guard let rp = strdup(entry.relativeWindowsPath) else {
                free(lp)
                continue
            }
            cStrings.append((lp, rp))
            cEntries.append(
                WIMLocalClipboardFile(
                    localPath: lp,
                    relativeWindowsPath: rp,
                    fileSize: entry.fileSize,
                    lastWriteTimeUnixSec: entry.lastWriteTimeUnixSec,
                    isDirectory: entry.isDirectory
                )
            )
        }

        defer {
            for (lp, rp) in cStrings {
                free(lp)
                free(rp)
            }
        }

        guard !cEntries.isEmpty else { return }
        let sent = cEntries.withUnsafeBufferPointer { buf in
            wim_rdp_clipboard_announce_files(session, buf.baseAddress, buf.count)
        }
        clipboardMonitor.didSendClientFormatList(ok: sent)
        syncClipboardHealthState()
    }

    // MARK: - Private RDP Session Wiring

    private func beginRDPSession(usingReconnectCookie: Bool) {
        pendingTeardownConnectWorkItem?.cancel()
        pendingTeardownConnectWorkItem = nil

        let hadActiveSession = (rdpSession != nil)
        sessionGeneration &+= 1
        let expectedGen = sessionGeneration

        if hadActiveSession {
            // Wait for the previous FreeRDP session (and its cliprdr SVC) to disconnect cleanly
            // before opening a new connection to the same Windows session.
            var launched = false
            let launchOnce: @MainActor () -> Void = { [weak self] in
                guard !launched else { return }
                launched = true
                guard let self, self.sessionGeneration == expectedGen else { return }
                self.pendingTeardownConnectWorkItem?.cancel()
                self.pendingTeardownConnectWorkItem = nil
                self.launchRDPSession(usingReconnectCookie: usingReconnectCookie, expectedGen: expectedGen)
            }
            let timeoutItem = DispatchWorkItem {
                Task { @MainActor in
                    launchOnce()
                }
            }
            pendingTeardownConnectWorkItem = timeoutItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: timeoutItem)
            teardownRDPSession(advanceGeneration: false) {
                launchOnce()
            }
            return
        }

        teardownRDPSession(advanceGeneration: false)
        launchRDPSession(usingReconnectCookie: usingReconnectCookie, expectedGen: expectedGen)
    }

    private func launchRDPSession(usingReconnectCookie: Bool, expectedGen: UInt64) {
        guard sessionGeneration == expectedGen else { return }
        clipboardReadyReceived = false
        clipboardStallBannerDismissed = false
        didLogBackgroundClipboardSkip = false
        clipboardMonitor.resetForNewSession(clipboardEnabled: profile.clipboardEnabled)
        syncClipboardHealthState()
        currentSessionId = nil

        let trimmedHost = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, (1...65535).contains(profile.port) else {
            let action = stateMachine.didDisconnect(
                userInitiated: false,
                isRemoteLogoff: false,
                isAuthFailure: false,
                isCertRejected: false,
                errorMessage: "主机地址或端口配置无效。"
            )
            syncStateFromMachine()
            executeReconnectAction(action)
            return
        }

        if activePassword.isEmpty && profile.savePassword && !lastFailureWasAuth,
           let saved = try? KeychainStore.shared.loadPassword(for: profile.id),
           !saved.isEmpty {
            activePassword = saved
        }
        if activePassword.isEmpty && isReconnectAttempt {
            lastFailureWasAuth = true
            showingPasswordReentry = true
            let action = stateMachine.didDisconnect(
                userInitiated: false,
                isRemoteLogoff: false,
                isAuthFailure: true,
                isCertRejected: false,
                errorMessage: "需要重新输入密码以恢复连接。"
            )
            syncStateFromMachine()
            executeReconnectAction(action)
            return
        }

        let proxy = CallbackProxy(controller: self, generation: expectedGen)
        activeCallbackProxy = proxy

        refreshDesiredDisplayMetricsFromLiveProvider()
        let normalized = CoordinateMapper.normalizeRemoteDimensions(
            logicalSize: desiredLogicalSize,
            backingScaleFactor: desiredBackingScale,
            retinaEnabled: profile.retinaEnabled
        )
        appliedDesktopScaleFactor = normalized.desktopScaleFactor
        lastSentClampedLayout = nil
        awaitingResizeTarget = nil
        let parsed = profile.parsedDomainAndUser
        usedReconnectCookieInCurrentAttempt = usingReconnectCookie && hasReconnectCookie

        var callbacks = WIMRDPCallbacks()
        callbacks.userData = Unmanaged.passUnretained(proxy).toOpaque()
        callbacks.onConnected = { userData, width, height in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleConnected(width: Int(width), height: Int(height))
            }
        }
        callbacks.onDisconnected = { userData, errorCode, errorName, isLogoff, isAuth, isCert, message in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            let errNameStr = errorName.map { String(cString: $0) } ?? ""
            let msgStr = message.map { String(cString: $0) } ?? ""
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleDisconnected(
                    errorCode: errorCode,
                    errorName: errNameStr,
                    isRemoteLogoff: isLogoff,
                    isAuthFailure: isAuth,
                    isCertRejected: isCert,
                    message: msgStr
                )
            }
        }
        callbacks.onDesktopResize = { userData, width, height in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleDesktopResize(width: Int(width), height: Int(height))
            }
        }
        callbacks.onFrameUpdated = { userData, _, _, _, _ in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            proxy.controller?.frameTargetBox.markDirty()
        }
        callbacks.onDisplayControlReady = { userData, _ in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleDisplayControlReady()
            }
        }
        callbacks.onVerifyCertificate = { userData, host, port, cn, subject, issuer, fp, _ in
            guard let userData else { return 0 }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            guard let controller = proxy.controller else { return 0 }
            return controller.verifyCertificateSync(
                host: host.map { String(cString: $0) } ?? "",
                port: Int(port),
                commonName: cn.map { String(cString: $0) } ?? "",
                subject: subject.map { String(cString: $0) } ?? "",
                issuer: issuer.map { String(cString: $0) } ?? "",
                fingerprint: fp.map { String(cString: $0) } ?? "",
                changedFromOldFingerprint: nil,
                gate: proxy.certGate,
                generation: proxy.generation
            )
        }
        callbacks.onVerifyChangedCertificate = { userData, host, port, cn, subject, issuer, newFp, _, _, oldFp, _ in
            guard let userData else { return 0 }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            guard let controller = proxy.controller else { return 0 }
            return controller.verifyCertificateSync(
                host: host.map { String(cString: $0) } ?? "",
                port: Int(port),
                commonName: cn.map { String(cString: $0) } ?? "",
                subject: subject.map { String(cString: $0) } ?? "",
                issuer: issuer.map { String(cString: $0) } ?? "",
                fingerprint: newFp.map { String(cString: $0) } ?? "",
                changedFromOldFingerprint: oldFp.map { String(cString: $0) } ?? "",
                gate: proxy.certGate,
                generation: proxy.generation
            )
        }
        callbacks.onClipboardDataReceived = { userData, dataPtr, byteLength in
            guard let userData, let dataPtr, byteLength > 0 else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            let data = Data(bytes: dataPtr, count: byteLength)
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleClipboardDataFromWindows(data)
            }
        }
        callbacks.onClipboardImageReceived = { userData, dataPtr, byteLength, isPng in
            guard let userData, let dataPtr, byteLength > 0 else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            let data = Data(bytes: dataPtr, count: byteLength)
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleClipboardImageFromWindows(data, isPng: isPng)
            }
        }
        callbacks.onClipboardReady = { userData in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleClipboardReady()
            }
        }
        callbacks.onClipboardFilesAnnounced = { userData, itemsPtr, count in
            guard let userData, let itemsPtr, count > 0 else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            var entries: [RemoteClipboardFileEntry] = []
            entries.reserveCapacity(count)
            for item in UnsafeBufferPointer(start: itemsPtr, count: count) {
                let path = item.relativePath.map { String(cString: $0) } ?? ""
                entries.append(
                    RemoteClipboardFileEntry(
                        listIndex: item.listIndex,
                        relativePath: path,
                        fileSize: item.fileSize,
                        hasFileSize: item.hasFileSize,
                        isDirectory: item.isDirectory
                    )
                )
            }
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleClipboardFilesAnnounced(entries)
            }
        }
        callbacks.onClipboardFileContentsResponse = { userData, streamId, ok, dataPtr, byteLength in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            let payload: Data?
            if ok {
                payload = (byteLength > 0 && dataPtr != nil)
                    ? Data(bytes: dataPtr!, count: byteLength)
                    : Data()
            } else {
                payload = nil
            }
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleClipboardFileContentsResponse(streamId: streamId, data: payload)
            }
        }
        callbacks.onSessionInfo = { userData, sessionId, hasCookie, logonId, randomBitsPtr in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            var bits: [UInt8]?
            if hasCookie, let randomBitsPtr {
                bits = Array(UnsafeBufferPointer(start: randomBitsPtr, count: 16))
            }
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleSessionInfo(sessionId: sessionId, hasCookie: hasCookie, logonId: logonId, randomBits: bits)
            }
        }
        callbacks.onRailReady = { userData in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleRailReady()
            }
        }
        callbacks.onRailExecResult = { userData, execResult, rawResult, exePtr in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            let exeStr = exePtr.map { String(cString: $0) } ?? ""
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleRailExecResult(execResult: execResult, rawResult: rawResult, exeOrFile: exeStr)
            }
        }
        callbacks.onRailWindowState = { userData, statePtr in
            guard let userData, let statePtr else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            let s = statePtr.pointee
            let titleStr = s.title.map { String(cString: $0) } ?? ""
            let payload = RailWindowUpdatePayload(
                windowId: s.windowId,
                ownerWindowId: s.ownerWindowId,
                fieldFlags: s.fieldFlags,
                style: s.style,
                extendedStyle: s.extendedStyle,
                showState: s.showState,
                title: titleStr,
                windowOffsetX: s.windowOffsetX,
                windowOffsetY: s.windowOffsetY,
                windowWidth: s.windowWidth,
                windowHeight: s.windowHeight,
                visibleOffsetX: s.visibleOffsetX,
                visibleOffsetY: s.visibleOffsetY,
                clientOffsetX: s.clientOffsetX,
                clientOffsetY: s.clientOffsetY,
                clientAreaWidth: s.clientAreaWidth,
                clientAreaHeight: s.clientAreaHeight,
                isNew: s.isNew
            )
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleRailWindowState(payload)
            }
        }
        callbacks.onRailWindowDeleted = { userData, windowId in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleRailWindowDeleted(windowId)
            }
        }
        callbacks.onRailZOrderChanged = { userData, activeWindowId, windowIdsPtr, count in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            var ids: [UInt32] = []
            if let windowIdsPtr, count > 0 {
                ids = Array(UnsafeBufferPointer(start: windowIdsPtr, count: count))
            }
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.onRailZOrderChanged?(activeWindowId, ids)
            }
        }
        callbacks.onRailWindowIcon = { userData, iconPtr in
            guard let userData, let iconPtr else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            let ic = iconPtr.pointee
            let bitsColor = (ic.bitsColor != nil && ic.cbBitsColor > 0)
                ? Data(bytes: ic.bitsColor, count: Int(ic.cbBitsColor))
                : Data()
            let bitsMask = (ic.bitsMask != nil && ic.cbBitsMask > 0)
                ? Data(bytes: ic.bitsMask, count: Int(ic.cbBitsMask))
                : Data()
            let colorTable = (ic.colorTable != nil && ic.cbColorTable > 0)
                ? Data(bytes: ic.colorTable, count: Int(ic.cbColorTable))
                : Data()
            let payload = RailWindowIconPayload(
                windowId: ic.windowId,
                cacheId: ic.cacheId,
                cacheEntry: ic.cacheEntry,
                bpp: ic.bpp,
                width: ic.width,
                height: ic.height,
                isBig: ic.isBig,
                bitsColor: bitsColor,
                bitsMask: bitsMask,
                colorTable: colorTable
            )
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleRailWindowIcon(payload)
            }
        }
        callbacks.onRailWindowCachedIcon = { userData, windowId, cacheId, cacheEntry, isBig in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleRailWindowCachedIcon(
                    windowId: windowId,
                    cacheId: cacheId,
                    cacheEntry: cacheEntry,
                    isBig: isBig
                )
            }
        }
        callbacks.onRailAppId = { userData, windowId, appIdPtr in
            guard let userData, let appIdPtr else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            let appId = String(cString: appIdPtr)
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleRailAppId(windowId: windowId, appId: appId)
            }
        }
        callbacks.onPointerSet = { userData, pixelsPtr, width, height, hotX, hotY in
            guard let userData, let pixelsPtr, width > 0, height > 0 else { return }
            let byteCount = Int(width) * Int(height) * 4
            guard byteCount > 0 else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            let data = Data(bytes: pixelsPtr, count: byteCount)
            let w = Int(width)
            let h = Int(height)
            let hx = Int(hotX)
            let hy = Int(hotY)
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handlePointerSet(bgraData: data, width: w, height: h, hotX: hx, hotY: hy)
            }
        }
        callbacks.onPointerSetNull = { userData in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.applyRemoteCursorState(.hidden)
            }
        }
        callbacks.onPointerSetDefault = { userData in
            guard let userData else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.applyRemoteCursorState(.defaultArrow)
            }
        }
        callbacks.onClipboardEvent = { userData, eventPtr in
            guard let userData, let eventPtr else { return }
            let proxy = Unmanaged<CallbackProxy>.fromOpaque(userData).takeUnretainedValue()
            let gen = proxy.generation
            let event = eventPtr.pointee
            Task { @MainActor in
                guard let controller = proxy.controller, controller.sessionGeneration == gen else { return }
                controller.handleClipboardEvent(event)
            }
        }

        let appSpec = isReconnectAttempt ? nil : launchMode.remoteApp?.normalizedForExecution()
        let railProgram = appSpec?.program ?? ""
        let railWorkDir = appSpec?.workingDirectory ?? ""
        let railArgs = appSpec?.arguments ?? ""
        let rawSharedPath = profile.sharedFolderPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let validSharedPath: String = (!rawSharedPath.isEmpty && FileManager.default.fileExists(atPath: rawSharedPath))
            ? rawSharedPath
            : ""
        let validSharedName: String = validSharedPath.isEmpty
            ? ""
            : Self.sanitizedDriveShareName(for: validSharedPath)

        let createdSession: OpaquePointer? = trimmedHost.withCString { hostC in
            parsed.user.withCString { userC in
                activePassword.withCString { passC in
                    parsed.domain.withCString { domainC in
                        railProgram.withCString { railProgC in
                            railWorkDir.withCString { railDirC in
                                railArgs.withCString { railArgsC in
                                    validSharedPath.withCString { sharePathC in
                                        validSharedName.withCString { shareNameC in
                                            var config = WIMRDPConfig()
                                            config.host = hostC
                                            config.port = UInt16(profile.port)
                                            config.username = userC
                                            config.password = passC
                                            config.domain = domainC
                                            config.initialWidth = UInt32(normalized.width)
                                            config.initialHeight = UInt32(normalized.height)
                                            config.desktopScaleFactor = UInt32(normalized.desktopScaleFactor)
                                            config.clipboardEnabled = profile.clipboardEnabled
                                            config.hasReconnectCookie = usingReconnectCookie && hasReconnectCookie
                                            config.reconnectLogonId = reconnectLogonId
                                            config.remoteAppMode = launchMode.isRemoteApp
                                            config.remoteAppProgram = railProgC
                                            config.remoteAppWorkingDir = railDirC
                                            config.remoteAppArguments = railArgsC
                                            config.audioEnabled = profile.audioEnabled
                                            config.sharedFolderPath = validSharedPath.isEmpty ? nil : sharePathC
                                            config.sharedFolderName = validSharedName.isEmpty ? nil : shareNameC
                                            if config.hasReconnectCookie {
                                                withUnsafeMutableBytes(of: &config.reconnectRandomBits) { dst in
                                                    reconnectRandomBits.withUnsafeBytes { src in
                                                        dst.copyMemory(from: src)
                                                    }
                                                }
                                            }
                                            return wim_rdp_session_create(&config, callbacks)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        guard let createdSession else {
            let action = stateMachine.didDisconnect(
                userInitiated: false,
                isRemoteLogoff: false,
                isAuthFailure: false,
                isCertRejected: false,
                errorMessage: "初始化 RDP 会话失败"
            )
            syncStateFromMachine()
            executeReconnectAction(action)
            return
        }

        rdpSession = createdSession
        inputDispatcher.attach(session: createdSession)
        desktopView?.attachSession(createdSession)
        if !wim_rdp_connect(createdSession) {
            teardownRDPSession()
            let action = stateMachine.didDisconnect(
                userInitiated: false,
                isRemoteLogoff: false,
                isAuthFailure: false,
                isCertRejected: false,
                errorMessage: "启动连接线程失败"
            )
            syncStateFromMachine()
            executeReconnectAction(action)
        }
    }

    private func teardownRDPSession(
        flushPendingInput: Bool = false,
        advanceGeneration: Bool = true,
        onComplete: (@MainActor @Sendable () -> Void)? = nil
    ) {
        if advanceGeneration {
            sessionGeneration &+= 1
            pendingTeardownConnectWorkItem?.cancel()
            pendingTeardownConnectWorkItem = nil
        }
        cancelPendingFileTransfers()
        stopClipboardPolling()
        resizeDebounceWorkItem?.cancel()
        resizeWatchdogWorkItem?.cancel()
        awaitingResizeTarget = nil
        lastSentClampedLayout = nil
        wakeConnectWorkItem?.cancel()
        wakeConnectWorkItem = nil
        displayControlSupported = false
        clipboardReadyReceived = false
        clipboardMonitor.didSessionDisconnect()
        syncClipboardHealthState()
        railReady = false
        railExecError = nil
        railWindows.removeAll()
        railIconCache.clear()
        onRailWindowsUpdated?([:])
        pendingCertificateChallenge = nil
        awaitingCertResolution = false
        activeCertGate?.cancelAll()
        activeCertGate = nil
        activeCallbackProxy?.certGate.cancelAll()
        if flushPendingInput {
            inputDispatcher.enqueueDetach()
        } else {
            inputDispatcher.detachImmediately()
        }
        desktopView?.resetRemoteCursorToDefault()
        desktopView?.attachSession(nil)
        if let session = rdpSession {
            let box = SessionDestroyBox(session: session, proxy: activeCallbackProxy)
            let dispatcher = inputDispatcher
            rdpSession = nil
            activeCallbackProxy = nil
            DispatchQueue.global(qos: .userInitiated).async {
                if !flushPendingInput {
                    wim_rdp_disconnect(box.session)
                }
                dispatcher.drainSync()
                withExtendedLifetime(box.proxy) {
                    wim_rdp_session_destroy(box.session)
                }
                if let onComplete {
                    Task { @MainActor in
                        onComplete()
                    }
                }
            }
        } else {
            activeCallbackProxy = nil
            onComplete?()
        }
    }

    // MARK: - Worker Callback Handlers

    private func handleConnected(width: Int, height: Int) {
        remoteSize = CGSize(width: width, height: height)
        AppLogger.rdp.info("Connected desktop \(width, privacy: .public)x\(height, privacy: .public), dispReady=\(self.displayControlSupported, privacy: .public)")
        stateMachine.didConnect(
            sessionId: currentSessionId,
            wasReconnectAttempt: isReconnectAttempt,
            usedReconnectCookie: usedReconnectCookieInCurrentAttempt
        )
        isReconnectAttempt = false
        usedReconnectCookieInCurrentAttempt = false
        syncStateFromMachine()
        scheduleAutoDismissForRestoredNotice()
        clipboardMonitor.didSessionConnect()
        syncClipboardHealthState()
        startClipboardPollingIfNeeded()
        if clipboardMonitor.state == .healthy && clipboardMonitor.consumeDeferredOutgoingSync() {
            syncClipboardFromMacIfNeeded(force: true)
        }

        var updated = profile
        updated.lastConnectedAt = Date()
        profile = updated
        onProfileUpdated(updated)

        if displayControlSupported {
            sendCurrentMonitorLayout()
        }
    }

    private func handleDisconnected(
        errorCode: UInt32,
        errorName: String,
        isRemoteLogoff: Bool,
        isAuthFailure: Bool,
        isCertRejected: Bool,
        message: String
    ) {
        let failedWithReconnectCookie = usedReconnectCookieInCurrentAttempt
        usedReconnectCookieInCurrentAttempt = false

        stopClipboardPolling()
        releaseAllStuckKeys()
        teardownRDPSession()

        let isIdleTimeout = !isRemoteLogoff && (
            errorName.localizedCaseInsensitiveContains("IDLE_TIMEOUT") || errorCode == 0x00010003
        )
        let isDisconnectedByOtherConnection = !isRemoteLogoff &&
            ReconnectStateMachine.isDisconnectedByOtherConnection(
                errorCode: errorCode,
                errorName: errorName
            )
        let effectiveAuthFailure = ReconnectStateMachine.shouldTreatAsAuthFailure(
            isAuthFailure: isAuthFailure,
            failedWithReconnectCookie: failedWithReconnectCookie,
            hasPasswordInMemory: !activePassword.isEmpty
        )

        lastFailureWasAuth = effectiveAuthFailure
        if effectiveAuthFailure {
            activePassword = ""
        }

        if ReconnectStateMachine.shouldClearReconnectCookie(
            isRemoteLogoff: isRemoteLogoff,
            isIdleTimeout: isIdleTimeout,
            failedWithReconnectCookie: failedWithReconnectCookie,
            isDisconnectedByOtherConnection: isDisconnectedByOtherConnection
        ) {
            hasReconnectCookie = false
            reconnectLogonId = 0
            reconnectRandomBits = [UInt8](repeating: 0, count: 16)
        }
        if isRemoteLogoff {
            currentSessionId = nil
        }

        AppLogger.rdp.info("Session disconnected code=\(errorCode, privacy: .public) name=\(errorName, privacy: .public) logoff=\(isRemoteLogoff, privacy: .public) idle=\(isIdleTimeout, privacy: .public) otherConn=\(isDisconnectedByOtherConnection, privacy: .public) cookieFailed=\(failedWithReconnectCookie, privacy: .public)")

        if isIdleTimeout && !userInitiatedDisconnect {
            let action = stateMachine.didDisconnectByIdleTimeout()
            syncStateFromMachine()
            executeReconnectAction(action)
            return
        }

        if isDisconnectedByOtherConnection && !userInitiatedDisconnect {
            AppLogger.session.notice("Session was taken over by another RDP connection; halting auto-reconnect to avoid session ping-pong")
            let action = stateMachine.didDisconnectByOtherConnection()
            syncStateFromMachine()
            executeReconnectAction(action)
            return
        }

        let friendlyError = humanReadableError(
            errorCode: errorCode,
            isAuthFailure: effectiveAuthFailure,
            isCertRejected: isCertRejected,
            fallback: message
        )

        let action = stateMachine.didDisconnect(
            userInitiated: userInitiatedDisconnect,
            isRemoteLogoff: isRemoteLogoff,
            isAuthFailure: effectiveAuthFailure,
            isCertRejected: isCertRejected,
            errorMessage: friendlyError
        )
        syncStateFromMachine()
        executeReconnectAction(action)
    }

    private func handleDesktopResize(width: Int, height: Int) {
        remoteSize = CGSize(width: width, height: height)
        if width > 0 && height > 0 {
            awaitingResizeTarget = nil
            resizeWatchdogWorkItem?.cancel()
        }
        stateMachine.updateDisplayMode(.native)
        syncStateFromMachine()
    }

    private func handleDisplayControlReady() {
        AppLogger.rdp.info("Display control channel ready")
        displayControlSupported = true
        if sessionState.isConnected {
            sendCurrentMonitorLayout()
        }
    }

    private func handleSessionInfo(sessionId: UInt32, hasCookie: Bool, logonId: UInt32, randomBits: [UInt8]?) {
        if sessionId != 0 {
            currentSessionId = sessionId
            stateMachine.didReceiveSessionId(sessionId)
            syncStateFromMachine()
            scheduleAutoDismissForRestoredNotice()
        }
        if hasCookie, let randomBits, randomBits.count == 16 {
            hasReconnectCookie = true
            reconnectLogonId = logonId
            reconnectRandomBits = randomBits
        }
    }

    private func handleRailReady() {
        railReady = true
        AppLogger.rdp.info("RemoteApp RAIL channel ready")
    }

    private func handleRailExecResult(execResult: UInt16, rawResult: UInt32, exeOrFile: String) {
        if execResult == 0 {
            railExecError = nil
            AppLogger.rdp.info("RemoteApp executed successfully")
        } else {
            AppLogger.rdp.error("RemoteApp execute failed code=\(execResult, privacy: .public) raw=\(rawResult, privacy: .public)")
            railExecError = RailExecError(execResult: execResult, rawResult: rawResult, exeOrFile: exeOrFile)
        }
        onRailExecResult?(execResult, rawResult, exeOrFile)
    }

    private func handleRailWindowState(_ update: RailWindowUpdatePayload) {
        var model = railWindows[update.windowId] ?? RailWindowModel(windowId: update.windowId)
        model.apply(update)
        railWindows[update.windowId] = model
        onRailWindowsUpdated?(railWindows)
    }

    private func handleRailWindowDeleted(_ windowId: UInt32) {
        railWindows.removeValue(forKey: windowId)
        onRailWindowsUpdated?(railWindows)
    }

    private func handleRailWindowIcon(_ payload: RailWindowIconPayload) {
        if let cgImage = RailIconDecoder.decodeIcon(payload) {
            railIconCache.store(cgImage, cacheId: payload.cacheId, cacheEntry: payload.cacheEntry)
            onRailWindowIconUpdated?(payload.windowId, cgImage, payload.isBig)
        }
    }

    private func handleRailWindowCachedIcon(windowId: UInt32, cacheId: UInt32, cacheEntry: UInt32, isBig: Bool) {
        if let cgImage = railIconCache.lookup(cacheId: cacheId, cacheEntry: cacheEntry) {
            onRailWindowIconUpdated?(windowId, cgImage, isBig)
        }
    }

    private func handleRailAppId(windowId: UInt32, appId: String) {
        let trimmed = appId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onRailAppIdReceived?(windowId, trimmed)
    }

    private func handleClipboardDataFromWindows(_ utf16Data: Data) {
        guard profile.clipboardEnabled, sessionState.isConnected else { return }
        guard SessionWindowManager.shared.isDesignatedClipboardOwner(for: profile.id) else {
            AppLogger.clipboard.info(
                "Ignored remote clipboard text from background non-active session gen=\(self.sessionGeneration, privacy: .public) bytes=\(utf16Data.count, privacy: .public)"
            )
            return
        }
        guard let decoded = ClipboardTextCodec.decodeFromWindows(utf16Data) else { return }
        cancelPendingFileTransfers()

        AppLogger.clipboard.info("Applied remote clipboard text gen=\(self.sessionGeneration, privacy: .public) bytes=\(utf16Data.count, privacy: .public)")
        lastInjectedFromWindowsFilePaths = nil
        lastInjectedFromWindowsImageDigest = nil
        lastInjectedFromWindowsText = decoded
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(decoded, forType: .string)
        lastPasteboardChangeCount = pb.changeCount
        SessionWindowManager.shared.recordRemoteClipboardWrite(by: profile.id)
    }

    private func handleClipboardImageFromWindows(_ rawData: Data, isPng: Bool) {
        guard profile.clipboardEnabled, sessionState.isConnected else { return }
        guard SessionWindowManager.shared.isDesignatedClipboardOwner(for: profile.id) else {
            AppLogger.clipboard.info(
                "Ignored remote clipboard image from background non-active session gen=\(self.sessionGeneration, privacy: .public) bytes=\(rawData.count, privacy: .public)"
            )
            return
        }
        cancelPendingFileTransfers()
        let expectedGen = sessionGeneration

        activeClipboardImageTask = Task { [weak self] in
            let pngData = await Task.detached(priority: .userInitiated) {
                ClipboardImageCodec.decodeFromWindows(rawData, isPng: isPng)
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.sessionGeneration == expectedGen,
                  self.profile.clipboardEnabled,
                  self.sessionState.isConnected,
                  let pngData else {
                return
            }

            let tiffData = await Task.detached(priority: .userInitiated) {
                NSImage(data: pngData)?.tiffRepresentation
            }.value
            guard !Task.isCancelled,
                  self.sessionGeneration == expectedGen,
                  self.profile.clipboardEnabled,
                  self.sessionState.isConnected,
                  SessionWindowManager.shared.isDesignatedClipboardOwner(for: self.profile.id) else {
                return
            }

            let digest = ClipboardImageCodec.sha256Digest(pngData)
            self.lastInjectedFromWindowsText = nil
            self.lastInjectedFromWindowsFilePaths = nil
            self.lastInjectedFromWindowsImageDigest = digest

            let item = NSPasteboardItem()
            item.setData(pngData, forType: .png)
            if let tiffData {
                item.setData(tiffData, forType: .tiff)
            }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([item])
            self.lastPasteboardChangeCount = pb.changeCount
            SessionWindowManager.shared.recordRemoteClipboardWrite(by: self.profile.id)

            AppLogger.clipboard.info("Applied remote clipboard image gen=\(self.sessionGeneration, privacy: .public) bytes=\(pngData.count, privacy: .public)")
            self.showClipboardStatus("已同步远端图片，可在 Mac 粘贴")
        }
    }

    private func handleClipboardReady() {
        clipboardReadyReceived = true
        AppLogger.clipboard.info(
            "Clipboard MonitorReady handled gen=\(self.sessionGeneration, privacy: .public) connected=\(self.sessionState.isConnected, privacy: .public) state=\(self.clipboardMonitor.state.diagnosticName, privacy: .public)"
        )
        // Outgoing Mac clipboard sync is intentionally deferred until the initial empty
        // ClientFormatList receives ServerFormatListResponse (handled in handleClipboardEvent)
        // so we never send back-to-back unacknowledged FormatList PDUs to Windows rdpclip.exe.
    }

    private func handleClipboardEvent(_ event: WIMClipboardEvent) {
        let wasStalled = clipboardMonitor.state.isStalled
        let gen = sessionGeneration

        switch event.kind {
        case WIM_CLIP_EVENT_CHANNEL_CONNECTED:
            AppLogger.clipboard.info("cliprdr channel_connected gen=\(gen, privacy: .public)")
            clipboardMonitor.didChannelConnected()

        case WIM_CLIP_EVENT_CHANNEL_DISCONNECTED:
            AppLogger.clipboard.notice("cliprdr channel_disconnected gen=\(gen, privacy: .public)")
            clipboardReadyReceived = false
            clipboardMonitor.didChannelDisconnected()

        case WIM_CLIP_EVENT_SERVER_CAPS:
            AppLogger.clipboard.info(
                "cliprdr server_caps gen=\(gen, privacy: .public) flags=0x\(String(event.flags, radix: 16), privacy: .public)"
            )

        case WIM_CLIP_EVENT_MONITOR_READY:
            AppLogger.clipboard.info(
                "cliprdr monitor_ready gen=\(gen, privacy: .public) ok=\(event.ok, privacy: .public) seq=\(event.seq, privacy: .public) flags=0x\(String(event.flags, radix: 16), privacy: .public) rc=\(event.rc, privacy: .public)"
            )
            if event.ok {
                clipboardReadyReceived = true
            }
            clipboardMonitor.didReceiveMonitorReady(ok: event.ok)

        case WIM_CLIP_EVENT_CLIENT_FORMAT_LIST_SENT:
            AppLogger.clipboard.info(
                "cliprdr client_format_list_sent gen=\(gen, privacy: .public) ok=\(event.ok, privacy: .public) seq=\(event.seq, privacy: .public) count=\(event.formatCount, privacy: .public) fmt=0x\(String(event.formatId, radix: 16), privacy: .public) enc=\(event.encoding, privacy: .public) bytes=\(event.byteLength, privacy: .public) rc=\(event.rc, privacy: .public)"
            )

        case WIM_CLIP_EVENT_SERVER_FORMAT_LIST_RESPONSE:
            if event.ok {
                AppLogger.clipboard.info(
                    "cliprdr server_format_list_response gen=\(gen, privacy: .public) ok=true seq=\(event.seq, privacy: .public) flags=0x\(String(event.flags, radix: 16), privacy: .public)"
                )
            } else {
                AppLogger.clipboard.notice(
                    "cliprdr server_format_list_response gen=\(gen, privacy: .public) ok=false seq=\(event.seq, privacy: .public) flags=0x\(String(event.flags, radix: 16), privacy: .public)"
                )
            }
            let shouldFlush = clipboardMonitor.didReceiveServerFormatListResponse(ok: event.ok)
            if clipboardMonitor.state == .healthy {
                clipboardReadyReceived = true
            }
            syncClipboardHealthState()
            if wasStalled && clipboardMonitor.state == .healthy {
                clipboardStallBannerDismissed = false
                AppLogger.clipboard.info("cliprdr recovered gen=\(gen, privacy: .public) via=format_list_response")
                showClipboardStatus("剪贴板同步已恢复")
            }
            if shouldFlush && sessionState.isConnected && profile.clipboardEnabled {
                syncClipboardFromMacIfNeeded(force: true)
            }
            return

        case WIM_CLIP_EVENT_SERVER_FORMAT_LIST_RECEIVED:
            AppLogger.clipboard.info(
                "cliprdr server_format_list_received gen=\(gen, privacy: .public) ok=\(event.ok, privacy: .public) count=\(event.formatCount, privacy: .public) selectedFmt=0x\(String(event.formatId, radix: 16), privacy: .public) enc=\(event.encoding, privacy: .public) rc=\(event.rc, privacy: .public)"
            )
            clipboardMonitor.didReceiveServerFormatList()

        case WIM_CLIP_EVENT_CLIENT_FORMAT_DATA_REQUEST_SENT:
            AppLogger.clipboard.info(
                "cliprdr client_format_data_request_sent gen=\(gen, privacy: .public) ok=\(event.ok, privacy: .public) seq=\(event.seq, privacy: .public) fmt=0x\(String(event.formatId, radix: 16), privacy: .public) enc=\(event.encoding, privacy: .public) rc=\(event.rc, privacy: .public)"
            )
            clipboardMonitor.didSendFormatDataRequest(ok: event.ok)

        case WIM_CLIP_EVENT_SERVER_FORMAT_DATA_RESPONSE:
            if event.ok {
                AppLogger.clipboard.info(
                    "cliprdr server_format_data_response gen=\(gen, privacy: .public) ok=true seq=\(event.seq, privacy: .public) fmt=0x\(String(event.formatId, radix: 16), privacy: .public) enc=\(event.encoding, privacy: .public) bytes=\(event.byteLength, privacy: .public)"
                )
            } else {
                AppLogger.clipboard.notice(
                    "cliprdr server_format_data_response gen=\(gen, privacy: .public) ok=false seq=\(event.seq, privacy: .public) fmt=0x\(String(event.formatId, radix: 16), privacy: .public) enc=\(event.encoding, privacy: .public) flags=0x\(String(event.flags, radix: 16), privacy: .public)"
                )
            }
            clipboardMonitor.didReceiveFormatDataResponse(ok: event.ok)

        case WIM_CLIP_EVENT_SERVER_FORMAT_DATA_REQUEST:
            AppLogger.clipboard.info(
                "cliprdr server_format_data_request gen=\(gen, privacy: .public) ok=\(event.ok, privacy: .public) fmt=0x\(String(event.formatId, radix: 16), privacy: .public) bytes=\(event.byteLength, privacy: .public) rc=\(event.rc, privacy: .public)"
            )

        case WIM_CLIP_EVENT_REINIT_SENT:
            AppLogger.clipboard.info(
                "cliprdr reinit_sent gen=\(gen, privacy: .public) ok=\(event.ok, privacy: .public) seq=\(event.seq, privacy: .public) flags=0x\(String(event.flags, radix: 16), privacy: .public) rc=\(event.rc, privacy: .public)"
            )

        default:
            break
        }

        syncClipboardHealthState()
        if wasStalled && (clipboardMonitor.state == .healthy || clipboardMonitor.state == .awaitingInitialAck) {
            clipboardStallBannerDismissed = false
            AppLogger.clipboard.info("cliprdr recovered gen=\(gen, privacy: .public) state=\(self.clipboardMonitor.state.diagnosticName, privacy: .public)")
            showClipboardStatus("剪贴板同步已恢复")
        }
    }

    private func checkClipboardHealthTimeouts() {
        guard profile.clipboardEnabled, sessionState.isConnected else { return }
        let action = clipboardMonitor.evaluateTimeouts()
        switch action {
        case .none:
            break
        case .attemptSoftReinitialize(let reason):
            AppLogger.clipboard.notice(
                "cliprdr timeout detected (\(reason.rawValue, privacy: .public)) gen=\(self.sessionGeneration, privacy: .public); attempting soft reinitialize"
            )
            let sent = rdpSession.map { wim_rdp_clipboard_reinitialize($0) } ?? false
            clipboardMonitor.didSendSoftReinitialize(ok: sent, reason: reason)
            syncClipboardHealthState()
        case .markStalled(let reason):
            clipboardStallBannerDismissed = false
            syncClipboardHealthState()
            AppLogger.clipboard.error(
                "cliprdr channel stalled (\(reason.rawValue, privacy: .public)) gen=\(self.sessionGeneration, privacy: .public) channelConnected=\(self.clipboardMonitor.channelConnected, privacy: .public) monitorReady=\(self.clipboardMonitor.monitorReadyReceived, privacy: .public)"
            )
        }
    }

    private func syncClipboardHealthState() {
        if clipboardHealthState != clipboardMonitor.state {
            clipboardHealthState = clipboardMonitor.state
        }
    }

    private func handleClipboardFileContentsResponse(streamId: UInt32, data: Data?) {
        completePendingFileRequest(streamId: streamId, data: data)
    }

    private func completePendingFileRequest(streamId: UInt32, data: Data?) {
        if let req = pendingFileStreams.removeValue(forKey: streamId) {
            req.timeoutWorkItem.cancel()
            req.continuation.resume(returning: data)
        }
    }

    private func runClipboardFileIO<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            clipboardFileIOQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func handleClipboardFilesAnnounced(_ rawEntries: [RemoteClipboardFileEntry]) {
        guard profile.clipboardEnabled, sessionState.isConnected, rdpSession != nil else { return }
        guard SessionWindowManager.shared.isDesignatedClipboardOwner(for: profile.id) else {
            AppLogger.clipboard.info(
                "Ignored remote clipboard file list from background non-active session gen=\(self.sessionGeneration, privacy: .public) count=\(rawEntries.count, privacy: .public)"
            )
            return
        }

        cancelPendingFileTransfers()
        let expectedGen = sessionGeneration

        activeFileTransferTask = Task { [weak self] in
            guard !Task.isCancelled,
                  let self,
                  self.sessionGeneration == expectedGen,
                  self.profile.clipboardEnabled,
                  self.sessionState.isConnected,
                  let lockSession = self.rdpSession else {
                return
            }

            let sanitized: [(entry: RemoteClipboardFileEntry, relPosix: String)] = rawEntries.compactMap { entry in
                guard let rel = ClipboardFileHelper.sanitizeRelativePath(entry.relativePath) else {
                    return nil
                }
                return (entry, rel)
            }
            guard !sanitized.isEmpty else { return }

            let clipDataId = self.nextClipLockId
            self.nextClipLockId &+= 1
            let locked = wim_rdp_clipboard_lock(lockSession, clipDataId)

            defer {
                if locked,
                   self.sessionGeneration == expectedGen,
                   let currentSession = self.rdpSession {
                    _ = wim_rdp_clipboard_unlock(currentSession, clipDataId)
                }
            }

            var resolvedSizes: [UInt32: UInt64] = [:]
            var totalBytes: UInt64 = 0
            for item in sanitized where !item.entry.isDirectory {
                guard !Task.isCancelled,
                      self.sessionGeneration == expectedGen,
                      self.profile.clipboardEnabled,
                      self.sessionState.isConnected,
                      let activeSession = self.rdpSession else {
                    return
                }
                let fileSize: UInt64
                if item.entry.hasFileSize {
                    fileSize = item.entry.fileSize
                } else {
                    let queried = await self.requestRemoteFileSize(
                        session: activeSession,
                        listIndex: item.entry.listIndex,
                        clipDataId: clipDataId,
                        locked: locked
                    )
                    if Task.isCancelled || self.sessionGeneration != expectedGen { return }
                    guard let queried else {
                        self.showClipboardStatus("读取远端文件大小失败")
                        return
                    }
                    fileSize = queried
                }
                resolvedSizes[item.entry.listIndex] = fileSize
                guard let nextTotal = ClipboardFileHelper.accumulateByteCount(totalBytes, adding: fileSize) else {
                    self.showClipboardStatus("文件超过 512 MB 上限，已取消自动传输")
                    return
                }
                totalBytes = nextTotal
            }

            let stagingDir: URL
            do {
                stagingDir = try await self.runClipboardFileIO {
                    try ClipboardFileHelper.createStagingDirectory()
                }
            } catch {
                AppLogger.clipboard.error("Failed to create clipboard staging dir: \(error.localizedDescription, privacy: .public)")
                self.showClipboardStatus("创建临时文件目录失败")
                return
            }

            guard !Task.isCancelled, self.sessionGeneration == expectedGen else {
                let dirToRemove = stagingDir
                clipboardFileIOQueue.async { try? FileManager.default.removeItem(at: dirToRemove) }
                return
            }

            self.showClipboardStatus("正在同步远端文件...", autoDismiss: false)

            var transferredBytes: UInt64 = 0
            let chunkSize: UInt32 = 262_144

            for item in sanitized {
                if Task.isCancelled || self.sessionGeneration != expectedGen {
                    let dirToRemove = stagingDir
                    clipboardFileIOQueue.async { try? FileManager.default.removeItem(at: dirToRemove) }
                    return
                }

                let destURL = stagingDir.appendingPathComponent(item.relPosix)
                if item.entry.isDirectory {
                    do {
                        try await self.runClipboardFileIO {
                            try FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: true)
                        }
                    } catch {
                        let dirToRemove = stagingDir
                        clipboardFileIOQueue.async { try? FileManager.default.removeItem(at: dirToRemove) }
                        self.showClipboardStatus("创建本地文件夹失败")
                        return
                    }
                    continue
                }

                let expectedSize = resolvedSizes[item.entry.listIndex] ?? 0
                if expectedSize == 0 {
                    let created: Bool = (try? await self.runClipboardFileIO {
                        let fm = FileManager.default
                        try fm.createDirectory(at: destURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        return fm.createFile(atPath: destURL.path, contents: Data())
                    }) ?? false
                    guard created else {
                        let dirToRemove = stagingDir
                        clipboardFileIOQueue.async { try? FileManager.default.removeItem(at: dirToRemove) }
                        self.showClipboardStatus("创建本地空文件失败")
                        return
                    }
                    continue
                }

                final class BackgroundFileWriter: @unchecked Sendable {
                    let handle: FileHandle
                    init(url: URL) throws {
                        let fm = FileManager.default
                        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        guard fm.createFile(atPath: url.path, contents: nil) else {
                            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                        }
                        self.handle = try FileHandle(forWritingTo: url)
                    }
                }

                let writer: BackgroundFileWriter
                do {
                    writer = try await self.runClipboardFileIO {
                        try BackgroundFileWriter(url: destURL)
                    }
                } catch {
                    let dirToRemove = stagingDir
                    clipboardFileIOQueue.async { try? FileManager.default.removeItem(at: dirToRemove) }
                    self.showClipboardStatus("写入本地文件失败")
                    return
                }

                var cancelledOrStale = false
                var failed = false
                var offset: UInt64 = 0
                while offset < expectedSize {
                    guard !Task.isCancelled,
                          self.sessionGeneration == expectedGen,
                          self.profile.clipboardEnabled,
                          self.sessionState.isConnected,
                          let activeSession = self.rdpSession else {
                        cancelledOrStale = true
                        break
                    }
                    let remaining = expectedSize - offset
                    let reqLen = UInt32(min(UInt64(chunkSize), remaining))
                    let chunk = await self.requestRemoteFileRange(
                        session: activeSession,
                        listIndex: item.entry.listIndex,
                        offset: offset,
                        length: reqLen,
                        clipDataId: clipDataId,
                        locked: locked
                    )
                    if Task.isCancelled || self.sessionGeneration != expectedGen {
                        cancelledOrStale = true
                        break
                    }
                    guard let chunk,
                          !chunk.isEmpty,
                          UInt64(chunk.count) <= remaining,
                          let nextTransferred = ClipboardFileHelper.accumulateByteCount(transferredBytes, adding: UInt64(chunk.count)) else {
                        failed = true
                        break
                    }
                    do {
                        try await self.runClipboardFileIO {
                            try writer.handle.write(contentsOf: chunk)
                        }
                    } catch {
                        failed = true
                        break
                    }
                    offset += UInt64(chunk.count)
                    transferredBytes = nextTransferred
                    if totalBytes > 512 * 1024 {
                        let pct = min(100, Int((Double(transferredBytes) / Double(totalBytes)) * 100.0))
                        self.showClipboardStatus("正在同步文件 (\(pct)%)...", autoDismiss: false)
                    }
                }
                _ = try? await self.runClipboardFileIO {
                    try writer.handle.close()
                }

                if cancelledOrStale {
                    let dirToRemove = stagingDir
                    clipboardFileIOQueue.async { try? FileManager.default.removeItem(at: dirToRemove) }
                    return
                }
                if failed {
                    let dirToRemove = stagingDir
                    clipboardFileIOQueue.async { try? FileManager.default.removeItem(at: dirToRemove) }
                    self.showClipboardStatus("文件传输中断")
                    return
                }
            }

            guard !Task.isCancelled,
                  self.sessionGeneration == expectedGen,
                  SessionWindowManager.shared.isDesignatedClipboardOwner(for: self.profile.id) else {
                let dirToRemove = stagingDir
                clipboardFileIOQueue.async { try? FileManager.default.removeItem(at: dirToRemove) }
                return
            }

            let topLevelURLs = ClipboardFileHelper.topLevelStagingURLs(
                in: stagingDir,
                sanitizedRelativePaths: sanitized.map(\.relPosix)
            )
            guard !topLevelURLs.isEmpty else {
                let dirToRemove = stagingDir
                clipboardFileIOQueue.async { try? FileManager.default.removeItem(at: dirToRemove) }
                return
            }

            self.lastInjectedFromWindowsText = nil
            self.lastInjectedFromWindowsImageDigest = nil
            self.lastInjectedFromWindowsFilePaths = topLevelURLs.map { $0.standardizedFileURL.path }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects(topLevelURLs as [NSURL])
            self.lastPasteboardChangeCount = pb.changeCount
            SessionWindowManager.shared.recordRemoteClipboardWrite(by: self.profile.id)

            self.lastStagingDirectoryURL = stagingDir
            DispatchQueue.global(qos: .utility).async {
                ClipboardFileHelper.pruneStaleStagingDirectories(olderThan: 1800)
            }

            AppLogger.clipboard.info("Synced \(topLevelURLs.count, privacy: .public) remote file item(s) to Mac pasteboard")
            self.showClipboardStatus("已同步 \(topLevelURLs.count) 项文件，可在 Mac 粘贴")
        }
    }

    private func awaitRemoteFileStream(_ dispatchRequest: (UInt32) -> Bool) async -> Data? {
        let streamId = nextFileStreamId
        nextFileStreamId &+= 1
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                let timeout = DispatchWorkItem { [weak self] in
                    self?.completePendingFileRequest(streamId: streamId, data: nil)
                }
                self.pendingFileStreams[streamId] = PendingFileRequest(
                    continuation: continuation,
                    timeoutWorkItem: timeout
                )
                DispatchQueue.main.asyncAfter(deadline: .now() + 15.0, execute: timeout)
                if !dispatchRequest(streamId) {
                    self.completePendingFileRequest(streamId: streamId, data: nil)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.completePendingFileRequest(streamId: streamId, data: nil)
            }
        }
    }

    private func requestRemoteFileSize(
        session: OpaquePointer,
        listIndex: UInt32,
        clipDataId: UInt32,
        locked: Bool
    ) async -> UInt64? {
        let data = await awaitRemoteFileStream { streamId in
            wim_rdp_clipboard_request_file_size(session, streamId, listIndex, locked, clipDataId)
        }
        guard let data, data.count >= 8 else { return nil }
        var size: UInt64 = 0
        for i in 0..<8 {
            size |= UInt64(data[i]) << (i * 8)
        }
        return size
    }

    private func requestRemoteFileRange(
        session: OpaquePointer,
        listIndex: UInt32,
        offset: UInt64,
        length: UInt32,
        clipDataId: UInt32,
        locked: Bool
    ) async -> Data? {
        await awaitRemoteFileStream { streamId in
            wim_rdp_clipboard_request_file_range(session, streamId, listIndex, offset, length, locked, clipDataId)
        }
    }

    private func cancelPendingFileTransfers() {
        activeClipboardEnumerationTask?.cancel()
        activeClipboardEnumerationTask = nil
        activeClipboardImageTask?.cancel()
        activeClipboardImageTask = nil
        activeFileTransferTask?.cancel()
        activeFileTransferTask = nil
        let pending = pendingFileStreams
        pendingFileStreams.removeAll()
        for (_, req) in pending {
            req.timeoutWorkItem.cancel()
            req.continuation.resume(returning: nil)
        }
        clipboardStatusDismissTask?.cancel()
        clipboardStatusDismissTask = nil
        clipboardTransferStatus = nil
    }

    private func showClipboardStatus(_ message: String, autoDismiss: Bool = true) {
        clipboardStatusDismissTask?.cancel()
        clipboardStatusDismissTask = nil
        clipboardTransferStatus = message
        guard autoDismiss else { return }
        clipboardStatusDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            self?.clipboardTransferStatus = nil
        }
    }

    nonisolated private func verifyCertificateSync(
        host: String,
        port: Int,
        commonName: String,
        subject: String,
        issuer: String,
        fingerprint: String,
        changedFromOldFingerprint: String?,
        gate: CertDecisionGate,
        generation: UInt64
    ) -> UInt32 {
        let trimmedFingerprint = fingerprint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedFingerprint.isEmpty else { return 0 }
        let eval = trustStore.evaluate(host: host, port: port, fingerprint: trimmedFingerprint)
        if case .trusted = eval {
            return 2
        }

        let challenge: CertificateChallenge
        switch eval {
        case .mismatch(let stored):
            challenge = CertificateChallenge(
                host: host,
                port: port,
                commonName: commonName,
                subject: subject,
                issuer: issuer,
                fingerprint: fingerprint,
                isMismatch: true,
                previousFingerprint: stored.sha256Fingerprint,
                previousTrustedAt: stored.trustedAt
            )
        default:
            challenge = CertificateChallenge(
                host: host,
                port: port,
                commonName: commonName,
                subject: subject,
                issuer: issuer,
                fingerprint: fingerprint,
                isMismatch: changedFromOldFingerprint != nil,
                previousFingerprint: changedFromOldFingerprint,
                previousTrustedAt: nil
            )
        }

        return gate.waitForDecision { [weak self] in
            guard let self, self.sessionGeneration == generation else {
                gate.cancelAll()
                return
            }
            self.activeCertGate = gate
            self.awaitingCertResolution = true
            self.pendingCertificateChallenge = challenge
        }
    }

    // MARK: - System Observers & Timers

    private func setupSystemObservers() {
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.wakeConnectWorkItem?.cancel()
                self.wakeConnectWorkItem = nil
                self.releaseAllStuckKeys()
                let action = self.stateMachine.systemWillSleep()
                self.executeReconnectAction(action)
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let action = self.stateMachine.systemDidWake()
                self.syncStateFromMachine()
                switch action {
                case .connectImmediately:
                    self.teardownRDPSession()
                    self.wakeConnectWorkItem?.cancel()
                    let workItem = DispatchWorkItem { [weak self] in
                        guard let self,
                              !self.userInitiatedDisconnect,
                              self.lastNetworkStatus != .unsatisfied,
                              self.rdpSession == nil,
                              (self.sessionState.isReconnecting || self.sessionState == .connecting) else { return }
                        self.isReconnectAttempt = true
                        self.beginRDPSession(usingReconnectCookie: self.hasReconnectCookie)
                    }
                    self.wakeConnectWorkItem = workItem
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: workItem)
                case .cancelPendingWork:
                    self.executeReconnectAction(.cancelPendingWork)
                    self.teardownRDPSession()
                case .none, .scheduleRetry:
                    break
                }
            }
        }

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            Task { @MainActor in
                guard let self else { return }
                let previousStatus = self.lastNetworkStatus
                self.lastNetworkStatus = status
                let action = self.stateMachine.setNetworkAvailable(status == .satisfied)
                self.syncStateFromMachine()
                if status != .satisfied {
                    self.reconnectTimer?.invalidate()
                    self.reconnectTimer = nil
                    self.wakeConnectWorkItem?.cancel()
                    self.wakeConnectWorkItem = nil
                    return
                }
                guard previousStatus != .satisfied else { return }
                guard self.rdpSession == nil else { return }
                if action == .connectImmediately {
                    self.reconnectTimer?.invalidate()
                    self.reconnectTimer = nil
                    self.wakeConnectWorkItem?.cancel()
                    self.wakeConnectWorkItem = nil
                    self.isReconnectAttempt = true
                    self.beginRDPSession(usingReconnectCookie: self.hasReconnectCookie)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "io.github.wininmac.netmonitor"))
        self.pathMonitor = monitor
    }

    private func executeReconnectAction(_ action: ReconnectAction) {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        wakeConnectWorkItem?.cancel()
        wakeConnectWorkItem = nil

        switch action {
        case .none, .cancelPendingWork:
            break
        case .connectImmediately:
            isReconnectAttempt = true
            beginRDPSession(usingReconnectCookie: hasReconnectCookie)
        case .scheduleRetry(let delaySeconds, _):
            reconnectTimer = Timer.scheduledTimer(withTimeInterval: TimeInterval(delaySeconds), repeats: false) { [weak self] _ in
                Task { @MainActor in
                    guard let self, !self.userInitiatedDisconnect else { return }
                    self.isReconnectAttempt = true
                    self.beginRDPSession(usingReconnectCookie: self.hasReconnectCookie)
                }
            }
        }
    }

    private func startClipboardPollingIfNeeded() {
        stopClipboardPolling()
        guard profile.clipboardEnabled, sessionState.isConnected else { return }
        lastPasteboardChangeCount = NSPasteboard.general.changeCount
        clipboardPollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.syncClipboardFromMacIfNeeded()
                self?.checkClipboardHealthTimeouts()
            }
        }
    }

    private func stopClipboardPolling() {
        clipboardPollTimer?.invalidate()
        clipboardPollTimer = nil
        cancelPendingFileTransfers()
    }

    private func scheduleAutoDismissForRestoredNotice() {
        noticeDismissWorkItem?.cancel()
        if case .connected(_, let notice) = sessionState, notice == .restoredOriginalSession {
            let item = DispatchWorkItem { [weak self] in
                self?.dismissNotice()
            }
            noticeDismissWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: item)
        }
    }

    private func syncStateFromMachine() {
        sessionState = stateMachine.state
    }

    private func humanReadableError(
        errorCode: UInt32,
        isAuthFailure: Bool,
        isCertRejected: Bool,
        fallback: String
    ) -> String {
        if isCertRejected {
            return "未信任远端主机证书，连接已取消。"
        }
        if isAuthFailure {
            return "用户名或密码验证失败，请核对凭据与 Windows 账户权限。"
        }
        if !fallback.isEmpty {
            return fallback
        }
        return "连接已中断 (错误码: \(errorCode))"
    }

    private func handlePointerSet(bgraData: Data, width: Int, height: Int, hotX: Int, hotY: Int) {
        let scaleFactor = appliedDesktopScaleFactor
        if let cursor = RemoteCursorDecoder.makeCursor(
            bgraData: bgraData,
            width: width,
            height: height,
            hotX: hotX,
            hotY: hotY,
            desktopScaleFactor: scaleFactor
        ) {
            applyRemoteCursorState(.custom(cursor))
        } else {
            applyRemoteCursorState(.defaultArrow)
        }
    }

    private func applyRemoteCursorState(_ state: RemoteCursorState) {
        desktopView?.updateRemoteCursor(state)
        onRailCursorUpdated?(state)
    }

    nonisolated public static func sanitizedDriveShareName(for path: String) -> String {
        let raw = URL(fileURLWithPath: path).lastPathComponent
        let asciiAllowed = raw.unicodeScalars.filter { scalar in
            (scalar.value >= 48 && scalar.value <= 57) ||
                (scalar.value >= 65 && scalar.value <= 90) ||
                (scalar.value >= 97 && scalar.value <= 122) ||
                scalar == "_" || scalar == "-"
        }
        let result = String(String.UnicodeScalarView(asciiAllowed)).prefix(24)
        return result.isEmpty ? "Mac" : String(result)
    }
}
