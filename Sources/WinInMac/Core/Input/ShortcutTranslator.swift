import Foundation
import Carbon.HIToolbox
import AppKit

public struct RDPKeyEvent: Equatable, Sendable {
    public let scancode: RDPScancode
    public let isDown: Bool

    public init(scancode: RDPScancode, isDown: Bool) {
        self.scancode = scancode
        self.isDown = isDown
    }
}

public enum KeyAction: Equatable, Sendable {
    case passToMacOS
    case handled([RDPKeyEvent])
    case ignored
}

/// Pure, stateful translator from macOS key events to RDP scancodes.
/// Handles Mac-to-Windows shortcut ergonomics while preventing stuck modifiers and respecting macOS system shortcuts.
public final class ShortcutTranslator {
    public private(set) var pressedScancodes: Set<RDPScancode> = []
    private var activeModifierFlags: NSEvent.ModifierFlags = []

    public init() {}

    public func isSystemShortcut(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> Bool {
        let cmd = modifiers.contains(.command)
        let ctrl = modifiers.contains(.control)
        let opt = modifiers.contains(.option)

        // Fn+F (Globe+F) -> macOS native fullscreen toggle on Apple Silicon
        if modifiers.contains(.function) && !cmd && !ctrl && !opt && !modifiers.contains(.shift) && Int(keyCode) == kVK_ANSI_F {
            return true
        }

        guard cmd else { return false }

        // Control+Command+F -> macOS native fullscreen
        if ctrl && !opt && Int(keyCode) == kVK_ANSI_F {
            return true
        }

        // Command+Shift+N -> Launch Windows App menu shortcut
        if modifiers.contains(.shift) && !ctrl && !opt && Int(keyCode) == kVK_ANSI_N {
            return true
        }

        // Pure Command or Command+Shift or Command+Option system shortcuts
        switch Int(keyCode) {
        case kVK_Tab,
             kVK_ANSI_Q,
             kVK_ANSI_H,
             kVK_ANSI_M,
             kVK_Space,
             kVK_ANSI_W,
             kVK_ANSI_Comma,
             kVK_ANSI_Grave:
            return true
        default:
            return false
        }
    }

    public func handleKeyDown(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        shortcutMappingEnabled: Bool
    ) -> KeyAction {
        if isSystemShortcut(keyCode: keyCode, modifiers: modifiers) {
            return .passToMacOS
        }

        let cmd = modifiers.contains(.command)
        let ctrl = modifiers.contains(.control)
        let opt = modifiers.contains(.option)
        let shift = modifiers.contains(.shift)

        let releases = reconcileStaleModifiers(for: modifiers)

        if cmd {
            activeModifierFlags = modifiers
            if shortcutMappingEnabled && !ctrl && !opt {
                if let mapped = mappedCommandShortcut(keyCode: keyCode, shift: shift) {
                    return .handled(releases + mapped)
                }
            }
            // Swallow unmapped Command combinations so they don't leak raw letters to Windows
            return releases.isEmpty ? .ignored : .handled(releases)
        }

        if shortcutMappingEnabled && !ctrl && opt {
            if let mapped = mappedOptionShortcut(keyCode: keyCode, shift: shift) {
                activeModifierFlags = modifiers
                return .handled(releases + mapped)
            }
        }

        guard let scancode = ScancodeMapper.scancode(forMacKeyCode: keyCode) else {
            activeModifierFlags = modifiers
            return releases.isEmpty ? .ignored : .handled(releases)
        }

        var events = releases
        let downChecks: [(NSEvent.ModifierFlags, RDPScancode, RDPScancode)] = [
            (.shift, .lShift, .rShift),
            (.control, .lCtrl, .rCtrl),
            (.option, .lAlt, .rAlt)
        ]
        for (flag, leftScan, rightScan) in downChecks {
            if modifiers.contains(flag) &&
                !pressedScancodes.contains(leftScan) &&
                !pressedScancodes.contains(rightScan) {
                pressedScancodes.insert(leftScan)
                events.append(RDPKeyEvent(scancode: leftScan, isDown: true))
            }
        }
        activeModifierFlags = modifiers
        pressedScancodes.insert(scancode)
        events.append(RDPKeyEvent(scancode: scancode, isDown: true))
        return .handled(events)
    }

    private func reconcileStaleModifiers(for modifiers: NSEvent.ModifierFlags) -> [RDPKeyEvent] {
        var events: [RDPKeyEvent] = []
        let checks: [(NSEvent.ModifierFlags, RDPScancode, RDPScancode)] = [
            (.shift, .lShift, .rShift),
            (.control, .lCtrl, .rCtrl),
            (.option, .lAlt, .rAlt)
        ]
        for (flag, leftScan, rightScan) in checks where !modifiers.contains(flag) {
            if pressedScancodes.remove(leftScan) != nil {
                events.append(RDPKeyEvent(scancode: leftScan, isDown: false))
            }
            if pressedScancodes.remove(rightScan) != nil {
                events.append(RDPKeyEvent(scancode: rightScan, isDown: false))
            }
        }
        return events
    }

    public func handleKeyUp(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> KeyAction {
        if let scancode = ScancodeMapper.scancode(forMacKeyCode: keyCode),
           pressedScancodes.remove(scancode) != nil {
            return .handled([RDPKeyEvent(scancode: scancode, isDown: false)])
        }

        if isSystemShortcut(keyCode: keyCode, modifiers: modifiers) {
            return .passToMacOS
        }

        // If a Command shortcut was synthesized atomically on keyDown, nothing was left down.
        return .ignored
    }

    public func handleFlagsChanged(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> [RDPKeyEvent] {
        var events: [RDPKeyEvent] = []

        // Never map bare Command press/release to Windows Key (avoids Start menu popup during Cmd+Tab / Cmd+C),
        // but still reconcile other modifier flags below in case any were released externally.
        let checks: [(NSEvent.ModifierFlags, Int, Int?, RDPScancode, RDPScancode)] = [
            (.shift, kVK_Shift, kVK_RightShift, .lShift, .rShift),
            (.control, kVK_Control, kVK_RightControl, .lCtrl, .rCtrl),
            (.option, kVK_Option, kVK_RightOption, .lAlt, .rAlt)
        ]

        for (flag, leftCode, rightCode, leftScan, rightScan) in checks {
            let wasDown = activeModifierFlags.contains(flag)
            let isDown = modifiers.contains(flag)

            if Int(keyCode) == leftCode || Int(keyCode) == rightCode {
                let targetScan = (Int(keyCode) == rightCode) ? rightScan : leftScan
                let otherScan = (Int(keyCode) == rightCode) ? leftScan : rightScan
                if isDown {
                    if !pressedScancodes.contains(targetScan) {
                        pressedScancodes.insert(targetScan)
                        events.append(RDPKeyEvent(scancode: targetScan, isDown: true))
                    } else if pressedScancodes.contains(otherScan) {
                        // One side of a dual-held modifier was released while the opposite side stayed down.
                        pressedScancodes.remove(targetScan)
                        events.append(RDPKeyEvent(scancode: targetScan, isDown: false))
                    }
                } else {
                    if pressedScancodes.remove(leftScan) != nil {
                        events.append(RDPKeyEvent(scancode: leftScan, isDown: false))
                    }
                    if pressedScancodes.remove(rightScan) != nil {
                        events.append(RDPKeyEvent(scancode: rightScan, isDown: false))
                    }
                }
            } else if wasDown != isDown {
                // Flag changed externally (e.g., returning from focus change or coalesced with Command)
                if !isDown {
                    if pressedScancodes.remove(leftScan) != nil {
                        events.append(RDPKeyEvent(scancode: leftScan, isDown: false))
                    }
                    if pressedScancodes.remove(rightScan) != nil {
                        events.append(RDPKeyEvent(scancode: rightScan, isDown: false))
                    }
                } else if !pressedScancodes.contains(leftScan) && !pressedScancodes.contains(rightScan) {
                    pressedScancodes.insert(leftScan)
                    events.append(RDPKeyEvent(scancode: leftScan, isDown: true))
                }
            }
        }

        if Int(keyCode) == kVK_CapsLock {
            let isCaps = modifiers.contains(.capsLock)
            let wasCaps = activeModifierFlags.contains(.capsLock)
            if isCaps != wasCaps {
                events.append(RDPKeyEvent(scancode: .capsLock, isDown: true))
                events.append(RDPKeyEvent(scancode: .capsLock, isDown: false))
            }
        }

        activeModifierFlags = modifiers
        return events
    }

    /// Synchronizes tracked CapsLock state (e.g. on focus-in) so the next CapsLock toggle isn't missed.
    public func syncCapsLockState(_ isOn: Bool) {
        if isOn {
            activeModifierFlags.insert(.capsLock)
        } else {
            activeModifierFlags.remove(.capsLock)
        }
    }

    /// Generates key-up events for every tracked key plus all standard Windows modifier scancodes.
    public func releaseAllKeys() -> [RDPKeyEvent] {
        var events: [RDPKeyEvent] = []
        var emitted: Set<RDPScancode> = []

        for scancode in pressedScancodes {
            events.append(RDPKeyEvent(scancode: scancode, isDown: false))
            emitted.insert(scancode)
        }
        pressedScancodes.removeAll()
        activeModifierFlags = []

        for mod in RDPScancode.allStandardModifiers where !emitted.contains(mod) {
            events.append(RDPKeyEvent(scancode: mod, isDown: false))
        }
        return events
    }

    private func mappedCommandShortcut(keyCode: UInt16, shift: Bool) -> [RDPKeyEvent]? {
        // Cmd+Shift+Z -> Ctrl+Y (Redo)
        if shift && Int(keyCode) == kVK_ANSI_Z {
            return synthesizeCtrlCombo(target: .keyY, releaseShiftDuringCombo: true)
        }

        // Cmd+Line / Cmd+Doc navigation (preserving Shift for selection)
        switch Int(keyCode) {
        case kVK_LeftArrow:
            return synthesizeModifiedKey(target: .home, withCtrl: false, withShift: shift)
        case kVK_RightArrow:
            return synthesizeModifiedKey(target: .end, withCtrl: false, withShift: shift)
        case kVK_UpArrow:
            return synthesizeModifiedKey(target: .home, withCtrl: true, withShift: shift)
        case kVK_DownArrow:
            return synthesizeModifiedKey(target: .end, withCtrl: true, withShift: shift)
        default:
            break
        }

        // Cmd+Shift+<letter> -> Ctrl+Shift+<letter>
        if shift {
            let shiftedTarget: RDPScancode?
            switch Int(keyCode) {
            case kVK_ANSI_T: shiftedTarget = .keyT
            case kVK_ANSI_F: shiftedTarget = .keyF
            case kVK_ANSI_P: shiftedTarget = .keyP
            case kVK_ANSI_K: shiftedTarget = .keyK
            default: shiftedTarget = nil
            }
            if let shiftedTarget {
                return synthesizeModifiedKey(target: shiftedTarget, withCtrl: true, withShift: true)
            }
            return nil
        }

        // Cmd+Backspace -> delete to start of line (Shift+Home then Backspace)
        if Int(keyCode) == kVK_Delete {
            return synthesizeModifiedKey(target: .home, withCtrl: false, withShift: true) + [
                RDPKeyEvent(scancode: .backspace, isDown: true),
                RDPKeyEvent(scancode: .backspace, isDown: false)
            ]
        }

        // Cmd+[ / Cmd+] -> Alt+Left / Alt+Right (browser & Explorer history)
        if Int(keyCode) == kVK_ANSI_LeftBracket {
            return synthesizeAltCombo(target: .leftArrow)
        }
        if Int(keyCode) == kVK_ANSI_RightBracket {
            return synthesizeAltCombo(target: .rightArrow)
        }

        // Cmd+D / Cmd+R -> Win+D (Show Desktop) / Win+R (Run dialog)
        if Int(keyCode) == kVK_ANSI_D {
            return synthesizeWinCombo(target: .keyD)
        }
        if Int(keyCode) == kVK_ANSI_R {
            return synthesizeWinCombo(target: .keyR)
        }

        let target: RDPScancode?
        switch Int(keyCode) {
        case kVK_ANSI_C: target = .keyC
        case kVK_ANSI_V: target = .keyV
        case kVK_ANSI_X: target = .keyX
        case kVK_ANSI_A: target = .keyA
        case kVK_ANSI_Z: target = .keyZ
        case kVK_ANSI_S: target = .keyS
        case kVK_ANSI_F: target = .keyF
        case kVK_ANSI_P: target = .keyP
        case kVK_ANSI_T: target = .keyT
        case kVK_ANSI_N: target = .keyN
        case kVK_ANSI_L: target = .keyL
        case kVK_ANSI_K: target = .keyK
        case kVK_ANSI_O: target = .keyO
        case kVK_ANSI_B: target = .keyB
        case kVK_ANSI_I: target = .keyI
        case kVK_ANSI_U: target = .keyU
        case kVK_ANSI_Slash: target = .slash
        case kVK_ANSI_Equal: target = .equal
        case kVK_ANSI_Minus: target = .minus
        case kVK_ANSI_0: target = .digit0
        default: target = nil
        }

        guard let target else { return nil }
        return synthesizeCtrlCombo(target: target, releaseShiftDuringCombo: false)
    }

    private func mappedOptionShortcut(keyCode: UInt16, shift: Bool) -> [RDPKeyEvent]? {
        let target: RDPScancode?
        switch Int(keyCode) {
        case kVK_LeftArrow: target = .leftArrow
        case kVK_RightArrow: target = .rightArrow
        case kVK_Delete: target = .backspace
        case kVK_ForwardDelete: target = .deleteForward
        default: target = nil
        }
        guard let target else { return nil }

        let hadLAlt = pressedScancodes.contains(.lAlt)
        let hadRAlt = pressedScancodes.contains(.rAlt)
        var events: [RDPKeyEvent] = []
        if hadLAlt { events.append(RDPKeyEvent(scancode: .lAlt, isDown: false)) }
        if hadRAlt { events.append(RDPKeyEvent(scancode: .rAlt, isDown: false)) }

        events.append(contentsOf: synthesizeModifiedKey(target: target, withCtrl: true, withShift: shift))

        if hadLAlt { events.append(RDPKeyEvent(scancode: .lAlt, isDown: true)) }
        if hadRAlt { events.append(RDPKeyEvent(scancode: .rAlt, isDown: true)) }
        return events
    }

    private func synthesizeModifiedKey(target: RDPScancode, withCtrl: Bool, withShift: Bool) -> [RDPKeyEvent] {
        var events: [RDPKeyEvent] = []
        let ctrlAlreadyDown = pressedScancodes.contains(.lCtrl) || pressedScancodes.contains(.rCtrl)
        let shiftAlreadyDown = pressedScancodes.contains(.lShift) || pressedScancodes.contains(.rShift)

        if withCtrl && !ctrlAlreadyDown {
            events.append(RDPKeyEvent(scancode: .lCtrl, isDown: true))
        }
        if withShift && !shiftAlreadyDown {
            events.append(RDPKeyEvent(scancode: .lShift, isDown: true))
        }

        events.append(RDPKeyEvent(scancode: target, isDown: true))
        events.append(RDPKeyEvent(scancode: target, isDown: false))

        if withShift && !shiftAlreadyDown {
            events.append(RDPKeyEvent(scancode: .lShift, isDown: false))
        }
        if withCtrl && !ctrlAlreadyDown {
            events.append(RDPKeyEvent(scancode: .lCtrl, isDown: false))
        }
        return events
    }

    private func synthesizeAltCombo(target: RDPScancode) -> [RDPKeyEvent] {
        let altAlreadyDown = pressedScancodes.contains(.lAlt) || pressedScancodes.contains(.rAlt)
        var events: [RDPKeyEvent] = []
        if !altAlreadyDown {
            events.append(RDPKeyEvent(scancode: .lAlt, isDown: true))
        }
        events.append(RDPKeyEvent(scancode: target, isDown: true))
        events.append(RDPKeyEvent(scancode: target, isDown: false))
        if !altAlreadyDown {
            events.append(RDPKeyEvent(scancode: .lAlt, isDown: false))
        }
        return events
    }

    private func synthesizeWinCombo(target: RDPScancode) -> [RDPKeyEvent] {
        let winAlreadyDown = pressedScancodes.contains(.lWin) || pressedScancodes.contains(.rWin)
        var events: [RDPKeyEvent] = []
        if !winAlreadyDown {
            events.append(RDPKeyEvent(scancode: .lWin, isDown: true))
        }
        events.append(RDPKeyEvent(scancode: target, isDown: true))
        events.append(RDPKeyEvent(scancode: target, isDown: false))
        if !winAlreadyDown {
            events.append(RDPKeyEvent(scancode: .lWin, isDown: false))
        }
        return events
    }

    private func synthesizeCtrlCombo(target: RDPScancode, releaseShiftDuringCombo: Bool) -> [RDPKeyEvent] {
        var events: [RDPKeyEvent] = []
        let hadLShift = pressedScancodes.contains(.lShift)
        let hadRShift = pressedScancodes.contains(.rShift)

        if releaseShiftDuringCombo {
            if hadLShift { events.append(RDPKeyEvent(scancode: .lShift, isDown: false)) }
            if hadRShift { events.append(RDPKeyEvent(scancode: .rShift, isDown: false)) }
        }

        let ctrlAlreadyDown = pressedScancodes.contains(.lCtrl) || pressedScancodes.contains(.rCtrl)
        if !ctrlAlreadyDown {
            events.append(RDPKeyEvent(scancode: .lCtrl, isDown: true))
        }
        events.append(RDPKeyEvent(scancode: target, isDown: true))
        events.append(RDPKeyEvent(scancode: target, isDown: false))
        if !ctrlAlreadyDown {
            events.append(RDPKeyEvent(scancode: .lCtrl, isDown: false))
        }

        if releaseShiftDuringCombo {
            if hadLShift { events.append(RDPKeyEvent(scancode: .lShift, isDown: true)) }
            if hadRShift { events.append(RDPKeyEvent(scancode: .rShift, isDown: true)) }
        }

        return events
    }

    // MARK: - Explicit Windows Combos (from Menu)

    public static func ctrlAltDelSequence() -> [RDPKeyEvent] {
        [
            RDPKeyEvent(scancode: .lCtrl, isDown: true),
            RDPKeyEvent(scancode: .lAlt, isDown: true),
            RDPKeyEvent(scancode: .deleteForward, isDown: true),
            RDPKeyEvent(scancode: .deleteForward, isDown: false),
            RDPKeyEvent(scancode: .lAlt, isDown: false),
            RDPKeyEvent(scancode: .lCtrl, isDown: false)
        ]
    }

    public static func windowsKeySequence() -> [RDPKeyEvent] {
        [
            RDPKeyEvent(scancode: .lWin, isDown: true),
            RDPKeyEvent(scancode: .lWin, isDown: false)
        ]
    }

    public static func altTabSequence() -> [RDPKeyEvent] {
        [
            RDPKeyEvent(scancode: .lAlt, isDown: true),
            RDPKeyEvent(scancode: .tab, isDown: true),
            RDPKeyEvent(scancode: .tab, isDown: false),
            RDPKeyEvent(scancode: .lAlt, isDown: false)
        ]
    }

    public static func altF4Sequence() -> [RDPKeyEvent] {
        [
            RDPKeyEvent(scancode: .lAlt, isDown: true),
            RDPKeyEvent(scancode: .f4, isDown: true),
            RDPKeyEvent(scancode: .f4, isDown: false),
            RDPKeyEvent(scancode: .lAlt, isDown: false)
        ]
    }

    public static func printScreenSequence() -> [RDPKeyEvent] {
        [
            RDPKeyEvent(scancode: .printScreen, isDown: true),
            RDPKeyEvent(scancode: .printScreen, isDown: false)
        ]
    }
}
