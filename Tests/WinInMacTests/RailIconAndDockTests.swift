import CoreGraphics
import Foundation
import XCTest
@testable import WinInMac

final class RailIconAndDockTests: XCTestCase {
    func testDecode32bppBgraIconFlipsBottomUpRowsAndPreservesAlpha() throws {
        // 2x2 bottom-up BGRA:
        // Row 0 (bottom in CGImage): green (B=0, G=255, R=0, A=255)
        // Row 1 (top in CGImage): red (B=0, G=0, R=255, A=128)
        let bitsColor = Data([
            0, 255, 0, 255, 0, 255, 0, 255,
            0, 0, 255, 128, 0, 0, 255, 128
        ])
        let payload = RailWindowIconPayload(
            windowId: 1,
            cacheId: 0,
            cacheEntry: 0,
            bpp: 32,
            width: 2,
            height: 2,
            isBig: true,
            bitsColor: bitsColor,
            bitsMask: Data(),
            colorTable: Data()
        )

        let cgImage = try XCTUnwrap(RailIconDecoder.decodeIcon(payload))
        XCTAssertEqual(cgImage.width, 2)
        XCTAssertEqual(cgImage.height, 2)

        let data = try XCTUnwrap(cgImage.dataProvider?.data as Data?)
        // Top row pixel 0: premultiplied red at ~50% alpha
        XCTAssertGreaterThan(data[0], 120)
        XCTAssertEqual(data[1], 0)
        XCTAssertEqual(data[2], 0)
        XCTAssertEqual(data[3], 128)
        // Bottom row pixel 0: opaque green
        let bottomOffset = 2 * 4
        XCTAssertEqual(data[bottomOffset], 0)
        XCTAssertEqual(data[bottomOffset + 1], 255)
        XCTAssertEqual(data[bottomOffset + 2], 0)
        XCTAssertEqual(data[bottomOffset + 3], 255)
    }

    func testDecode32bppZeroAlphaFallsBackToAndMask() throws {
        // All alphas == 0; AND mask sets top-left pixel transparent (bit 1), bottom-left opaque (bit 0)
        // Mask stride for width=2 is 2 bytes/row (WORD-aligned)
        let bitsColor = Data([
            10, 20, 30, 0, 10, 20, 30, 0,
            40, 50, 60, 0, 40, 50, 60, 0
        ])
        // Row 0 (bottom): bit7=0 -> opaque, Row 1 (top): bit7=1 -> transparent
        let bitsMask = Data([
            0x00, 0x00,
            0x80, 0x00
        ])
        let payload = RailWindowIconPayload(
            windowId: 2,
            cacheId: 0,
            cacheEntry: 0,
            bpp: 32,
            width: 2,
            height: 2,
            isBig: false,
            bitsColor: bitsColor,
            bitsMask: bitsMask,
            colorTable: Data()
        )

        let cgImage = try XCTUnwrap(RailIconDecoder.decodeIcon(payload))
        let data = try XCTUnwrap(cgImage.dataProvider?.data as Data?)
        XCTAssertEqual(data[3], 0)          // top-left masked out
        XCTAssertEqual(data[4 + 3], 255)      // top-right opaque
        XCTAssertEqual(data[2 * 4 + 3], 255)  // bottom-left opaque
    }

    func testDecode24bppBgrWithMask() throws {
        // 24bpp width=2: 6 bytes pixel data + 2 bytes padding = 8 bytes? Wait: MS-RDPERP uses WORD-aligned 6 bytes.
        let bitsColor = Data([
            0xFF, 0x00, 0x00, 0x00, 0xFF, 0x00, // bottom: blue, green
            0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF  // top: red, white
        ])
        let bitsMask = Data([
            0x00, 0x00,
            0x40, 0x00 // top-right bit masked out (transparent)
        ])
        let payload = RailWindowIconPayload(
            windowId: 3,
            cacheId: 0,
            cacheEntry: 0,
            bpp: 24,
            width: 2,
            height: 2,
            isBig: true,
            bitsColor: bitsColor,
            bitsMask: bitsMask,
            colorTable: Data()
        )

        let cgImage = try XCTUnwrap(RailIconDecoder.decodeIcon(payload))
        let data = try XCTUnwrap(cgImage.dataProvider?.data as Data?)
        // Top-left is opaque red
        XCTAssertEqual(data[0], 255)
        XCTAssertEqual(data[1], 0)
        XCTAssertEqual(data[2], 0)
        XCTAssertEqual(data[3], 255)
        // Top-right is masked out
        XCTAssertEqual(data[7], 0)
    }

    func testDecodeIconRejectsInvalidDimensions() {
        let emptyPayload = RailWindowIconPayload(
            windowId: 4,
            cacheId: 0,
            cacheEntry: 0,
            bpp: 32,
            width: 0,
            height: 32,
            isBig: true,
            bitsColor: Data(),
            bitsMask: Data(),
            colorTable: Data()
        )
        XCTAssertNil(RailIconDecoder.decodeIcon(emptyPayload))

        let hugePayload = RailWindowIconPayload(
            windowId: 5,
            cacheId: 0,
            cacheEntry: 0,
            bpp: 32,
            width: 1024,
            height: 1024,
            isBig: true,
            bitsColor: Data(repeating: 0, count: 64),
            bitsMask: Data(),
            colorTable: Data()
        )
        XCTAssertNil(RailIconDecoder.decodeIcon(hugePayload))
    }

    func testDockIconComposerProducesValidIcnsAndPng() throws {
        for appKey in ["", "notepad.exe", "cmd.exe", "powershell.exe", "explorer.exe", "calc.exe"] {
            let composed = try XCTUnwrap(
                DockIconComposer.composeAppIconCGImage(
                    windowsIcon: nil,
                    appKey: appKey,
                    fallbackSymbolName: "doc.text",
                    size: 512
                )
            )
            XCTAssertEqual(composed.width, 512)
            XCTAssertEqual(composed.height, 512)

            let png = try XCTUnwrap(DockIconComposer.encodePNG(from: composed))
            XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])

            let icns = try XCTUnwrap(DockIconComposer.encodeICNS(from: composed))
            XCTAssertEqual(String(data: icns.prefix(4), encoding: .ascii), "icns")
            XCTAssertGreaterThan(icns.count, 512)
        }
    }

    func testDockIconComposerTrimsPaddingAndAdaptsTileLuminance() throws {
        // 32x32 bottom-up RGBA icon with bright white pixels centered in transparent border
        var bits = [UInt8](repeating: 0, count: 32 * 32 * 4)
        for y in 8..<24 {
            for x in 8..<24 {
                let offset = (y * 32 + x) * 4
                bits[offset] = 250
                bits[offset + 1] = 250
                bits[offset + 2] = 250
                bits[offset + 3] = 255
            }
        }
        let payload = RailWindowIconPayload(
            windowId: 10,
            cacheId: 0,
            cacheEntry: 0,
            bpp: 32,
            width: 32,
            height: 32,
            isBig: true,
            bitsColor: Data(bits),
            bitsMask: Data(),
            colorTable: Data()
        )
        let source = try XCTUnwrap(RailIconDecoder.decodeIcon(payload))
        let composed = try XCTUnwrap(
            DockIconComposer.composeAppIconCGImage(
                windowsIcon: source,
                appKey: "customwhite.exe",
                fallbackSymbolName: "macwindow",
                size: 512
            )
        )
        XCTAssertEqual(composed.width, 512)
        XCTAssertEqual(composed.height, 512)

        // Adaptive dark backdrop expected near top-left tile corner (100, 100) for white source icon
        let data = try XCTUnwrap(composed.dataProvider?.data as Data?)
        let sampleOffset = (100 * 512 + 100) * 4
        XCTAssertLessThan(data[sampleOffset], 80)
        XCTAssertGreaterThan(data[sampleOffset + 3], 200)
    }

    func testDockEligibilityFiltersSystemHelperWindows() {
        var notepad = RailWindowModel(windowId: 100)
        notepad.apply(
            RailWindowUpdatePayload(
                windowId: 100,
                fieldFlags: RailWindowFieldFlags.style | RailWindowFieldFlags.title | RailWindowFieldFlags.wndSize | RailWindowFieldFlags.show,
                style: RailWindowFieldFlags.wsVisible | RailWindowFieldFlags.wsCaption,
                showState: RailWindowFieldFlags.showNormal,
                title: "无标题 - 记事本",
                windowWidth: 900,
                windowHeight: 700,
                isNew: true
            )
        )
        XCTAssertTrue(notepad.isDockEligibleAppWindow)

        for helperTitle in ["Windows 输入体验", "Rdptray", "CiceroUIWndFrame-TF_FloatingLangBar_WndTitle"] {
            var helper = RailWindowModel(windowId: 200)
            helper.apply(
                RailWindowUpdatePayload(
                    windowId: 200,
                    fieldFlags: RailWindowFieldFlags.style | RailWindowFieldFlags.title | RailWindowFieldFlags.wndSize | RailWindowFieldFlags.show,
                    style: RailWindowFieldFlags.wsVisible | RailWindowFieldFlags.wsCaption,
                    showState: RailWindowFieldFlags.showNormal,
                    title: helperTitle,
                    windowWidth: 800,
                    windowHeight: 600,
                    isNew: true
                )
            )
            XCTAssertFalse(helper.isDockEligibleAppWindow, "Expected \(helperTitle) to be filtered out")
        }

        var tiny = RailWindowModel(windowId: 300)
        tiny.apply(
            RailWindowUpdatePayload(
                windowId: 300,
                fieldFlags: RailWindowFieldFlags.style | RailWindowFieldFlags.title | RailWindowFieldFlags.wndSize | RailWindowFieldFlags.show,
                style: RailWindowFieldFlags.wsVisible | RailWindowFieldFlags.wsCaption,
                showState: RailWindowFieldFlags.showNormal,
                title: "Tiny",
                windowWidth: 40,
                windowHeight: 20,
                isNew: true
            )
        )
        XCTAssertFalse(tiny.isDockEligibleAppWindow)
    }

    func testStableAppKeyAndDeterministicBundleIdentifier() {
        XCTAssertEqual(
            RemoteAppDefinition.normalizeAppKey(program: #"C:\Windows\System32\notepad.exe"#),
            "notepad.exe"
        )
        XCTAssertEqual(
            RemoteAppDefinition.normalizeAppKey(program: "||excel"),
            "alias-excel"
        )
        XCTAssertEqual(
            RemoteAppDefinition.derivedDisplayName(fromTitle: "无标题 - 记事本", fallbackProgram: #"C:\Windows\System32\notepad.exe"#),
            "记事本"
        )

        let id = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let b1 = DockProxyManager.bundleIdentifier(profileID: id, appKey: "notepad.exe")
        let b2 = DockProxyManager.bundleIdentifier(profileID: id, appKey: "NOTEPAD.EXE")
        XCTAssertEqual(b1, b2)
        XCTAssertTrue(b1.hasPrefix("io.github.wininmac.dockapp."))
    }

    func testCommandResolverHandlesShorthandsArgumentsQuotesAndAliases() throws {
        let cmdApp = try XCTUnwrap(RemoteAppCommandResolver.resolve("cmd"))
        XCTAssertEqual(cmdApp.name, "命令提示符")
        XCTAssertEqual(cmdApp.program, #"C:\Windows\System32\cmd.exe"#)
        XCTAssertEqual(cmdApp.arguments, "")

        let calcApp = try XCTUnwrap(RemoteAppCommandResolver.resolve("CALC"))
        XCTAssertEqual(calcApp.name, "计算器")
        XCTAssertEqual(calcApp.program, #"C:\Windows\System32\calc.exe"#)

        let notepadWithArg = try XCTUnwrap(RemoteAppCommandResolver.resolve(#"notepad C:\notes.txt"#))
        XCTAssertEqual(notepadWithArg.name, "记事本")
        XCTAssertEqual(notepadWithArg.program, #"C:\Windows\System32\notepad.exe"#)
        XCTAssertEqual(notepadWithArg.arguments, #"C:\notes.txt"#)

        let cmdWithArgs = try XCTUnwrap(RemoteAppCommandResolver.resolve("cmd /k ipconfig"))
        XCTAssertEqual(cmdWithArgs.program, #"C:\Windows\System32\cmd.exe"#)
        XCTAssertEqual(cmdWithArgs.arguments, "/k ipconfig")

        let quotedCustom = try XCTUnwrap(RemoteAppCommandResolver.resolve(#""C:\Program Files\Tencent\WeChat\WeChat.exe" --multi"#))
        XCTAssertEqual(quotedCustom.program, #"C:\Program Files\Tencent\WeChat\WeChat.exe"#)
        XCTAssertEqual(quotedCustom.arguments, "--multi")

        let alias = try XCTUnwrap(RemoteAppCommandResolver.resolve("||excel"))
        XCTAssertEqual(alias.program, "||excel")

        let chineseShortcut = try XCTUnwrap(RemoteAppCommandResolver.resolve("计算器"))
        XCTAssertEqual(chineseShortcut.program, #"C:\Windows\System32\calc.exe"#)

        XCTAssertNil(RemoteAppCommandResolver.resolve("   "))
    }

    func testConnectionProfileRecordsMruAndOrdersQuickLaunchApps() {
        var profile = ConnectionProfile(name: "云办公", host: "10.0.0.2", username: "Admin")
        let t1 = Date(timeIntervalSince1970: 1000)
        let t2 = Date(timeIntervalSince1970: 2000)
        let t3 = Date(timeIntervalSince1970: 3000)

        let notepad = RemoteAppDefinition.builtInPresets[0]
        let calc = RemoteAppDefinition.builtInPresets[3]

        profile.recordRemoteAppLaunch(notepad, at: t1)
        profile.recordRemoteAppLaunch(calc, at: t2)
        // Re-launching notepad should promote it to #1 without duplicating
        profile.recordRemoteAppLaunch(notepad, at: t3)

        XCTAssertEqual(profile.savedRemoteApps.count, 2)
        XCTAssertEqual(profile.savedRemoteApps.first?.stableAppKey, "notepad.exe")

        let quick = profile.quickLaunchRemoteApps
        XCTAssertEqual(quick.count, RemoteAppDefinition.builtInPresets.count)
        XCTAssertEqual(quick[0].stableAppKey, "notepad.exe")
        XCTAssertEqual(quick[1].stableAppKey, "calc.exe")
    }

    @MainActor
    func testDisconnectAllRemoteAppsClosesEveryActiveRailCoordinatorAndClearsState() {
        let manager = SessionWindowManager()
        let profileA = ConnectionProfile(name: "主机 A", host: "10.0.0.10", username: "Admin")
        let profileB = ConnectionProfile(name: "主机 B", host: "10.0.0.11", username: "Admin")
        let notepad = RemoteAppDefinition.builtInPresets[0]
        let calc = RemoteAppDefinition.builtInPresets[3]

        let coordA = manager.createAndRegisterRailCoordinatorForTesting(profile: profileA, app: notepad)
        let coordB = manager.createAndRegisterRailCoordinatorForTesting(profile: profileB, app: calc)
        defer {
            coordA.closeAll()
            coordB.closeAll()
            DockProxyHostBridge.shared.pendingPasswordLaunch = nil
        }

        DockProxyHostBridge.shared.pendingPasswordLaunch = PendingDockLaunchRequest(profile: profileA, app: notepad)

        var completionCalled = false
        let didDisconnect = manager.disconnectAllRemoteApps {
            completionCalled = true
        }

        XCTAssertTrue(didDisconnect)
        XCTAssertTrue(completionCalled)
        XCTAssertTrue(manager.activeRailCoordinators.isEmpty)
        XCTAssertEqual(manager.activeMode(for: profileA.id), .none)
        XCTAssertEqual(manager.activeMode(for: profileB.id), .none)
        XCTAssertNil(manager.status(for: profileA.id))
        XCTAssertNil(manager.status(for: profileB.id))
        XCTAssertNil(DockProxyHostBridge.shared.pendingPasswordLaunch)

        var secondCompletionCalled = false
        let secondDidDisconnect = manager.disconnectAllRemoteApps {
            secondCompletionCalled = true
        }
        XCTAssertFalse(secondDidDisconnect)
        XCTAssertTrue(secondCompletionCalled)
    }

    @MainActor
    func testFocusDesktopDisconnectsActiveRemoteApps() {
        let manager = SessionWindowManager()
        let profileA = ConnectionProfile(name: "桌面主机", host: "10.0.0.20", username: "Admin")
        let profileB = ConnectionProfile(name: "应用主机", host: "10.0.0.21", username: "Admin")
        _ = manager.createAndRegisterDesktopControllerForTesting(profile: profileA)
        let railCoord = manager.createAndRegisterRailCoordinatorForTesting(
            profile: profileB,
            app: RemoteAppDefinition.builtInPresets[0]
        )
        defer {
            manager.disconnect(for: profileA.id)
            railCoord.closeAll()
        }

        let focused = manager.focusDesktop(for: profileA.id)
        XCTAssertTrue(focused)
        XCTAssertEqual(manager.activeMode(for: profileA.id), .desktop)
        XCTAssertTrue(manager.activeRailCoordinators.isEmpty)
        XCTAssertEqual(manager.activeMode(for: profileB.id), .none)
    }

    func testDockProxyEventDecisionPreventsHijackingDesktopMode() {
        XCTAssertEqual(
            DockProxyHostBridge.decideProxyEvent(
                action: "activate",
                hasActiveRailForProfile: true,
                hasAnyActiveDesktop: true,
                hasMatchedProfileWithProgram: true,
                isTerminatingProxy: true
            ),
            .terminateOrphanedProxy
        )
        XCTAssertEqual(
            DockProxyHostBridge.decideProxyEvent(
                action: "launch",
                hasActiveRailForProfile: false,
                hasAnyActiveDesktop: true,
                hasMatchedProfileWithProgram: true,
                isTerminatingProxy: true
            ),
            .terminateOrphanedProxy
        )
        XCTAssertEqual(
            DockProxyHostBridge.decideProxyEvent(
                action: "activate",
                hasActiveRailForProfile: false,
                hasAnyActiveDesktop: true,
                hasMatchedProfileWithProgram: true,
                isTerminatingProxy: false
            ),
            .terminateOrphanedProxy
        )
        XCTAssertEqual(
            DockProxyHostBridge.decideProxyEvent(
                action: "focusWindow",
                hasActiveRailForProfile: false,
                hasAnyActiveDesktop: true,
                hasMatchedProfileWithProgram: true,
                isTerminatingProxy: false
            ),
            .terminateOrphanedProxy
        )
        XCTAssertEqual(
            DockProxyHostBridge.decideProxyEvent(
                action: "activate",
                hasActiveRailForProfile: true,
                hasAnyActiveDesktop: false,
                hasMatchedProfileWithProgram: true,
                isTerminatingProxy: false
            ),
            .focusRailApp
        )
        XCTAssertEqual(
            DockProxyHostBridge.decideProxyEvent(
                action: "activate",
                hasActiveRailForProfile: false,
                hasAnyActiveDesktop: false,
                hasMatchedProfileWithProgram: true,
                isTerminatingProxy: false
            ),
            .launchOrPrompt
        )
        XCTAssertEqual(
            DockProxyHostBridge.decideProxyEvent(
                action: "launch",
                hasActiveRailForProfile: false,
                hasAnyActiveDesktop: true,
                hasMatchedProfileWithProgram: true,
                isTerminatingProxy: false
            ),
            .launchOrPrompt
        )
        XCTAssertEqual(
            DockProxyHostBridge.decideProxyEvent(
                action: "quit",
                hasActiveRailForProfile: false,
                hasAnyActiveDesktop: false,
                hasMatchedProfileWithProgram: true,
                isTerminatingProxy: false
            ),
            .terminateOrphanedProxy
        )
    }

    @MainActor
    func testDockProxyManagerMarksTerminatingPID() {
        let manager = DockProxyManager.shared
        let syntheticPID: pid_t = 999_999
        manager.markProxyTerminating(pid: syntheticPID)
        XCTAssertTrue(manager.isProxyTerminating(pid: syntheticPID))
        XCTAssertFalse(manager.isProxyTerminating(pid: 0))
        XCTAssertFalse(manager.isProxyTerminating(pid: 999_998))
    }

    func testPackagedAUMIDNormalizationAndStableKey() throws {
        let aumid = "OpenAI.Codex_2p2nqsd0c76g0!App"
        XCTAssertTrue(RemoteAppDefinition.isPackagedAUMID(aumid))
        XCTAssertFalse(RemoteAppDefinition.isPackagedAUMID(#"C:\Windows\System32\notepad.exe"#))
        XCTAssertFalse(RemoteAppDefinition.isPackagedAUMID("||excel"))
        XCTAssertFalse(RemoteAppDefinition.isPackagedAUMID("notepad.exe"))

        let rawDef = RemoteAppDefinition(name: "Codex", program: aumid)
        let normalized = rawDef.normalizedForExecution()
        XCTAssertEqual(normalized.program, #"C:\Windows\explorer.exe"#)
        XCTAssertEqual(normalized.arguments, #"shell:AppsFolder\OpenAI.Codex_2p2nqsd0c76g0!App"#)
        XCTAssertEqual(normalized.stableAppKey, "openai.codex_2p2nqsd0c76g0!app")
        XCTAssertNotEqual(normalized.stableAppKey, "explorer.exe")
        XCTAssertEqual(normalized.shortDisplayHint, aumid)

        XCTAssertEqual(
            RemoteAppDefinition.derivedDisplayName(fromTitle: "", fallbackProgram: aumid),
            "Codex"
        )

        let resolved = try XCTUnwrap(RemoteAppCommandResolver.resolve(aumid))
        XCTAssertEqual(resolved.program, #"C:\Windows\explorer.exe"#)
        XCTAssertEqual(resolved.arguments, #"shell:AppsFolder\OpenAI.Codex_2p2nqsd0c76g0!App"#)
        XCTAssertEqual(resolved.name, "Codex")
    }

    @MainActor
    func testRailHistoryRecordsOnlyOnExecSuccessAndSkipsFailures() {
        let badApp = RemoteAppDefinition(name: "badcmd", program: "badcmd.exe")
        let notepad = RemoteAppDefinition.builtInPresets[0]
        let calc = RemoteAppDefinition.builtInPresets[3]

        var latestProfile = ConnectionProfile(name: "云办公", host: "10.0.0.30", username: "Admin")
        let coordinator = RailSessionCoordinator(
            profile: latestProfile,
            initialApp: badApp,
            rememberInitialApp: true,
            onProfileUpdated: { updated in
                latestProfile = updated
            },
            onClosed: { _ in }
        )
        defer {
            coordinator.closeAll()
        }

        coordinator.handleRailExecResult(execResult: 0x0005, exeOrFile: "badcmd.exe")
        XCTAssertTrue(latestProfile.savedRemoteApps.isEmpty)
        XCTAssertTrue(coordinator.sessionController.profile.savedRemoteApps.isEmpty)

        coordinator.enqueuePendingLaunchForTesting(notepad, rememberInHistory: true)
        coordinator.handleRailExecResult(execResult: 0, exeOrFile: #"C:\Windows\System32\notepad.exe"#)
        XCTAssertEqual(latestProfile.savedRemoteApps.count, 1)
        XCTAssertEqual(latestProfile.savedRemoteApps.first?.stableAppKey, "notepad.exe")

        coordinator.enqueuePendingLaunchForTesting(calc, rememberInHistory: false)
        coordinator.handleRailExecResult(execResult: 0, exeOrFile: #"C:\Windows\System32\calc.exe"#)
        XCTAssertEqual(latestProfile.savedRemoteApps.count, 1)
        XCTAssertEqual(latestProfile.savedRemoteApps.first?.stableAppKey, "notepad.exe")
    }

    func testDecode4bppThreeByteRGBTRIPLEPalette() throws {
        // 2x1 4bpp image: pixel 0 -> index 0 (Red: B=0,G=0,R=255), pixel 1 -> index 1 (Blue: B=255,G=0,R=0)
        // 16 entries * 3 bytes = 48 bytes RGBTRIPLE palette.
        var colorTable = Data(repeating: 0, count: 16 * 3)
        colorTable[0] = 0; colorTable[1] = 0; colorTable[2] = 255 // index 0 = Red (BGR)
        colorTable[3] = 255; colorTable[4] = 0; colorTable[5] = 0 // index 1 = Blue (BGR)

        let bitsColor = Data([0x01, 0x00]) // WORD-aligned row (nibble 0 = 0, nibble 1 = 1)
        let payload = RailWindowIconPayload(
            windowId: 11,
            cacheId: 0,
            cacheEntry: 0,
            bpp: 4,
            width: 2,
            height: 1,
            isBig: false,
            bitsColor: bitsColor,
            bitsMask: Data(),
            colorTable: colorTable
        )
        let cgImage = try XCTUnwrap(RailIconDecoder.decodeIcon(payload))
        let data = try XCTUnwrap(cgImage.dataProvider?.data as Data?)
        // Pixel 0: Red (255, 0, 0, 255)
        XCTAssertEqual(data[0], 255)
        XCTAssertEqual(data[1], 0)
        XCTAssertEqual(data[2], 0)
        XCTAssertEqual(data[3], 255)
        // Pixel 1: Blue (0, 0, 255, 255)
        XCTAssertEqual(data[4], 0)
        XCTAssertEqual(data[5], 0)
        XCTAssertEqual(data[6], 255)
        XCTAssertEqual(data[7], 255)
    }

    func testCommandResolverDoesNotHijackExplorerWithSavedAUMIDOrReplayMruArgs() throws {
        let savedAUMID = RemoteAppDefinition(
            name: "Codex",
            program: "OpenAI.Codex_2p2nqsd0c76g0!App"
        ).normalizedForExecution()
        let savedCmdWithArgs = RemoteAppDefinition(
            name: "命令提示符",
            program: #"C:\Windows\System32\cmd.exe"#,
            arguments: "/c ipconfig"
        )
        let savedApps = [savedAUMID, savedCmdWithArgs]

        let explorer = try XCTUnwrap(
            RemoteAppCommandResolver.resolve(#"C:\Windows\explorer.exe"#, savedApps: savedApps)
        )
        XCTAssertEqual(explorer.program, #"C:\Windows\explorer.exe"#)
        XCTAssertEqual(explorer.arguments, "")

        let bareCmd = try XCTUnwrap(
            RemoteAppCommandResolver.resolve("cmd", savedApps: savedApps)
        )
        XCTAssertEqual(bareCmd.program, #"C:\Windows\System32\cmd.exe"#)
        XCTAssertEqual(bareCmd.arguments, "")
        XCTAssertNotEqual(bareCmd.id, savedCmdWithArgs.id)
    }
}
