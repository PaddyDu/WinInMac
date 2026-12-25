import XCTest
@testable import WinInMac

final class ClipboardChannelMonitorTests: XCTestCase {
    func testMonitorReadySerializesInitialFormatListBeforeFlushingLocalSync() {
        let monitor = ClipboardChannelMonitor()
        let t0 = Date(timeIntervalSince1970: 1000)

        monitor.resetForNewSession(clipboardEnabled: true)
        XCTAssertEqual(monitor.state, .idle)

        monitor.didSessionConnect(now: t0)
        XCTAssertEqual(monitor.state, .awaitingMonitorReady)
        XCTAssertFalse(monitor.canSendClientFormatListImmediately)

        monitor.didChannelConnected()
        monitor.didReceiveMonitorReady(ok: true, now: t0.addingTimeInterval(0.2))
        XCTAssertEqual(monitor.state, .awaitingInitialAck)
        XCTAssertTrue(monitor.monitorReadyReceived)
        XCTAssertFalse(monitor.canSendClientFormatListImmediately)
        XCTAssertTrue(monitor.hasDeferredOutgoingSync)

        // Once Windows ACKs the initial empty ClientFormatList, the monitor transitions to healthy
        // and signals that deferred local Mac clipboard contents can now be announced cleanly.
        let shouldFlush = monitor.didReceiveServerFormatListResponse(ok: true)
        XCTAssertTrue(shouldFlush)
        XCTAssertEqual(monitor.state, .healthy)
        XCTAssertTrue(monitor.canSendClientFormatListImmediately)
    }

    func testInFlightFormatListCoalescesRapidLocalClipboardChanges() {
        let monitor = ClipboardChannelMonitor()
        let t0 = Date(timeIntervalSince1970: 2000)

        monitor.resetForNewSession(clipboardEnabled: true)
        monitor.didSessionConnect(now: t0)
        monitor.didChannelConnected()
        monitor.didReceiveMonitorReady(ok: true, now: t0)
        _ = monitor.didReceiveServerFormatListResponse(ok: true)
        XCTAssertTrue(monitor.canSendClientFormatListImmediately)

        monitor.didSendClientFormatList(ok: true, now: t0.addingTimeInterval(1))
        XCTAssertFalse(monitor.canSendClientFormatListImmediately)

        monitor.markDeferredOutgoingSync()
        XCTAssertTrue(monitor.hasDeferredOutgoingSync)

        let shouldFlush = monitor.didReceiveServerFormatListResponse(ok: true)
        XCTAssertTrue(shouldFlush)
        XCTAssertFalse(monitor.hasDeferredOutgoingSync)
        XCTAssertTrue(monitor.canSendClientFormatListImmediately)
    }

    func testMonitorReadyTimeoutTriggersSoftReinitThenStallAndAutoRecoversWhenRdpclipRestarts() {
        let monitor = ClipboardChannelMonitor(
            timeouts: .init(monitorReady: 8, formatListResponse: 5, formatDataResponse: 8, softRecovery: 4)
        )
        let t0 = Date(timeIntervalSince1970: 3000)

        monitor.resetForNewSession(clipboardEnabled: true)
        monitor.didSessionConnect(now: t0)
        monitor.didChannelConnected()

        XCTAssertEqual(monitor.evaluateTimeouts(now: t0.addingTimeInterval(7.9)), .none)
        XCTAssertEqual(
            monitor.evaluateTimeouts(now: t0.addingTimeInterval(8.0)),
            .attemptSoftReinitialize(.monitorReadyTimeout)
        )

        monitor.didSendSoftReinitialize(ok: true, reason: .monitorReadyTimeout, now: t0.addingTimeInterval(8.0))
        XCTAssertEqual(monitor.state, .recovering)

        XCTAssertEqual(monitor.evaluateTimeouts(now: t0.addingTimeInterval(11.9)), .none)
        XCTAssertEqual(
            monitor.evaluateTimeouts(now: t0.addingTimeInterval(12.0)),
            .markStalled(.monitorReadyTimeout)
        )
        XCTAssertEqual(monitor.state, .stalled(.monitorReadyTimeout))
        XCTAssertTrue(monitor.state.isStalled)

        // Simulates user restarting rdpclip.exe on Windows: Windows sends a fresh MonitorReady.
        monitor.didReceiveMonitorReady(ok: true, now: t0.addingTimeInterval(20.0))
        XCTAssertEqual(monitor.state, .awaitingInitialAck)
        XCTAssertFalse(monitor.state.isStalled)

        let shouldFlush = monitor.didReceiveServerFormatListResponse(ok: true)
        XCTAssertTrue(shouldFlush)
        XCTAssertEqual(monitor.state, .healthy)
    }

    func testFormatListResponseTimeoutTransitionsThroughSoftReinitToStalled() {
        let monitor = ClipboardChannelMonitor(
            timeouts: .init(monitorReady: 8, formatListResponse: 5, formatDataResponse: 8, softRecovery: 4)
        )
        let t0 = Date(timeIntervalSince1970: 4000)

        monitor.resetForNewSession(clipboardEnabled: true)
        monitor.didSessionConnect(now: t0)
        monitor.didChannelConnected()
        monitor.didReceiveMonitorReady(ok: true, now: t0)
        _ = monitor.didReceiveServerFormatListResponse(ok: true)

        monitor.didSendClientFormatList(ok: true, now: t0.addingTimeInterval(1))
        XCTAssertEqual(monitor.evaluateTimeouts(now: t0.addingTimeInterval(5.9)), .none)
        XCTAssertEqual(
            monitor.evaluateTimeouts(now: t0.addingTimeInterval(6.0)),
            .attemptSoftReinitialize(.formatListResponseTimeout)
        )

        monitor.didSendSoftReinitialize(ok: true, reason: .formatListResponseTimeout, now: t0.addingTimeInterval(6.0))
        XCTAssertEqual(monitor.state, .recovering)

        // If soft reinit gets an ACK, clipboard recovers immediately without stalling.
        let shouldFlush = monitor.didReceiveServerFormatListResponse(ok: true)
        XCTAssertTrue(shouldFlush)
        XCTAssertEqual(monitor.state, .healthy)

        // A second timeout in the same session skips auto soft reinit and reports stall directly.
        monitor.didSendClientFormatList(ok: true, now: t0.addingTimeInterval(10))
        XCTAssertEqual(
            monitor.evaluateTimeouts(now: t0.addingTimeInterval(15.0)),
            .markStalled(.formatListResponseTimeout)
        )
        XCTAssertEqual(monitor.state, .stalled(.formatListResponseTimeout))
    }

    func testFormatDataResponseTimeoutAndChannelDisconnectDetection() {
        let monitor = ClipboardChannelMonitor(
            timeouts: .init(monitorReady: 8, formatListResponse: 5, formatDataResponse: 8, softRecovery: 4)
        )
        let t0 = Date(timeIntervalSince1970: 5000)

        monitor.resetForNewSession(clipboardEnabled: true)
        monitor.didSessionConnect(now: t0)
        monitor.didChannelConnected()
        monitor.didReceiveMonitorReady(ok: true, now: t0)
        _ = monitor.didReceiveServerFormatListResponse(ok: true)

        monitor.didSendFormatDataRequest(ok: true, now: t0.addingTimeInterval(1))
        XCTAssertEqual(monitor.evaluateTimeouts(now: t0.addingTimeInterval(8.9)), .none)
        XCTAssertEqual(
            monitor.evaluateTimeouts(now: t0.addingTimeInterval(9.0)),
            .attemptSoftReinitialize(.formatDataResponseTimeout)
        )

        monitor.didReceiveFormatDataResponse(ok: true, now: t0.addingTimeInterval(9.5))
        XCTAssertEqual(monitor.state, .healthy)

        monitor.didChannelDisconnected()
        XCTAssertEqual(monitor.state, .stalled(.channelDisconnected))
    }

    func testPasteboardCoordinatorIsolatesMultiSessionClipboardOwnership() {
        let lanID = UUID()
        let tailscaleID = UUID()

        // Single active session always owns clipboard sync even when macOS focus is in another app.
        XCTAssertTrue(
            ClipboardPasteboardCoordinator.isDesignatedClipboardOwner(
                profileID: lanID,
                focusedProfileID: nil,
                connectedClipboardProfileIDs: [lanID],
                lastActiveClipboardProfileID: nil
            )
        )

        // With two connected sessions, only the focused session owns clipboard sync.
        XCTAssertTrue(
            ClipboardPasteboardCoordinator.isDesignatedClipboardOwner(
                profileID: lanID,
                focusedProfileID: lanID,
                connectedClipboardProfileIDs: [lanID, tailscaleID],
                lastActiveClipboardProfileID: tailscaleID
            )
        )
        XCTAssertFalse(
            ClipboardPasteboardCoordinator.isDesignatedClipboardOwner(
                profileID: tailscaleID,
                focusedProfileID: lanID,
                connectedClipboardProfileIDs: [lanID, tailscaleID],
                lastActiveClipboardProfileID: tailscaleID
            )
        )

        // When focus leaves WinInMac (e.g. user copies in Safari), only the last-active session syncs.
        XCTAssertTrue(
            ClipboardPasteboardCoordinator.isDesignatedClipboardOwner(
                profileID: lanID,
                focusedProfileID: nil,
                connectedClipboardProfileIDs: [lanID, tailscaleID],
                lastActiveClipboardProfileID: lanID
            )
        )
        XCTAssertFalse(
            ClipboardPasteboardCoordinator.isDesignatedClipboardOwner(
                profileID: tailscaleID,
                focusedProfileID: nil,
                connectedClipboardProfileIDs: [lanID, tailscaleID],
                lastActiveClipboardProfileID: lanID
            )
        )
    }

    func testEarlyMonitorReadyAndAckBeforeSessionConnectPreservesDeferredInitialSync() {
        let monitor = ClipboardChannelMonitor()
        let t0 = Date(timeIntervalSince1970: 6000)

        monitor.resetForNewSession(clipboardEnabled: true)
        monitor.didChannelConnected()
        monitor.didReceiveMonitorReady(ok: true, now: t0)

        // ACK arrives on MainActor before onConnected finishes dispatching.
        let flushedEarly = monitor.didReceiveServerFormatListResponse(ok: true)
        XCTAssertFalse(flushedEarly)
        XCTAssertEqual(monitor.state, .healthy)
        XCTAssertTrue(monitor.hasDeferredOutgoingSync)

        // Once onConnected fires, deferred sync is preserved and ready to flush.
        monitor.didSessionConnect(now: t0.addingTimeInterval(0.05))
        XCTAssertEqual(monitor.state, .healthy)
        XCTAssertTrue(monitor.canSendClientFormatListImmediately)
        XCTAssertTrue(monitor.consumeDeferredOutgoingSync())
    }

    func testSoftReinitRecoveryWithoutPriorMonitorReadyReEnablesImmediateFormatListSending() {
        let monitor = ClipboardChannelMonitor(
            timeouts: .init(monitorReady: 8, formatListResponse: 5, formatDataResponse: 8, softRecovery: 4)
        )
        let t0 = Date(timeIntervalSince1970: 7000)

        monitor.resetForNewSession(clipboardEnabled: true)
        monitor.didSessionConnect(now: t0)
        monitor.didChannelConnected()

        XCTAssertEqual(
            monitor.evaluateTimeouts(now: t0.addingTimeInterval(8.0)),
            .attemptSoftReinitialize(.monitorReadyTimeout)
        )
        monitor.didSendSoftReinitialize(ok: true, reason: .monitorReadyTimeout, now: t0.addingTimeInterval(8.0))
        XCTAssertEqual(monitor.state, .recovering)

        // Server answers the soft-reinit ClientFormatList even though MonitorReady never arrived.
        let shouldFlush = monitor.didReceiveServerFormatListResponse(ok: true)
        XCTAssertTrue(shouldFlush)
        XCTAssertEqual(monitor.state, .healthy)
        XCTAssertTrue(monitor.monitorReadyReceived)
        XCTAssertTrue(monitor.canSendClientFormatListImmediately)
    }
}
