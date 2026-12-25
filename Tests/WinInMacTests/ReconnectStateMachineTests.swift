import XCTest
@testable import WinInMac

final class ReconnectStateMachineTests: XCTestCase {
    func testUserDisconnectDoesNotAutoReconnect() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 42, wasReconnectAttempt: false, usedReconnectCookie: false)

        let action = sm.didDisconnect(
            userInitiated: true,
            isRemoteLogoff: false,
            isAuthFailure: false,
            isCertRejected: false,
            errorMessage: nil
        )
        XCTAssertEqual(action, .cancelPendingWork)
        XCTAssertEqual(sm.state, .disconnected)
    }

    func testRemoteLogoffEntersCannotRecoverHonestly() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 42, wasReconnectAttempt: false, usedReconnectCookie: false)

        let action = sm.didDisconnect(
            userInitiated: false,
            isRemoteLogoff: true,
            isAuthFailure: false,
            isCertRejected: false,
            errorMessage: nil
        )
        XCTAssertEqual(action, .cancelPendingWork)
        if case .cannotRecover = sm.state {
            // Expected
        } else {
            XCTFail("Expected cannotRecover, got \(sm.state)")
        }
    }

    func testBoundedBackoffCapsAtMaxAttempts() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 42, wasReconnectAttempt: false, usedReconnectCookie: false)

        for expectedAttempt in 1...ReconnectStateMachine.maxAttempts {
            let action = sm.didDisconnect(
                userInitiated: false,
                isRemoteLogoff: false,
                isAuthFailure: false,
                isCertRejected: false,
                errorMessage: "timeout"
            )
            XCTAssertEqual(
                action,
                .scheduleRetry(
                    delaySeconds: ReconnectStateMachine.backoffScheduleSeconds[expectedAttempt - 1],
                    attempt: expectedAttempt
                )
            )
        }

        let finalAction = sm.didDisconnect(
            userInitiated: false,
            isRemoteLogoff: false,
            isAuthFailure: false,
            isCertRejected: false,
            errorMessage: "timeout"
        )
        XCTAssertEqual(finalAction, .cancelPendingWork)
        if case .cannotRecover = sm.state {
            // Expected
        } else {
            XCTFail("Expected cannotRecover after max attempts")
        }
    }

    func testRestoredSameSessionVsNewSessionWarning() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 7, wasReconnectAttempt: false, usedReconnectCookie: false)

        sm.didConnect(sessionId: 7, wasReconnectAttempt: true, usedReconnectCookie: true)
        XCTAssertEqual(sm.state, .connected(displayMode: .native, notice: .restoredOriginalSession))

        sm.didConnect(sessionId: 9, wasReconnectAttempt: true, usedReconnectCookie: true)
        XCTAssertEqual(sm.state, .connected(displayMode: .native, notice: .connectedNewSessionWarning))
    }

    func testSleepWakeTriggersImmediateReconnect() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 5, wasReconnectAttempt: false, usedReconnectCookie: false)

        _ = sm.systemWillSleep()
        let action = sm.systemDidWake()
        XCTAssertEqual(action, .connectImmediately)
        XCTAssertTrue(sm.state.isReconnecting)
    }

    func testFreshConnectAfterCannotRecoverResetsSessionState() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 12, wasReconnectAttempt: false, usedReconnectCookie: false)
        _ = sm.didDisconnect(
            userInitiated: false,
            isRemoteLogoff: true,
            isAuthFailure: false,
            isCertRejected: false,
            errorMessage: nil
        )
        if case .cannotRecover = sm.state {
            // Expected
        } else {
            XCTFail("Expected cannotRecover state")
        }

        sm.startConnect()
        XCTAssertEqual(sm.state, .connecting)

        sm.didConnect(sessionId: 99, wasReconnectAttempt: false, usedReconnectCookie: false)
        XCTAssertEqual(sm.state, .connected(displayMode: .native, notice: nil))
    }

    func testUpdateDisplayModeClearsScaleFallbackButPreservesNewSessionWarning() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 10, wasReconnectAttempt: false, usedReconnectCookie: false)

        sm.updateDisplayMode(.scaledFallback)
        XCTAssertEqual(sm.state, .connected(displayMode: .scaledFallback, notice: .remoteDisplayScaleFallback))

        sm.updateDisplayMode(.native)
        XCTAssertEqual(sm.state, .connected(displayMode: .native, notice: nil))

        sm.didConnect(sessionId: 20, wasReconnectAttempt: true, usedReconnectCookie: false)
        XCTAssertEqual(sm.state, .connected(displayMode: .native, notice: .connectedNewSessionWarning))
        sm.updateDisplayMode(.native)
        XCTAssertEqual(sm.state, .connected(displayMode: .native, notice: .connectedNewSessionWarning))
    }

    func testEmptyFallbackErrorDoesNotProduceEmptyParenthesesAtMaxAttempts() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 1, wasReconnectAttempt: false, usedReconnectCookie: false)

        for _ in 0...ReconnectStateMachine.maxAttempts {
            _ = sm.didDisconnect(
                userInitiated: false,
                isRemoteLogoff: false,
                isAuthFailure: false,
                isCertRejected: false,
                errorMessage: "   "
            )
        }

        if case .cannotRecover(let reason) = sm.state {
            XCTAssertFalse(reason.contains("（）"))
        } else {
            XCTFail("Expected cannotRecover state")
        }
    }

    func testLateSessionIdVerificationUpdatesReconnectNoticeHonestly() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: nil, wasReconnectAttempt: false, usedReconnectCookie: false)
        sm.didReceiveSessionId(42)
        XCTAssertEqual(sm.lastConnectedSessionId, 42)

        // Reconnect arrives before SaveSessionInfo delivers the new sessionId
        sm.didConnect(sessionId: nil, wasReconnectAttempt: true, usedReconnectCookie: true)
        XCTAssertEqual(sm.state, .connected(displayMode: .native, notice: .restoredOriginalSession))

        // Windows delivers a different sessionId => honest warning
        sm.didReceiveSessionId(99)
        XCTAssertEqual(sm.state, .connected(displayMode: .native, notice: .connectedNewSessionWarning))
        XCTAssertEqual(sm.lastConnectedSessionId, 99)

        // Next reconnect delivers same sessionId => restored notice
        sm.didConnect(sessionId: nil, wasReconnectAttempt: true, usedReconnectCookie: false)
        sm.didReceiveSessionId(99)
        XCTAssertEqual(sm.state, .connected(displayMode: .native, notice: .restoredOriginalSession))
    }

    func testEarlySessionIdWhileReconnectingDoesNotClobberLastConnectedSessionId() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 42, wasReconnectAttempt: false, usedReconnectCookie: false)
        _ = sm.didDisconnect(
            userInitiated: false,
            isRemoteLogoff: false,
            isAuthFailure: false,
            isCertRejected: false,
            errorMessage: "timeout"
        )
        XCTAssertTrue(sm.state.isReconnecting)

        sm.didReceiveSessionId(99)
        XCTAssertEqual(sm.lastConnectedSessionId, 42)

        sm.didConnect(sessionId: 99, wasReconnectAttempt: true, usedReconnectCookie: true)
        XCTAssertEqual(sm.state, .connected(displayMode: .native, notice: .connectedNewSessionWarning))
        XCTAssertEqual(sm.lastConnectedSessionId, 99)
    }

    func testOfflineNetworkPausesRetryAttemptsAndResumesWhenNetworkReturns() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 42, wasReconnectAttempt: false, usedReconnectCookie: false)

        XCTAssertEqual(sm.setNetworkAvailable(false), .none)
        for _ in 1...10 {
            let action = sm.didDisconnect(
                userInitiated: false,
                isRemoteLogoff: false,
                isAuthFailure: false,
                isCertRejected: false,
                errorMessage: "network down"
            )
            XCTAssertEqual(action, .cancelPendingWork)
            XCTAssertTrue(sm.state.isReconnecting)
        }

        XCTAssertEqual(sm.setNetworkAvailable(true), .connectImmediately)
    }

    func testWakeWhileOfflineWaitsForNetworkSatisfied() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 77, wasReconnectAttempt: false, usedReconnectCookie: false)

        _ = sm.systemWillSleep()
        _ = sm.setNetworkAvailable(false)
        XCTAssertEqual(sm.systemDidWake(), .cancelPendingWork)
        XCTAssertTrue(sm.state.isReconnecting)

        XCTAssertEqual(sm.setNetworkAvailable(true), .connectImmediately)
    }

    func testIdleTimeoutDisconnectsCleanlyWithoutLosingSessionId() {
        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 88, wasReconnectAttempt: false, usedReconnectCookie: false)

        let action = sm.didDisconnectByIdleTimeout()
        XCTAssertEqual(action, .cancelPendingWork)
        XCTAssertEqual(sm.state, .disconnected)
        XCTAssertEqual(sm.lastConnectedSessionId, 88)
        XCTAssertTrue(sm.hasEverConnected)
    }

    func testReconnectCookieFallbackPolicies() {
        XCTAssertTrue(
            ReconnectStateMachine.shouldClearReconnectCookie(
                isRemoteLogoff: false,
                isIdleTimeout: false,
                failedWithReconnectCookie: true
            )
        )
        XCTAssertTrue(
            ReconnectStateMachine.shouldClearReconnectCookie(
                isRemoteLogoff: false,
                isIdleTimeout: true,
                failedWithReconnectCookie: false
            )
        )
        XCTAssertFalse(
            ReconnectStateMachine.shouldClearReconnectCookie(
                isRemoteLogoff: false,
                isIdleTimeout: false,
                failedWithReconnectCookie: false
            )
        )

        XCTAssertFalse(
            ReconnectStateMachine.shouldTreatAsAuthFailure(
                isAuthFailure: true,
                failedWithReconnectCookie: true,
                hasPasswordInMemory: true
            )
        )
        XCTAssertTrue(
            ReconnectStateMachine.shouldTreatAsAuthFailure(
                isAuthFailure: true,
                failedWithReconnectCookie: false,
                hasPasswordInMemory: true
            )
        )
        XCTAssertTrue(
            ReconnectStateMachine.shouldTreatAsAuthFailure(
                isAuthFailure: true,
                failedWithReconnectCookie: true,
                hasPasswordInMemory: false
            )
        )
    }

    func testDisconnectedByOtherConnectionStopsAutoReconnectAndClearsCookie() {
        XCTAssertTrue(
            ReconnectStateMachine.isDisconnectedByOtherConnection(
                errorCode: 0x00010005,
                errorName: "UNKNOWN"
            )
        )
        XCTAssertTrue(
            ReconnectStateMachine.isDisconnectedByOtherConnection(
                errorCode: 0,
                errorName: "FREERDP_ERROR_DISCONNECTED_BY_OTHER_CONNECTION"
            )
        )
        XCTAssertFalse(
            ReconnectStateMachine.isDisconnectedByOtherConnection(
                errorCode: 0x00010003,
                errorName: "FREERDP_ERROR_IDLE_TIMEOUT"
            )
        )
        XCTAssertTrue(
            ReconnectStateMachine.shouldClearReconnectCookie(
                isRemoteLogoff: false,
                isIdleTimeout: false,
                failedWithReconnectCookie: false,
                isDisconnectedByOtherConnection: true
            )
        )

        let sm = ReconnectStateMachine()
        sm.startConnect()
        sm.didConnect(sessionId: 42, wasReconnectAttempt: false, usedReconnectCookie: false)

        let action = sm.didDisconnectByOtherConnection()
        XCTAssertEqual(action, .cancelPendingWork)
        if case .cannotRecover(let reason) = sm.state {
            XCTAssertTrue(reason.contains("接管"))
        } else {
            XCTFail("Expected cannotRecover after takeover, got \(sm.state)")
        }

        // Wake and network changes must never revive a taken-over stale session automatically.
        _ = sm.systemWillSleep()
        XCTAssertEqual(sm.systemDidWake(), .none)
        XCTAssertEqual(sm.setNetworkAvailable(false), .none)
        XCTAssertEqual(sm.setNetworkAvailable(true), .none)

        // Manual fresh reconnect remains possible.
        XCTAssertEqual(sm.startConnect(), .connectImmediately)
        XCTAssertEqual(sm.state, .connecting)
    }
}
