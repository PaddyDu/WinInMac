import Foundation
import Carbon.HIToolbox

public struct RDPScancode: Hashable, Equatable, Sendable {
    public let code: UInt8
    public let extended: Bool

    public init(code: UInt8, extended: Bool = false) {
        self.code = code
        self.extended = extended
    }

    // Common scancodes (XT Set 1)
    public static let lShift = RDPScancode(code: 0x2A)
    public static let rShift = RDPScancode(code: 0x36)
    public static let lCtrl = RDPScancode(code: 0x1D)
    public static let rCtrl = RDPScancode(code: 0x1D, extended: true)
    public static let lAlt = RDPScancode(code: 0x38)
    public static let rAlt = RDPScancode(code: 0x38, extended: true)
    public static let lWin = RDPScancode(code: 0x5B, extended: true)
    public static let rWin = RDPScancode(code: 0x5C, extended: true)
    public static let capsLock = RDPScancode(code: 0x3A)

    public static let tab = RDPScancode(code: 0x0F)
    public static let backspace = RDPScancode(code: 0x0E)
    public static let deleteForward = RDPScancode(code: 0x53, extended: true)
    public static let home = RDPScancode(code: 0x47, extended: true)
    public static let end = RDPScancode(code: 0x4F, extended: true)
    public static let upArrow = RDPScancode(code: 0x48, extended: true)
    public static let downArrow = RDPScancode(code: 0x50, extended: true)
    public static let leftArrow = RDPScancode(code: 0x4B, extended: true)
    public static let rightArrow = RDPScancode(code: 0x4D, extended: true)
    public static let f4 = RDPScancode(code: 0x3E)
    public static let printScreen = RDPScancode(code: 0x37, extended: true)

    public static let keyA = RDPScancode(code: 0x1E)
    public static let keyB = RDPScancode(code: 0x30)
    public static let keyC = RDPScancode(code: 0x2E)
    public static let keyD = RDPScancode(code: 0x20)
    public static let keyF = RDPScancode(code: 0x21)
    public static let keyI = RDPScancode(code: 0x17)
    public static let keyK = RDPScancode(code: 0x25)
    public static let keyL = RDPScancode(code: 0x26)
    public static let keyN = RDPScancode(code: 0x31)
    public static let keyO = RDPScancode(code: 0x18)
    public static let keyP = RDPScancode(code: 0x19)
    public static let keyR = RDPScancode(code: 0x13)
    public static let keyS = RDPScancode(code: 0x1F)
    public static let keyT = RDPScancode(code: 0x14)
    public static let keyU = RDPScancode(code: 0x16)
    public static let keyV = RDPScancode(code: 0x2F)
    public static let keyX = RDPScancode(code: 0x2D)
    public static let keyY = RDPScancode(code: 0x15)
    public static let keyZ = RDPScancode(code: 0x2C)
    public static let digit0 = RDPScancode(code: 0x0B)
    public static let minus = RDPScancode(code: 0x0C)
    public static let equal = RDPScancode(code: 0x0D)
    public static let slash = RDPScancode(code: 0x35)

    public static let allStandardModifiers: [RDPScancode] = [
        .lShift, .rShift, .lCtrl, .rCtrl, .lAlt, .rAlt, .lWin, .rWin
    ]
}

public enum ScancodeMapper {
    private static let mapping: [Int: RDPScancode] = [
        // Letters (ANSI layout)
        kVK_ANSI_A: RDPScancode(code: 0x1E),
        kVK_ANSI_B: RDPScancode(code: 0x30),
        kVK_ANSI_C: RDPScancode(code: 0x2E),
        kVK_ANSI_D: RDPScancode(code: 0x20),
        kVK_ANSI_E: RDPScancode(code: 0x12),
        kVK_ANSI_F: RDPScancode(code: 0x21),
        kVK_ANSI_G: RDPScancode(code: 0x22),
        kVK_ANSI_H: RDPScancode(code: 0x23),
        kVK_ANSI_I: RDPScancode(code: 0x17),
        kVK_ANSI_J: RDPScancode(code: 0x24),
        kVK_ANSI_K: RDPScancode(code: 0x25),
        kVK_ANSI_L: RDPScancode(code: 0x26),
        kVK_ANSI_M: RDPScancode(code: 0x32),
        kVK_ANSI_N: RDPScancode(code: 0x31),
        kVK_ANSI_O: RDPScancode(code: 0x18),
        kVK_ANSI_P: RDPScancode(code: 0x19),
        kVK_ANSI_Q: RDPScancode(code: 0x10),
        kVK_ANSI_R: RDPScancode(code: 0x13),
        kVK_ANSI_S: RDPScancode(code: 0x1F),
        kVK_ANSI_T: RDPScancode(code: 0x14),
        kVK_ANSI_U: RDPScancode(code: 0x16),
        kVK_ANSI_V: RDPScancode(code: 0x2F),
        kVK_ANSI_W: RDPScancode(code: 0x11),
        kVK_ANSI_X: RDPScancode(code: 0x2D),
        kVK_ANSI_Y: RDPScancode(code: 0x15),
        kVK_ANSI_Z: RDPScancode(code: 0x2C),

        // Digits
        kVK_ANSI_1: RDPScancode(code: 0x02),
        kVK_ANSI_2: RDPScancode(code: 0x03),
        kVK_ANSI_3: RDPScancode(code: 0x04),
        kVK_ANSI_4: RDPScancode(code: 0x05),
        kVK_ANSI_5: RDPScancode(code: 0x06),
        kVK_ANSI_6: RDPScancode(code: 0x07),
        kVK_ANSI_7: RDPScancode(code: 0x08),
        kVK_ANSI_8: RDPScancode(code: 0x09),
        kVK_ANSI_9: RDPScancode(code: 0x0A),
        kVK_ANSI_0: RDPScancode(code: 0x0B),

        // Punctuation & Whitespace
        kVK_ANSI_Minus: RDPScancode(code: 0x0C),
        kVK_ANSI_Equal: RDPScancode(code: 0x0D),
        kVK_Delete: RDPScancode(code: 0x0E), // Backspace
        kVK_Tab: .tab,
        kVK_ANSI_LeftBracket: RDPScancode(code: 0x1A),
        kVK_ANSI_RightBracket: RDPScancode(code: 0x1B),
        kVK_Return: RDPScancode(code: 0x1C),
        kVK_ANSI_Semicolon: RDPScancode(code: 0x27),
        kVK_ANSI_Quote: RDPScancode(code: 0x28),
        kVK_ANSI_Grave: RDPScancode(code: 0x29),
        kVK_ANSI_Backslash: RDPScancode(code: 0x2B),
        kVK_ANSI_Comma: RDPScancode(code: 0x33),
        kVK_ANSI_Period: RDPScancode(code: 0x34),
        kVK_ANSI_Slash: RDPScancode(code: 0x35),
        kVK_Space: RDPScancode(code: 0x39),
        kVK_Escape: RDPScancode(code: 0x01),

        // Function Keys
        kVK_F1: RDPScancode(code: 0x3B),
        kVK_F2: RDPScancode(code: 0x3C),
        kVK_F3: RDPScancode(code: 0x3D),
        kVK_F4: .f4,
        kVK_F5: RDPScancode(code: 0x3F),
        kVK_F6: RDPScancode(code: 0x40),
        kVK_F7: RDPScancode(code: 0x41),
        kVK_F8: RDPScancode(code: 0x42),
        kVK_F9: RDPScancode(code: 0x43),
        kVK_F10: RDPScancode(code: 0x44),
        kVK_F11: RDPScancode(code: 0x57),
        kVK_F12: RDPScancode(code: 0x58),
        kVK_F13: .printScreen,

        // Navigation & Editing (Extended)
        kVK_UpArrow: RDPScancode(code: 0x48, extended: true),
        kVK_DownArrow: RDPScancode(code: 0x50, extended: true),
        kVK_LeftArrow: RDPScancode(code: 0x4B, extended: true),
        kVK_RightArrow: RDPScancode(code: 0x4D, extended: true),
        kVK_Home: RDPScancode(code: 0x47, extended: true),
        kVK_End: RDPScancode(code: 0x4F, extended: true),
        kVK_PageUp: RDPScancode(code: 0x49, extended: true),
        kVK_PageDown: RDPScancode(code: 0x51, extended: true),
        kVK_ForwardDelete: .deleteForward,
        kVK_Help: RDPScancode(code: 0x52, extended: true), // Insert on PC keyboards

        // Keypad
        kVK_ANSI_Keypad0: RDPScancode(code: 0x52),
        kVK_ANSI_Keypad1: RDPScancode(code: 0x4F),
        kVK_ANSI_Keypad2: RDPScancode(code: 0x50),
        kVK_ANSI_Keypad3: RDPScancode(code: 0x51),
        kVK_ANSI_Keypad4: RDPScancode(code: 0x4B),
        kVK_ANSI_Keypad5: RDPScancode(code: 0x4C),
        kVK_ANSI_Keypad6: RDPScancode(code: 0x4D),
        kVK_ANSI_Keypad7: RDPScancode(code: 0x47),
        kVK_ANSI_Keypad8: RDPScancode(code: 0x48),
        kVK_ANSI_Keypad9: RDPScancode(code: 0x49),
        kVK_ANSI_KeypadDecimal: RDPScancode(code: 0x53),
        kVK_ANSI_KeypadPlus: RDPScancode(code: 0x4E),
        kVK_ANSI_KeypadMinus: RDPScancode(code: 0x4A),
        kVK_ANSI_KeypadMultiply: RDPScancode(code: 0x37),
        kVK_ANSI_KeypadDivide: RDPScancode(code: 0x35, extended: true),
        kVK_ANSI_KeypadEnter: RDPScancode(code: 0x1C, extended: true),
        kVK_ANSI_KeypadClear: RDPScancode(code: 0x45),

        // Modifiers
        kVK_Shift: .lShift,
        kVK_RightShift: .rShift,
        kVK_Control: .lCtrl,
        kVK_RightControl: .rCtrl,
        kVK_Option: .lAlt,
        kVK_RightOption: .rAlt,
        kVK_CapsLock: .capsLock
    ]

    public static func scancode(forMacKeyCode keyCode: UInt16) -> RDPScancode? {
        mapping[Int(keyCode)]
    }
}
