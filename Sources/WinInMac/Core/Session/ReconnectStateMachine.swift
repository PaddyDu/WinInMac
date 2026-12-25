import Foundation

public enum DisplayMode: Equatable, Sendable {
    case native
    case scaledFallback
}

public enum SessionNotice: Equatable, Sendable {
    case restoredOriginalSession
    case connectedNewSessionWarning
    case remoteDisplayScaleFallback
}

public enum SessionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(displayMode: DisplayMode, notice: SessionNotice?)
    case reconnecting(attempt: Int, maxAttempts: Int, nextRetrySeconds: Int)
    case cannotRecover(reason: String)
    case failed(message: String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var isReconnecting: Bool {
        if case .reconnecting = self { return true }
        return false
    }
}

public enum ReconnectAction: Equatable, Sendable {
    case none
    case scheduleRetry(delaySeconds: Int, attempt: Int)
    case connectImmediately
    case cancelPendingWork
}

/// Bounded reconnect & honest session-recovery state machine (P0-05).
public final class ReconnectStateMachine {
    public static let backoffScheduleSeconds = [1, 2, 4, 8, 12, 16]
    public static let maxAttempts = backoffScheduleSeconds.count

    public private(set) var state: SessionState = .disconnected
    public private(set) var lastConnectedSessionId: UInt32?
    public private(set) var hasEverConnected: Bool = false
    private var preReconnectSessionId: UInt32?
    private var awaitingReconnectSessionIdVerification: Bool = false
    private var currentAttempt: Int = 0
    private var isSleeping: Bool = false
    private var isNetworkOffline: Bool = false

    public init() {}

    public static func isDisconnectedByOtherConnection(
        errorCode: UInt32,
        errorName: String
    ) -> Bool {
        // FREERDP_ERROR_DISCONNECTED_BY_OTHER_CONNECTION = MAKE_FREERDP_ERROR(ERRINFO, 0x00000005) = 0x00010005
        if errorCode == 0x00010005 {
            return true
        }
        return errorName.localizedCaseInsensitiveContains("DISCONNECTED_BY_OTHER_CONNECTION")
    }

    public static func shouldClearReconnectCookie(
        isRemoteLogoff: Bool,
        isIdleTimeout: Bool,
        failedWithReconnectCookie: Bool,
        isDisconnectedByOtherConnection: Bool = false
    ) -> Bool {
        isRemoteLogoff || isIdleTimeout || failedWithReconnectCookie || isDisconnectedByOtherConnection
    }

    public static func shouldTreatAsAuthFailure(
        isAuthFailure: Bool,
        failedWithReconnectCookie: Bool,
        hasPasswordInMemory: Bool
    ) -> Bool {
        guard isAuthFailure else { return false }
        if failedWithReconnectCookie && hasPasswordInMemory {
            return false
        }
        return true
    }

    @discardableResult
    public func startConnect() -> ReconnectAction {
        currentAttempt = 0
        preReconnectSessionId = nil
        awaitingReconnectSessionIdVerification = false
        state = .connecting
        return .connectImmediately
    }

    public func didConnect(
        sessionId: UInt32?,
        wasReconnectAttempt: Bool,
        usedReconnectCookie: Bool
    ) {
        let notice: SessionNotice?
        if wasReconnectAttempt {
            if let prev = lastConnectedSessionId, let current = sessionId, prev != 0, current != 0 {
                notice = (prev == current) ? .restoredOriginalSession : .connectedNewSessionWarning
                preReconnectSessionId = nil
                awaitingReconnectSessionIdVerification = false
            } else if usedReconnectCookie {
                notice = .restoredOriginalSession
                preReconnectSessionId = lastConnectedSessionId
                awaitingReconnectSessionIdVerification = (lastConnectedSessionId != nil)
            } else {
                notice = .connectedNewSessionWarning
                preReconnectSessionId = lastConnectedSessionId
                awaitingReconnectSessionIdVerification = (lastConnectedSessionId != nil)
            }
        } else {
            notice = nil
            preReconnectSessionId = nil
            awaitingReconnectSessionIdVerification = false
        }

        if let sessionId, sessionId != 0 {
            lastConnectedSessionId = sessionId
        }
        hasEverConnected = true
        currentAttempt = 0
        state = .connected(displayMode: .native, notice: notice)
    }

    public func didReceiveSessionId(_ sessionId: UInt32) {
        guard sessionId != 0 else { return }
        guard case .connected(let mode, _) = state else { return }
        if awaitingReconnectSessionIdVerification, let prev = preReconnectSessionId, prev != 0 {
            let verifiedNotice: SessionNotice = (prev == sessionId) ? .restoredOriginalSession : .connectedNewSessionWarning
            state = .connected(displayMode: mode, notice: verifiedNotice)
        }
        awaitingReconnectSessionIdVerification = false
        preReconnectSessionId = nil
        lastConnectedSessionId = sessionId
    }

    public func updateDisplayMode(_ mode: DisplayMode) {
        guard case .connected(_, let notice) = state else { return }
        let updatedNotice: SessionNotice?
        if mode == .scaledFallback && notice == nil {
            updatedNotice = .remoteDisplayScaleFallback
        } else if mode == .native && notice == .remoteDisplayScaleFallback {
            updatedNotice = nil
        } else {
            updatedNotice = notice
        }
        state = .connected(displayMode: mode, notice: updatedNotice)
    }

    public func clearNotice() {
        guard case .connected(let mode, _) = state else { return }
        state = .connected(displayMode: mode, notice: nil)
    }

    @discardableResult
    public func didDisconnect(
        userInitiated: Bool,
        isRemoteLogoff: Bool,
        isAuthFailure: Bool,
        isCertRejected: Bool,
        errorMessage: String?
    ) -> ReconnectAction {
        if userInitiated {
            currentAttempt = 0
            state = .disconnected
            return .cancelPendingWork
        }

        if isRemoteLogoff {
            currentAttempt = 0
            lastConnectedSessionId = nil
            preReconnectSessionId = nil
            awaitingReconnectSessionIdVerification = false
            state = .cannotRecover(reason: "远端会话已被注销或系统已重启，无法恢复原会话。")
            return .cancelPendingWork
        }

        if isAuthFailure {
            currentAttempt = 0
            state = .failed(message: errorMessage ?? "身份验证失败，请检查用户名或密码。")
            return .cancelPendingWork
        }

        if isCertRejected {
            currentAttempt = 0
            state = .failed(message: errorMessage ?? "证书校验未通过，连接已中止。")
            return .cancelPendingWork
        }

        // Only auto-reconnect if we previously established a session (or were in the middle of reconnecting)
        guard hasEverConnected else {
            state = .failed(message: errorMessage ?? "无法连接到远程桌面。")
            return .cancelPendingWork
        }

        if isSleeping {
            state = .reconnecting(attempt: max(1, currentAttempt), maxAttempts: Self.maxAttempts, nextRetrySeconds: 1)
            return .cancelPendingWork
        }

        if isNetworkOffline {
            state = .reconnecting(attempt: max(1, currentAttempt), maxAttempts: Self.maxAttempts, nextRetrySeconds: 0)
            return .cancelPendingWork
        }

        return advanceReconnectAttempt(fallbackError: errorMessage)
    }

    @discardableResult
    public func didDisconnectByIdleTimeout() -> ReconnectAction {
        currentAttempt = 0
        state = .disconnected
        return .cancelPendingWork
    }

    @discardableResult
    public func didDisconnectByOtherConnection() -> ReconnectAction {
        currentAttempt = 0
        preReconnectSessionId = nil
        awaitingReconnectSessionIdVerification = false
        state = .cannotRecover(
            reason: "当前会话已被另一连接接管（例如其他网络配置或设备），已停止自动重连以避免会话冲突。"
        )
        return .cancelPendingWork
    }

    public func systemWillSleep() -> ReconnectAction {
        isSleeping = true
        return .cancelPendingWork
    }

    @discardableResult
    public func systemDidWake() -> ReconnectAction {
        isSleeping = false
        switch state {
        case .connected, .reconnecting:
            currentAttempt = 1
            state = .reconnecting(attempt: 1, maxAttempts: Self.maxAttempts, nextRetrySeconds: 0)
            return isNetworkOffline ? .cancelPendingWork : .connectImmediately
        default:
            return .none
        }
    }

    @discardableResult
    public func setNetworkAvailable(_ available: Bool) -> ReconnectAction {
        isNetworkOffline = !available
        guard available, !isSleeping else { return .none }
        if case .reconnecting = state {
            return .connectImmediately
        }
        return .none
    }

    @discardableResult
    public func networkBecameSatisfied() -> ReconnectAction {
        setNetworkAvailable(true)
    }

    @discardableResult
    public func retryNow() -> ReconnectAction {
        currentAttempt = 1
        state = .reconnecting(attempt: 1, maxAttempts: Self.maxAttempts, nextRetrySeconds: 0)
        return .connectImmediately
    }

    @discardableResult
    public func cancelReconnect() -> ReconnectAction {
        currentAttempt = 0
        state = .disconnected
        return .cancelPendingWork
    }

    private func advanceReconnectAttempt(fallbackError: String?) -> ReconnectAction {
        let nextAttempt = currentAttempt + 1
        guard nextAttempt <= Self.maxAttempts else {
            currentAttempt = 0
            let trimmedError = fallbackError?.trimmingCharacters(in: .whitespacesAndNewlines)
            let reason: String
            if let trimmedError, !trimmedError.isEmpty {
                reason = "自动重连已达上限，无法恢复原会话（\(trimmedError)）。"
            } else {
                reason = "自动重连已达上限，无法恢复原会话，请检查网络后手动重试。"
            }
            state = .cannotRecover(reason: reason)
            return .cancelPendingWork
        }
        currentAttempt = nextAttempt
        let delay = Self.backoffScheduleSeconds[nextAttempt - 1]
        state = .reconnecting(attempt: nextAttempt, maxAttempts: Self.maxAttempts, nextRetrySeconds: delay)
        return .scheduleRetry(delaySeconds: delay, attempt: nextAttempt)
    }
}
