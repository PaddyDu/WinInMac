import XCTest
import Carbon.HIToolbox
import AppKit
@testable import WinInMac

final class ShortcutTranslatorTests: XCTestCase {
    func testSystemShortcutsPassToMacOS() {
        let translator = ShortcutTranslator()
        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_Tab), modifiers: [.command], shortcutMappingEnabled: true),
            .passToMacOS
        )
        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_Q), modifiers: [.command], shortcutMappingEnabled: true),
            .passToMacOS
        )
        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_F), modifiers: [.control, .command], shortcutMappingEnabled: true),
            .passToMacOS
        )
        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_Space), modifiers: [.command], shortcutMappingEnabled: true),
            .passToMacOS
        )
        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_Grave), modifiers: [.command], shortcutMappingEnabled: true),
            .passToMacOS
        )
    }

    func testCommandCopyMapsToCtrlCWhenEnabled() {
        let translator = ShortcutTranslator()
        let action = translator.handleKeyDown(
            keyCode: UInt16(kVK_ANSI_C),
            modifiers: [.command],
            shortcutMappingEnabled: true
        )
        XCTAssertEqual(action, .handled([
            RDPKeyEvent(scancode: .lCtrl, isDown: true),
            RDPKeyEvent(scancode: .keyC, isDown: true),
            RDPKeyEvent(scancode: .keyC, isDown: false),
            RDPKeyEvent(scancode: .lCtrl, isDown: false)
        ]))
    }

    func testCommandShiftZMapsToCtrlYAndRestoresShift() {
        let translator = ShortcutTranslator()
        _ = translator.handleFlagsChanged(keyCode: UInt16(kVK_Shift), modifiers: [.shift])

        let action = translator.handleKeyDown(
            keyCode: UInt16(kVK_ANSI_Z),
            modifiers: [.command, .shift],
            shortcutMappingEnabled: true
        )
        XCTAssertEqual(action, .handled([
            RDPKeyEvent(scancode: .lShift, isDown: false),
            RDPKeyEvent(scancode: .lCtrl, isDown: true),
            RDPKeyEvent(scancode: .keyY, isDown: true),
            RDPKeyEvent(scancode: .keyY, isDown: false),
            RDPKeyEvent(scancode: .lCtrl, isDown: false),
            RDPKeyEvent(scancode: .lShift, isDown: true)
        ]))
    }

    func testCommandShortcutsIgnoredWhenMappingDisabled() {
        let translator = ShortcutTranslator()
        let action = translator.handleKeyDown(
            keyCode: UInt16(kVK_ANSI_C),
            modifiers: [.command],
            shortcutMappingEnabled: false
        )
        XCTAssertEqual(action, .ignored)
    }

    func testBareCommandDoesNotEmitWinKey() {
        let translator = ShortcutTranslator()
        let down = translator.handleFlagsChanged(keyCode: UInt16(kVK_Command), modifiers: [.command])
        let up = translator.handleFlagsChanged(keyCode: UInt16(kVK_Command), modifiers: [])
        XCTAssertTrue(down.isEmpty)
        XCTAssertTrue(up.isEmpty)
    }

    func testReleaseAllKeysClearsHeldKeysAndModifiers() {
        let translator = ShortcutTranslator()
        _ = translator.handleFlagsChanged(keyCode: UInt16(kVK_Control), modifiers: [.control])
        _ = translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_A), modifiers: [], shortcutMappingEnabled: true)

        let releaseEvents = translator.releaseAllKeys()
        XCTAssertTrue(translator.pressedScancodes.isEmpty)
        XCTAssertTrue(releaseEvents.contains(RDPKeyEvent(scancode: .lCtrl, isDown: false)))
        XCTAssertTrue(releaseEvents.contains(RDPKeyEvent(scancode: RDPScancode(code: 0x1E), isDown: false)))
        XCTAssertTrue(releaseEvents.allSatisfy { !$0.isDown })
    }

    func testCommandShiftNPassesToMacOS() {
        let translator = ShortcutTranslator()
        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_N), modifiers: [.command, .shift], shortcutMappingEnabled: true),
            .passToMacOS
        )
    }

    func testExtendedParallelsCommandShortcuts() {
        let translator = ShortcutTranslator()

        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_T), modifiers: [.command], shortcutMappingEnabled: true),
            .handled([
                RDPKeyEvent(scancode: .lCtrl, isDown: true),
                RDPKeyEvent(scancode: .keyT, isDown: true),
                RDPKeyEvent(scancode: .keyT, isDown: false),
                RDPKeyEvent(scancode: .lCtrl, isDown: false)
            ])
        )

        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_LeftBracket), modifiers: [.command], shortcutMappingEnabled: true),
            .handled([
                RDPKeyEvent(scancode: .lAlt, isDown: true),
                RDPKeyEvent(scancode: .leftArrow, isDown: true),
                RDPKeyEvent(scancode: .leftArrow, isDown: false),
                RDPKeyEvent(scancode: .lAlt, isDown: false)
            ])
        )

        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_LeftArrow), modifiers: [.command], shortcutMappingEnabled: true),
            .handled([
                RDPKeyEvent(scancode: .home, isDown: true),
                RDPKeyEvent(scancode: .home, isDown: false)
            ])
        )

        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_RightArrow), modifiers: [.command, .shift], shortcutMappingEnabled: true),
            .handled([
                RDPKeyEvent(scancode: .lShift, isDown: true),
                RDPKeyEvent(scancode: .end, isDown: true),
                RDPKeyEvent(scancode: .end, isDown: false),
                RDPKeyEvent(scancode: .lShift, isDown: false)
            ])
        )

        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_Delete), modifiers: [.command], shortcutMappingEnabled: true),
            .handled([
                RDPKeyEvent(scancode: .lShift, isDown: true),
                RDPKeyEvent(scancode: .home, isDown: true),
                RDPKeyEvent(scancode: .home, isDown: false),
                RDPKeyEvent(scancode: .lShift, isDown: false),
                RDPKeyEvent(scancode: .backspace, isDown: true),
                RDPKeyEvent(scancode: .backspace, isDown: false)
            ])
        )
    }

    func testOptionWordNavigationAndDeletion() {
        let translator = ShortcutTranslator()
        _ = translator.handleFlagsChanged(keyCode: UInt16(kVK_Option), modifiers: [.option])

        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_LeftArrow), modifiers: [.option], shortcutMappingEnabled: true),
            .handled([
                RDPKeyEvent(scancode: .lAlt, isDown: false),
                RDPKeyEvent(scancode: .lCtrl, isDown: true),
                RDPKeyEvent(scancode: .leftArrow, isDown: true),
                RDPKeyEvent(scancode: .leftArrow, isDown: false),
                RDPKeyEvent(scancode: .lCtrl, isDown: false),
                RDPKeyEvent(scancode: .lAlt, isDown: true)
            ])
        )

        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_Delete), modifiers: [.option], shortcutMappingEnabled: true),
            .handled([
                RDPKeyEvent(scancode: .lAlt, isDown: false),
                RDPKeyEvent(scancode: .lCtrl, isDown: true),
                RDPKeyEvent(scancode: .backspace, isDown: true),
                RDPKeyEvent(scancode: .backspace, isDown: false),
                RDPKeyEvent(scancode: .lCtrl, isDown: false),
                RDPKeyEvent(scancode: .lAlt, isDown: true)
            ])
        )
    }

    func testKeyUpReleasesPressedKeyEvenIfCommandIsHeld() {
        let translator = ShortcutTranslator()
        let down = translator.handleKeyDown(
            keyCode: UInt16(kVK_ANSI_W),
            modifiers: [],
            shortcutMappingEnabled: true
        )
        XCTAssertEqual(down, .handled([RDPKeyEvent(scancode: RDPScancode(code: 0x11), isDown: true)]))

        // User presses Cmd while still holding W, then releases W
        let up = translator.handleKeyUp(keyCode: UInt16(kVK_ANSI_W), modifiers: [.command])
        XCTAssertEqual(up, .handled([RDPKeyEvent(scancode: RDPScancode(code: 0x11), isDown: false)]))
        XCTAssertTrue(translator.pressedScancodes.isEmpty)
    }

    func testExternalShiftReleaseDuringCommandFlagsChangedIsReconciled() {
        let translator = ShortcutTranslator()
        _ = translator.handleFlagsChanged(keyCode: UInt16(kVK_Shift), modifiers: [.shift])
        XCTAssertTrue(translator.pressedScancodes.contains(.lShift))

        let events = translator.handleFlagsChanged(keyCode: UInt16(kVK_Command), modifiers: [.command])
        XCTAssertEqual(events, [RDPKeyEvent(scancode: .lShift, isDown: false)])
        XCTAssertFalse(translator.pressedScancodes.contains(.lShift))
    }

    func testStaleHeldShiftIsReleasedOnKeyDownWhenModifiersEmpty() {
        let translator = ShortcutTranslator()
        _ = translator.handleFlagsChanged(keyCode: UInt16(kVK_Shift), modifiers: [.shift])
        XCTAssertTrue(translator.pressedScancodes.contains(.lShift))

        let action = translator.handleKeyDown(
            keyCode: UInt16(kVK_ANSI_A),
            modifiers: [],
            shortcutMappingEnabled: true
        )
        XCTAssertEqual(action, .handled([
            RDPKeyEvent(scancode: .lShift, isDown: false),
            RDPKeyEvent(scancode: RDPScancode(code: 0x1E), isDown: true)
        ]))
        XCTAssertFalse(translator.pressedScancodes.contains(.lShift))
    }

    func testFnFFullscreenShortcutPassesToMacOSWithoutAffectingNavigationKeys() {
        let translator = ShortcutTranslator()
        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_F), modifiers: [.function], shortcutMappingEnabled: true),
            .passToMacOS
        )
        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_F), modifiers: [.control, .command], shortcutMappingEnabled: false),
            .passToMacOS
        )
        // Navigation keys always carry `.function` on macOS and must still reach Windows
        XCTAssertEqual(
            translator.handleKeyDown(keyCode: UInt16(kVK_UpArrow), modifiers: [.function], shortcutMappingEnabled: true),
            .handled([RDPKeyEvent(scancode: .upArrow, isDown: true)])
        )
    }

    func testSyncCapsLockStatePreventsDroppingFirstCapsLockToggleOff() {
        let translator = ShortcutTranslator()
        translator.syncCapsLockState(true)

        let events = translator.handleFlagsChanged(keyCode: UInt16(kVK_CapsLock), modifiers: [])
        XCTAssertEqual(events, [
            RDPKeyEvent(scancode: .capsLock, isDown: true),
            RDPKeyEvent(scancode: .capsLock, isDown: false)
        ])
    }

    func testStaleHeldShiftIsReleasedBeforeMappedCommandShortcut() {
        let translator = ShortcutTranslator()
        _ = translator.handleFlagsChanged(keyCode: UInt16(kVK_Shift), modifiers: [.shift])
        XCTAssertTrue(translator.pressedScancodes.contains(.lShift))

        let action = translator.handleKeyDown(
            keyCode: UInt16(kVK_ANSI_C),
            modifiers: [.command],
            shortcutMappingEnabled: true
        )
        XCTAssertEqual(action, .handled([
            RDPKeyEvent(scancode: .lShift, isDown: false),
            RDPKeyEvent(scancode: .lCtrl, isDown: true),
            RDPKeyEvent(scancode: .keyC, isDown: true),
            RDPKeyEvent(scancode: .keyC, isDown: false),
            RDPKeyEvent(scancode: .lCtrl, isDown: false)
        ]))
        XCTAssertFalse(translator.pressedScancodes.contains(.lShift))
    }

    func testStaleHeldCtrlAndAltReconcileBeforeSynthesizingMappedCommandShortcuts() {
        let translator = ShortcutTranslator()
        // Stale Ctrl before Cmd+C must still synthesize Ctrl+C rather than leaking bare 'c'
        _ = translator.handleFlagsChanged(keyCode: UInt16(kVK_Control), modifiers: [.control])
        XCTAssertTrue(translator.pressedScancodes.contains(.lCtrl))

        let copyAction = translator.handleKeyDown(
            keyCode: UInt16(kVK_ANSI_C),
            modifiers: [.command],
            shortcutMappingEnabled: true
        )
        XCTAssertEqual(copyAction, .handled([
            RDPKeyEvent(scancode: .lCtrl, isDown: false),
            RDPKeyEvent(scancode: .lCtrl, isDown: true),
            RDPKeyEvent(scancode: .keyC, isDown: true),
            RDPKeyEvent(scancode: .keyC, isDown: false),
            RDPKeyEvent(scancode: .lCtrl, isDown: false)
        ]))
        XCTAssertFalse(translator.pressedScancodes.contains(.lCtrl))

        // Stale Alt before Cmd+[ must still synthesize Alt+Left rather than leaking bare LeftArrow
        _ = translator.handleFlagsChanged(keyCode: UInt16(kVK_Option), modifiers: [.option])
        XCTAssertTrue(translator.pressedScancodes.contains(.lAlt))

        let backAction = translator.handleKeyDown(
            keyCode: UInt16(kVK_ANSI_LeftBracket),
            modifiers: [.command],
            shortcutMappingEnabled: true
        )
        XCTAssertEqual(backAction, .handled([
            RDPKeyEvent(scancode: .lAlt, isDown: false),
            RDPKeyEvent(scancode: .lAlt, isDown: true),
            RDPKeyEvent(scancode: .leftArrow, isDown: true),
            RDPKeyEvent(scancode: .leftArrow, isDown: false),
            RDPKeyEvent(scancode: .lAlt, isDown: false)
        ]))
        XCTAssertFalse(translator.pressedScancodes.contains(.lAlt))
    }

    func testCommandDAndCommandRMapToWinCombosWhenMappingEnabled() {
        let translator = ShortcutTranslator()

        let showDesktop = translator.handleKeyDown(
            keyCode: UInt16(kVK_ANSI_D),
            modifiers: [.command],
            shortcutMappingEnabled: true
        )
        XCTAssertEqual(showDesktop, .handled([
            RDPKeyEvent(scancode: .lWin, isDown: true),
            RDPKeyEvent(scancode: .keyD, isDown: true),
            RDPKeyEvent(scancode: .keyD, isDown: false),
            RDPKeyEvent(scancode: .lWin, isDown: false)
        ]))
        XCTAssertTrue(translator.pressedScancodes.isEmpty)
        XCTAssertEqual(
            translator.handleKeyUp(keyCode: UInt16(kVK_ANSI_D), modifiers: [.command]),
            .ignored
        )

        let runDialog = translator.handleKeyDown(
            keyCode: UInt16(kVK_ANSI_R),
            modifiers: [.command],
            shortcutMappingEnabled: true
        )
        XCTAssertEqual(runDialog, .handled([
            RDPKeyEvent(scancode: .lWin, isDown: true),
            RDPKeyEvent(scancode: .keyR, isDown: true),
            RDPKeyEvent(scancode: .keyR, isDown: false),
            RDPKeyEvent(scancode: .lWin, isDown: false)
        ]))
        XCTAssertTrue(translator.pressedScancodes.isEmpty)
        XCTAssertEqual(
            translator.handleKeyUp(keyCode: UInt16(kVK_ANSI_R), modifiers: [.command]),
            .ignored
        )

        XCTAssertEqual(
            translator.handleKeyDown(
                keyCode: UInt16(kVK_ANSI_D),
                modifiers: [.command],
                shortcutMappingEnabled: false
            ),
            .ignored
        )
        XCTAssertEqual(
            translator.handleKeyDown(
                keyCode: UInt16(kVK_ANSI_R),
                modifiers: [.command],
                shortcutMappingEnabled: false
            ),
            .ignored
        )
    }

    func testModifiedCommandDAndRDoNotTriggerWinCombos() {
        for enabled in [true, false] {
            let translator = ShortcutTranslator()
            XCTAssertEqual(
                translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_D), modifiers: [.command, .shift], shortcutMappingEnabled: enabled),
                .ignored
            )
            XCTAssertEqual(
                translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_R), modifiers: [.command, .shift], shortcutMappingEnabled: enabled),
                .ignored
            )
            XCTAssertEqual(
                translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_D), modifiers: [.command, .control], shortcutMappingEnabled: enabled),
                .ignored
            )
            XCTAssertEqual(
                translator.handleKeyDown(keyCode: UInt16(kVK_ANSI_R), modifiers: [.command, .option], shortcutMappingEnabled: enabled),
                .ignored
            )
        }
    }

    func testStaleHeldModifierReconcilesBeforeWinDAndWinR() {
        let translator = ShortcutTranslator()
        _ = translator.handleFlagsChanged(keyCode: UInt16(kVK_Shift), modifiers: [.shift])
        XCTAssertTrue(translator.pressedScancodes.contains(.lShift))

        let action = translator.handleKeyDown(
            keyCode: UInt16(kVK_ANSI_D),
            modifiers: [.command],
            shortcutMappingEnabled: true
        )
        XCTAssertEqual(action, .handled([
            RDPKeyEvent(scancode: .lShift, isDown: false),
            RDPKeyEvent(scancode: .lWin, isDown: true),
            RDPKeyEvent(scancode: .keyD, isDown: true),
            RDPKeyEvent(scancode: .keyD, isDown: false),
            RDPKeyEvent(scancode: .lWin, isDown: false)
        ]))
        XCTAssertFalse(translator.pressedScancodes.contains(.lShift))
    }
}
