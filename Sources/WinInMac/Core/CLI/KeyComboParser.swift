import Foundation

public enum KeyComboParserError: Error, LocalizedError, Equatable {
    case emptyCombo
    case unknownKey(String)
    case duplicateModifier(String)
    case multipleMainKeys(String)

    public var errorDescription: String? {
        switch self {
        case .emptyCombo:
            return "按键组合不能为空。"
        case .unknownKey(let token):
            return "不支持的按键名：\(token)"
        case .duplicateModifier(let token):
            return "重复的修饰键：\(token)"
        case .multipleMainKeys(let token):
            return "一次只能指定一个主键，多余按键：\(token)"
        }
    }
}

public enum KeyComboParser {
    private static let modifierMap: [String: RDPScancode] = [
        "ctrl": .lCtrl,
        "control": .lCtrl,
        "lctrl": .lCtrl,
        "rctrl": .rCtrl,
        "shift": .lShift,
        "lshift": .lShift,
        "rshift": .rShift,
        "alt": .lAlt,
        "option": .lAlt,
        "lalt": .lAlt,
        "ralt": .rAlt,
        "win": .lWin,
        "windows": .lWin,
        "meta": .lWin,
        "super": .lWin,
        "cmd": .lWin,
        "lwin": .lWin,
        "rwin": .rWin
    ]

    private static let keyMap: [String: RDPScancode] = [
        // Letters
        "a": RDPScancode(code: 0x1E),
        "b": RDPScancode(code: 0x30),
        "c": RDPScancode(code: 0x2E),
        "d": RDPScancode(code: 0x20),
        "e": RDPScancode(code: 0x12),
        "f": RDPScancode(code: 0x21),
        "g": RDPScancode(code: 0x22),
        "h": RDPScancode(code: 0x23),
        "i": RDPScancode(code: 0x17),
        "j": RDPScancode(code: 0x24),
        "k": RDPScancode(code: 0x25),
        "l": RDPScancode(code: 0x26),
        "m": RDPScancode(code: 0x32),
        "n": RDPScancode(code: 0x31),
        "o": RDPScancode(code: 0x18),
        "p": RDPScancode(code: 0x19),
        "q": RDPScancode(code: 0x10),
        "r": RDPScancode(code: 0x13),
        "s": RDPScancode(code: 0x1F),
        "t": RDPScancode(code: 0x14),
        "u": RDPScancode(code: 0x16),
        "v": RDPScancode(code: 0x2F),
        "w": RDPScancode(code: 0x11),
        "x": RDPScancode(code: 0x2D),
        "y": RDPScancode(code: 0x15),
        "z": RDPScancode(code: 0x2C),

        // Digits
        "1": RDPScancode(code: 0x02),
        "2": RDPScancode(code: 0x03),
        "3": RDPScancode(code: 0x04),
        "4": RDPScancode(code: 0x05),
        "5": RDPScancode(code: 0x06),
        "6": RDPScancode(code: 0x07),
        "7": RDPScancode(code: 0x08),
        "8": RDPScancode(code: 0x09),
        "9": RDPScancode(code: 0x0A),
        "0": RDPScancode(code: 0x0B),

        // Punctuation & Whitespace
        "-": RDPScancode(code: 0x0C),
        "minus": RDPScancode(code: 0x0C),
        "=": RDPScancode(code: 0x0D),
        "equal": RDPScancode(code: 0x0D),
        "backspace": .backspace,
        "bs": .backspace,
        "tab": .tab,
        "[": RDPScancode(code: 0x1A),
        "]": RDPScancode(code: 0x1B),
        "enter": RDPScancode(code: 0x1C),
        "return": RDPScancode(code: 0x1C),
        ";": RDPScancode(code: 0x27),
        "'": RDPScancode(code: 0x28),
        "`": RDPScancode(code: 0x29),
        "grave": RDPScancode(code: 0x29),
        "\\": RDPScancode(code: 0x2B),
        ",": RDPScancode(code: 0x33),
        ".": RDPScancode(code: 0x34),
        "/": RDPScancode(code: 0x35),
        "space": RDPScancode(code: 0x39),
        "esc": RDPScancode(code: 0x01),
        "escape": RDPScancode(code: 0x01),
        "capslock": .capsLock,

        // Function Keys
        "f1": RDPScancode(code: 0x3B),
        "f2": RDPScancode(code: 0x3C),
        "f3": RDPScancode(code: 0x3D),
        "f4": .f4,
        "f5": RDPScancode(code: 0x3F),
        "f6": RDPScancode(code: 0x40),
        "f7": RDPScancode(code: 0x41),
        "f8": RDPScancode(code: 0x42),
        "f9": RDPScancode(code: 0x43),
        "f10": RDPScancode(code: 0x44),
        "f11": RDPScancode(code: 0x57),
        "f12": RDPScancode(code: 0x58),
        "printscreen": .printScreen,
        "prtsc": .printScreen,

        // Navigation & Editing (Extended)
        "up": .upArrow,
        "down": .downArrow,
        "left": .leftArrow,
        "right": .rightArrow,
        "home": .home,
        "end": .end,
        "pageup": RDPScancode(code: 0x49, extended: true),
        "pgup": RDPScancode(code: 0x49, extended: true),
        "pagedown": RDPScancode(code: 0x51, extended: true),
        "pgdn": RDPScancode(code: 0x51, extended: true),
        "delete": .deleteForward,
        "del": .deleteForward,
        "insert": RDPScancode(code: 0x52, extended: true),
        "ins": RDPScancode(code: 0x52, extended: true)
    ]

    public static func parse(_ combo: String) throws -> [RDPKeyEvent] {
        let trimmed = combo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw KeyComboParserError.emptyCombo
        }

        let rawParts = trimmed.split(separator: "+", omittingEmptySubsequences: false)
        var modifiers: [RDPScancode] = []
        var mainKey: RDPScancode?

        for part in rawParts {
            let token = part.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !token.isEmpty else {
                throw KeyComboParserError.unknownKey(String(part))
            }

            if let mod = modifierMap[token] {
                if modifiers.contains(mod) {
                    throw KeyComboParserError.duplicateModifier(token)
                }
                modifiers.append(mod)
            } else if let key = keyMap[token] {
                if mainKey != nil {
                    throw KeyComboParserError.multipleMainKeys(token)
                }
                mainKey = key
            } else {
                throw KeyComboParserError.unknownKey(token)
            }
        }

        var events: [RDPKeyEvent] = []
        for mod in modifiers {
            events.append(RDPKeyEvent(scancode: mod, isDown: true))
        }
        if let mainKey {
            events.append(RDPKeyEvent(scancode: mainKey, isDown: true))
            events.append(RDPKeyEvent(scancode: mainKey, isDown: false))
        }
        for mod in modifiers.reversed() {
            events.append(RDPKeyEvent(scancode: mod, isDown: false))
        }
        return events
    }
}
