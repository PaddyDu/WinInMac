import XCTest
@testable import WinInMac

final class DesktopWindowActivationTests: XCTestCase {
    func testShouldHideControlCenterForFullScreen() {
        XCTAssertTrue(
            DesktopActivationPolicy.shouldHideControlCenterForFullScreen(
                controlCenterVisible: true,
                controlCenterMiniaturized: false,
                controlCenterHasSheet: false,
                screenCount: 1,
                sameScreen: false
            )
        )
        XCTAssertTrue(
            DesktopActivationPolicy.shouldHideControlCenterForFullScreen(
                controlCenterVisible: true,
                controlCenterMiniaturized: false,
                controlCenterHasSheet: false,
                screenCount: 2,
                sameScreen: true
            )
        )
        XCTAssertFalse(
            DesktopActivationPolicy.shouldHideControlCenterForFullScreen(
                controlCenterVisible: true,
                controlCenterMiniaturized: false,
                controlCenterHasSheet: false,
                screenCount: 2,
                sameScreen: false
            )
        )
        XCTAssertFalse(
            DesktopActivationPolicy.shouldHideControlCenterForFullScreen(
                controlCenterVisible: false,
                controlCenterMiniaturized: false,
                controlCenterHasSheet: false,
                screenCount: 1,
                sameScreen: true
            )
        )
        XCTAssertFalse(
            DesktopActivationPolicy.shouldHideControlCenterForFullScreen(
                controlCenterVisible: true,
                controlCenterMiniaturized: true,
                controlCenterHasSheet: false,
                screenCount: 1,
                sameScreen: true
            )
        )
        XCTAssertFalse(
            DesktopActivationPolicy.shouldHideControlCenterForFullScreen(
                controlCenterVisible: true,
                controlCenterMiniaturized: false,
                controlCenterHasSheet: true,
                screenCount: 1,
                sameScreen: true
            )
        )
    }

    func testShouldRestoreDesktopOnActivate() {
        XCTAssertTrue(
            DesktopActivationPolicy.shouldRestoreDesktopOnActivate(
                hasValidDesktopCandidate: true,
                suppressRestore: false,
                isDirectClickOnControlCenter: false
            )
        )
        XCTAssertFalse(
            DesktopActivationPolicy.shouldRestoreDesktopOnActivate(
                hasValidDesktopCandidate: true,
                suppressRestore: false,
                isDirectClickOnControlCenter: true
            )
        )
        XCTAssertFalse(
            DesktopActivationPolicy.shouldRestoreDesktopOnActivate(
                hasValidDesktopCandidate: true,
                suppressRestore: true,
                isDirectClickOnControlCenter: false
            )
        )
        XCTAssertFalse(
            DesktopActivationPolicy.shouldRestoreDesktopOnActivate(
                hasValidDesktopCandidate: false,
                suppressRestore: false,
                isDirectClickOnControlCenter: false
            )
        )
    }

    @MainActor
    func testSessionWindowUIStateHintLifecycle() {
        let state = SessionWindowUIState()
        XCTAssertFalse(state.showFullScreenExitHint)

        state.presentFullScreenExitHint(duration: 10.0)
        XCTAssertTrue(state.showFullScreenExitHint)

        // Hovering pauses auto-dismiss, unhovering schedules a short dismiss without breaking visible state immediately
        state.setFullScreenHintHovering(true)
        XCTAssertTrue(state.showFullScreenExitHint)
        state.setFullScreenHintHovering(false)
        XCTAssertTrue(state.showFullScreenExitHint)

        state.dismissFullScreenExitHint()
        XCTAssertFalse(state.showFullScreenExitHint)
    }

    func testValidatedWindowFrameClampsAndSelectsBestScreen() {
        let builtIn = CGRect(x: 0, y: 38, width: 1512, height: 944)
        let externalRight = CGRect(x: 1512, y: 0, width: 2560, height: 1415)

        // Frame comfortably inside built-in screen remains unchanged.
        let comfortable = WindowFrameRect(x: 100, y: 80, width: 1200, height: 760)
        XCTAssertEqual(
            DesktopDisplayPolicy.validatedWindowFrame(saved: comfortable, screenVisibleFrames: [builtIn]),
            CGRect(x: 100, y: 80, width: 1200, height: 760)
        )

        // Frame saved on disconnected secondary monitor returns nil.
        let disconnected = WindowFrameRect(x: 1800, y: 120, width: 1400, height: 900)
        XCTAssertNil(
            DesktopDisplayPolicy.validatedWindowFrame(saved: disconnected, screenVisibleFrames: [builtIn])
        )

        // Oversized frame saved on an external primary display clamps to built-in screen bounds.
        let oversizedClamshell = WindowFrameRect(x: 180, y: 80, width: 2200, height: 1300)
        XCTAssertEqual(
            DesktopDisplayPolicy.validatedWindowFrame(saved: oversizedClamshell, screenVisibleFrames: [builtIn]),
            CGRect(x: 0, y: 38, width: 1512, height: 944)
        )

        // Partially overhanging frame clamps back into visibleFrame.
        let overhanging = WindowFrameRect(x: 700, y: 300, width: 1000, height: 800)
        XCTAssertEqual(
            DesktopDisplayPolicy.validatedWindowFrame(saved: overhanging, screenVisibleFrames: [builtIn]),
            CGRect(x: 512, y: 182, width: 1000, height: 800)
        )

        // Multi-screen setup picks the display with the largest overlap area.
        let spanningMostlyRight = WindowFrameRect(x: 1360, y: 100, width: 1200, height: 800)
        XCTAssertEqual(
            DesktopDisplayPolicy.validatedWindowFrame(
                saved: spanningMostlyRight,
                screenVisibleFrames: [builtIn, externalRight]
            ),
            CGRect(x: 1512, y: 100, width: 1200, height: 800)
        )
    }

    func testShouldSendMonitorLayoutHandlesScaleChangesAndServerClamping() {
        // Same pixel dimensions (1920x1080) moving from 2x (200%) to 1x (100%) MUST trigger layout send.
        XCTAssertTrue(
            DesktopDisplayPolicy.shouldSendMonitorLayout(
                force: false,
                requestedWidth: 1920,
                requestedHeight: 1080,
                requestedScaleFactor: 100,
                currentRemoteSize: CGSize(width: 1920, height: 1080),
                appliedScaleFactor: 200,
                lastClampedLayout: nil
            )
        )

        // Exact pixel size + scale match skips redundant send.
        XCTAssertFalse(
            DesktopDisplayPolicy.shouldSendMonitorLayout(
                force: false,
                requestedWidth: 1920,
                requestedHeight: 1080,
                requestedScaleFactor: 100,
                currentRemoteSize: CGSize(width: 1920, height: 1080),
                appliedScaleFactor: 100,
                lastClampedLayout: nil
            )
        )

        // Server-clamped 5K/6K HiDPI layout skips repeated resends for same requested dimensions & scale.
        let clamped = DesktopDisplayPolicy.ClampedMonitorLayout(
            requestedWidth: 6016,
            requestedHeight: 3384,
            sentWidth: 4096,
            sentHeight: 2304,
            scaleFactor: 200
        )
        XCTAssertFalse(
            DesktopDisplayPolicy.shouldSendMonitorLayout(
                force: false,
                requestedWidth: 6016,
                requestedHeight: 3384,
                requestedScaleFactor: 200,
                currentRemoteSize: CGSize(width: 4096, height: 2304),
                appliedScaleFactor: 200,
                lastClampedLayout: clamped
            )
        )

        // New requested size or scale invalidates the cached clamp and triggers send.
        XCTAssertTrue(
            DesktopDisplayPolicy.shouldSendMonitorLayout(
                force: false,
                requestedWidth: 5120,
                requestedHeight: 2880,
                requestedScaleFactor: 200,
                currentRemoteSize: CGSize(width: 4096, height: 2304),
                appliedScaleFactor: 200,
                lastClampedLayout: clamped
            )
        )

        // Force always sends even when everything matches.
        XCTAssertTrue(
            DesktopDisplayPolicy.shouldSendMonitorLayout(
                force: true,
                requestedWidth: 1920,
                requestedHeight: 1080,
                requestedScaleFactor: 100,
                currentRemoteSize: CGSize(width: 1920, height: 1080),
                appliedScaleFactor: 100,
                lastClampedLayout: nil
            )
        )
    }

    func testSanitizedControlCenterCollectionBehaviorDisablesFullScreen() {
        let initial: NSWindow.CollectionBehavior = [
            .managed,
            .fullScreenPrimary,
            .fullScreenAuxiliary,
            .fullScreenAllowsTiling
        ]
        let sanitized = DesktopActivationPolicy.sanitizedControlCenterCollectionBehavior(initial)

        XCTAssertTrue(sanitized.contains(.managed))
        XCTAssertTrue(sanitized.contains(.fullScreenNone))
        XCTAssertFalse(sanitized.contains(.fullScreenPrimary))
        XCTAssertFalse(sanitized.contains(.fullScreenAuxiliary))
        XCTAssertFalse(sanitized.contains(.fullScreenAllowsTiling))
    }

    func testFullScreenPresentationOptionsAutoHidesToolbarAndMenuBar() {
        let defaultProposed: NSApplication.PresentationOptions = [.fullScreen, .autoHideDock, .autoHideMenuBar]
        let defaultResolved = DesktopActivationPolicy.fullScreenPresentationOptions(proposed: defaultProposed)
        XCTAssertTrue(defaultResolved.contains(.fullScreen))
        XCTAssertTrue(defaultResolved.contains(.autoHideDock))
        XCTAssertTrue(defaultResolved.contains(.autoHideMenuBar))
        XCTAssertTrue(defaultResolved.contains(.autoHideToolbar))
        XCTAssertFalse(defaultResolved.contains(.hideDock))
        XCTAssertFalse(defaultResolved.contains(.hideMenuBar))

        let conflictingProposed: NSApplication.PresentationOptions = [.fullScreen, .hideDock, .hideMenuBar]
        let conflictingResolved = DesktopActivationPolicy.fullScreenPresentationOptions(proposed: conflictingProposed)
        XCTAssertTrue(conflictingResolved.contains(.fullScreen))
        XCTAssertTrue(conflictingResolved.contains(.autoHideDock))
        XCTAssertTrue(conflictingResolved.contains(.autoHideMenuBar))
        XCTAssertTrue(conflictingResolved.contains(.autoHideToolbar))
        XCTAssertFalse(conflictingResolved.contains(.hideDock))
        XCTAssertFalse(conflictingResolved.contains(.hideMenuBar))
    }

    @MainActor
    func testDesktopWindowDelegateReturnsAutoHideFullScreenOptions() throws {
        let manager = SessionWindowManager()
        let profile = ConnectionProfile(name: "全屏测试", host: "10.0.0.30", username: "Admin")
        let controller = manager.createAndRegisterDesktopControllerForTesting(profile: profile)
        defer {
            manager.disconnect(for: profile.id)
        }
        let window = try XCTUnwrap(controller.window)
        let resolved = controller.window(
            window,
            willUseFullScreenPresentationOptions: [.fullScreen, .autoHideDock, .autoHideMenuBar]
        )
        XCTAssertTrue(resolved.contains(.fullScreen))
        XCTAssertTrue(resolved.contains(.autoHideDock))
        XCTAssertTrue(resolved.contains(.autoHideMenuBar))
        XCTAssertTrue(resolved.contains(.autoHideToolbar))
        XCTAssertFalse(resolved.contains(.hideDock))
        XCTAssertFalse(resolved.contains(.hideMenuBar))
    }

    @MainActor
    func testAppDelegateDoesNotTerminateAfterLastWindowClosed() {
        let delegate = WinInMacAppDelegate()
        XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    }
}
