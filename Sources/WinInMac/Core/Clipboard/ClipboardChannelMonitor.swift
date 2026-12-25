import Foundation

public enum ClipboardStallReason: String, Equatable, Sendable {
    case monitorReadyTimeout = "monitor_ready_timeout"
    case formatListResponseTimeout = "format_list_response_timeout"
    case formatDataResponseTimeout = "format_data_response_timeout"
    case channelDisconnected = "channel_disconnected"

    public var userFacingSummary: String {
        switch self {
        case .monitorReadyTimeout:
            return "未收到远端剪贴板初始化响应（Windows rdpclip.exe 可能已卡住）"
        case .formatListResponseTimeout:
            return "剪贴板同步请求超时无响应（Windows rdpclip.exe 可能已卡住）"
        case .formatDataResponseTimeout:
            return "读取远端剪贴板内容超时（Windows rdpclip.exe 可能已卡住）"
        case .channelDisconnected:
            return "剪贴板虚拟通道已断开"
        }
    }
}

public enum ClipboardChannelHealthState: Equatable, Sendable {
    case disabled
    case idle
    case awaitingMonitorReady
    case awaitingInitialAck
    case healthy
    case recovering
    case stalled(ClipboardStallReason)

    public var isStalled: Bool {
        if case .stalled = self { return true }
        return false
    }

    public var stallReason: ClipboardStallReason? {
        if case .stalled(let reason) = self { return reason }
        return nil
    }

    public var diagnosticName: String {
        switch self {
        case .disabled: return "disabled"
        case .idle: return "idle"
        case .awaitingMonitorReady: return "awaiting_monitor_ready"
        case .awaitingInitialAck: return "awaiting_initial_ack"
        case .healthy: return "healthy"
        case .recovering: return "recovering"
        case .stalled(let reason): return "stalled(\(reason.rawValue))"
        }
    }
}

public enum ClipboardMonitorAction: Equatable, Sendable {
    case none
    case attemptSoftReinitialize(ClipboardStallReason)
    case markStalled(ClipboardStallReason)
}

/// Tracks MS-RDPECLIP handshake, response timeouts, ClientFormatList serialization, and stall detection.
/// Never stores or logs clipboard payload contents.
public final class ClipboardChannelMonitor {
    public struct Timeouts: Sendable {
        public let monitorReady: TimeInterval
        public let formatListResponse: TimeInterval
        public let formatDataResponse: TimeInterval
        public let softRecovery: TimeInterval

        public init(
            monitorReady: TimeInterval = 8.0,
            formatListResponse: TimeInterval = 5.0,
            formatDataResponse: TimeInterval = 8.0,
            softRecovery: TimeInterval = 4.0
        ) {
            self.monitorReady = monitorReady
            self.formatListResponse = formatListResponse
            self.formatDataResponse = formatDataResponse
            self.softRecovery = softRecovery
        }
    }

    public let timeouts: Timeouts
    public private(set) var state: ClipboardChannelHealthState = .idle
    public private(set) var channelConnected: Bool = false
    public private(set) var monitorReadyReceived: Bool = false
    public private(set) var hasCompletedInitialSync: Bool = false
    public private(set) var hasDeferredOutgoingSync: Bool = false
    public private(set) var softRecoveryAttemptedInSession: Bool = false

    private var sessionConnectedAt: Date?
    private var inFlightFormatListAt: Date?
    private var inFlightFormatDataAt: Date?
    private var pendingFormatDataRequests: Int = 0
    private var recoveringSince: Date?
    private var recoveringReason: ClipboardStallReason?
    private var isEnabled: Bool = true
    private var isConnected: Bool = false

    public init(timeouts: Timeouts = Timeouts()) {
        self.timeouts = timeouts
    }

    /// True when the client is allowed to immediately send a new ClientFormatList PDU.
    /// Prevents back-to-back unacknowledged ClientFormatList bursts during MonitorReady or active sync.
    public var canSendClientFormatListImmediately: Bool {
        guard isEnabled, isConnected, monitorReadyReceived else { return false }
        if state == .awaitingInitialAck || state == .recovering {
            return false
        }
        return inFlightFormatListAt == nil
    }

    public func resetForNewSession(clipboardEnabled: Bool) {
        isEnabled = clipboardEnabled
        isConnected = false
        channelConnected = false
        monitorReadyReceived = false
        hasCompletedInitialSync = false
        hasDeferredOutgoingSync = false
        softRecoveryAttemptedInSession = false
        sessionConnectedAt = nil
        inFlightFormatListAt = nil
        inFlightFormatDataAt = nil
        pendingFormatDataRequests = 0
        recoveringSince = nil
        recoveringReason = nil
        state = clipboardEnabled ? .idle : .disabled
    }

    public func setClipboardEnabled(_ enabled: Bool, now: Date = Date()) {
        isEnabled = enabled
        if !enabled {
            hasDeferredOutgoingSync = false
            inFlightFormatListAt = nil
            inFlightFormatDataAt = nil
            pendingFormatDataRequests = 0
            recoveringSince = nil
            recoveringReason = nil
            state = .disabled
            return
        }
        guard isConnected else {
            state = .idle
            return
        }
        if monitorReadyReceived {
            state = .healthy
        } else if channelConnected {
            sessionConnectedAt = now
            state = .awaitingMonitorReady
        } else {
            sessionConnectedAt = now
            state = .awaitingMonitorReady
        }
    }

    public func didSessionConnect(now: Date = Date()) {
        isConnected = true
        sessionConnectedAt = now
        guard isEnabled else {
            state = .disabled
            return
        }
        if monitorReadyReceived {
            if state == .idle || state == .awaitingMonitorReady {
                state = (inFlightFormatListAt != nil) ? .awaitingInitialAck : .healthy
            }
        } else {
            state = .awaitingMonitorReady
        }
    }

    public func didSessionDisconnect() {
        isConnected = false
        channelConnected = false
        monitorReadyReceived = false
        hasCompletedInitialSync = false
        hasDeferredOutgoingSync = false
        softRecoveryAttemptedInSession = false
        sessionConnectedAt = nil
        inFlightFormatListAt = nil
        inFlightFormatDataAt = nil
        pendingFormatDataRequests = 0
        recoveringSince = nil
        recoveringReason = nil
        state = isEnabled ? .idle : .disabled
    }

    public func didChannelConnected() {
        channelConnected = true
    }

    public func didChannelDisconnected() {
        channelConnected = false
        monitorReadyReceived = false
        inFlightFormatListAt = nil
        inFlightFormatDataAt = nil
        pendingFormatDataRequests = 0
        recoveringSince = nil
        recoveringReason = nil
        if isEnabled && isConnected {
            state = .stalled(.channelDisconnected)
        }
    }

    public func didReceiveMonitorReady(ok: Bool, now: Date = Date()) {
        channelConnected = true
        inFlightFormatDataAt = nil
        pendingFormatDataRequests = 0
        recoveringSince = nil
        recoveringReason = nil
        softRecoveryAttemptedInSession = false
        guard ok else {
            if isEnabled && isConnected {
                state = .stalled(.monitorReadyTimeout)
            }
            return
        }
        monitorReadyReceived = true
        inFlightFormatListAt = now
        hasDeferredOutgoingSync = isEnabled
        if isEnabled {
            state = .awaitingInitialAck
        }
    }

    public func didSendClientFormatList(ok: Bool, now: Date = Date()) {
        guard ok else { return }
        hasDeferredOutgoingSync = false
        hasCompletedInitialSync = true
        inFlightFormatListAt = now
    }

    public func markDeferredOutgoingSync() {
        guard isEnabled, isConnected else { return }
        hasDeferredOutgoingSync = true
    }

    public func consumeDeferredOutgoingSync() -> Bool {
        guard hasDeferredOutgoingSync else { return false }
        hasDeferredOutgoingSync = false
        return true
    }

    /// Returns true if a deferred outgoing Mac clipboard sync should now be flushed.
    @discardableResult
    public func didReceiveServerFormatListResponse(ok: Bool) -> Bool {
        inFlightFormatListAt = nil
        recoveringSince = nil
        recoveringReason = nil
        guard isEnabled else { return false }
        if ok {
            state = .healthy
            if hasDeferredOutgoingSync {
                hasDeferredOutgoingSync = false
                return true
            }
        } else if state == .awaitingInitialAck || state == .recovering {
            // Even a FAIL response proves the remote clipboard channel is alive and answering.
            state = .healthy
            if hasDeferredOutgoingSync {
                hasDeferredOutgoingSync = false
                return true
            }
        }
        return false
    }

    public func didReceiveServerFormatList() {
        guard isEnabled else { return }
        if state == .stalled(.monitorReadyTimeout) ||
            state == .stalled(.formatListResponseTimeout) ||
            state == .stalled(.formatDataResponseTimeout) ||
            state == .recovering {
            recoveringSince = nil
            recoveringReason = nil
            state = .healthy
        }
    }

    public func didSendFormatDataRequest(ok: Bool, now: Date = Date()) {
        guard ok else { return }
        pendingFormatDataRequests += 1
        if inFlightFormatDataAt == nil {
            inFlightFormatDataAt = now
        }
    }

    public func didReceiveFormatDataResponse(ok: Bool, now: Date = Date()) {
        if pendingFormatDataRequests > 0 {
            pendingFormatDataRequests -= 1
        }
        inFlightFormatDataAt = (pendingFormatDataRequests > 0) ? now : nil
        guard isEnabled else { return }
        if ok && (state.isStalled || state == .recovering) {
            recoveringSince = nil
            recoveringReason = nil
            state = .healthy
        }
    }

    public func didSendSoftReinitialize(ok: Bool, reason: ClipboardStallReason?, now: Date = Date()) {
        softRecoveryAttemptedInSession = true
        inFlightFormatDataAt = nil
        pendingFormatDataRequests = 0
        guard ok else {
            let finalReason = reason ?? .channelDisconnected
            inFlightFormatListAt = nil
            recoveringSince = nil
            recoveringReason = nil
            if isEnabled && isConnected {
                state = .stalled(finalReason)
            }
            return
        }
        inFlightFormatListAt = now
        recoveringSince = now
        recoveringReason = reason ?? .formatListResponseTimeout
        hasDeferredOutgoingSync = true
        if isEnabled {
            state = .recovering
        }
    }

    public func evaluateTimeouts(now: Date = Date()) -> ClipboardMonitorAction {
        guard isEnabled, isConnected else { return .none }

        switch state {
        case .disabled, .idle, .stalled:
            return .none

        case .awaitingMonitorReady:
            if let connectedAt = sessionConnectedAt,
               now.timeIntervalSince(connectedAt) >= timeouts.monitorReady {
                if channelConnected && !softRecoveryAttemptedInSession {
                    return .attemptSoftReinitialize(.monitorReadyTimeout)
                }
                state = .stalled(.monitorReadyTimeout)
                return .markStalled(.monitorReadyTimeout)
            }
            return .none

        case .awaitingInitialAck, .healthy:
            if let listSentAt = inFlightFormatListAt,
               now.timeIntervalSince(listSentAt) >= timeouts.formatListResponse {
                if !softRecoveryAttemptedInSession {
                    return .attemptSoftReinitialize(.formatListResponseTimeout)
                }
                inFlightFormatListAt = nil
                state = .stalled(.formatListResponseTimeout)
                return .markStalled(.formatListResponseTimeout)
            }
            if let dataReqAt = inFlightFormatDataAt,
               now.timeIntervalSince(dataReqAt) >= timeouts.formatDataResponse {
                if !softRecoveryAttemptedInSession {
                    return .attemptSoftReinitialize(.formatDataResponseTimeout)
                }
                inFlightFormatDataAt = nil
                pendingFormatDataRequests = 0
                state = .stalled(.formatDataResponseTimeout)
                return .markStalled(.formatDataResponseTimeout)
            }
            return .none

        case .recovering:
            if let recAt = recoveringSince,
               now.timeIntervalSince(recAt) >= timeouts.softRecovery {
                let reason = recoveringReason ?? .formatListResponseTimeout
                recoveringSince = nil
                recoveringReason = nil
                inFlightFormatListAt = nil
                state = .stalled(reason)
                return .markStalled(reason)
            }
            return .none
        }
    }
}

/// Coordinates macOS shared NSPasteboard ownership across multiple open WinInMac sessions
/// so stale or background sessions never fight over clipboard updates or create echo loops.
public enum ClipboardPasteboardCoordinator {
    /// Determines whether `profileID` is the designated session allowed to read/write the shared
    /// macOS pasteboard when one or more RDP sessions are open.
    public static func isDesignatedClipboardOwner(
        profileID: UUID,
        focusedProfileID: UUID?,
        connectedClipboardProfileIDs: Set<UUID>,
        lastActiveClipboardProfileID: UUID?
    ) -> Bool {
        guard connectedClipboardProfileIDs.contains(profileID) else {
            return false
        }
        if connectedClipboardProfileIDs.count == 1 {
            return true
        }
        if let focusedProfileID, connectedClipboardProfileIDs.contains(focusedProfileID) {
            return focusedProfileID == profileID
        }
        if let lastActiveClipboardProfileID, connectedClipboardProfileIDs.contains(lastActiveClipboardProfileID) {
            return lastActiveClipboardProfileID == profileID
        }
        return false
    }

    /// Returns true if a pasteboard changeCount was written by another open WinInMac session
    /// from remote Windows clipboard data, preventing cross-session clipboard echo loops.
    public static func isChangeOwnedByAnotherSession(
        pasteboardChangeCount: Int,
        profileID: UUID,
        lastRemoteWriteChangeCount: Int?,
        lastRemoteWriteProfileID: UUID?
    ) -> Bool {
        guard let lastRemoteWriteChangeCount,
              let lastRemoteWriteProfileID else {
            return false
        }
        return pasteboardChangeCount == lastRemoteWriteChangeCount && lastRemoteWriteProfileID != profileID
    }
}
