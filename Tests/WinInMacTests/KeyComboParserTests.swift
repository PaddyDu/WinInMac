import XCTest
@testable import WinInMac

final class KeyComboParserTests: XCTestCase {
    func testSingleKeyAndModifierOrder() throws {
        let enterEvents = try KeyComboParser.parse("enter")
        XCTAssertEqual(enterEvents, [
            RDPKeyEvent(scancode: RDPScancode(code: 0x1C), isDown: true),
            RDPKeyEvent(scancode: RDPScancode(code: 0x1C), isDown: false)
        ])

        let combo = try KeyComboParser.parse("Ctrl+Shift+Esc")
        XCTAssertEqual(combo, [
            RDPKeyEvent(scancode: .lCtrl, isDown: true),
            RDPKeyEvent(scancode: .lShift, isDown: true),
            RDPKeyEvent(scancode: RDPScancode(code: 0x01), isDown: true),
            RDPKeyEvent(scancode: RDPScancode(code: 0x01), isDown: false),
            RDPKeyEvent(scancode: .lShift, isDown: false),
            RDPKeyEvent(scancode: .lCtrl, isDown: false)
        ])
    }

    func testWinRAndAltF4() throws {
        let winR = try KeyComboParser.parse("win+r")
        XCTAssertEqual(winR, [
            RDPKeyEvent(scancode: .lWin, isDown: true),
            RDPKeyEvent(scancode: .keyR, isDown: true),
            RDPKeyEvent(scancode: .keyR, isDown: false),
            RDPKeyEvent(scancode: .lWin, isDown: false)
        ])

        let altF4 = try KeyComboParser.parse("alt+f4")
        XCTAssertEqual(altF4, [
            RDPKeyEvent(scancode: .lAlt, isDown: true),
            RDPKeyEvent(scancode: .f4, isDown: true),
            RDPKeyEvent(scancode: .f4, isDown: false),
            RDPKeyEvent(scancode: .lAlt, isDown: false)
        ])
    }

    func testInvalidCombosThrow() {
        XCTAssertThrowsError(try KeyComboParser.parse("")) { error in
            XCTAssertEqual(error as? KeyComboParserError, .emptyCombo)
        }
        XCTAssertThrowsError(try KeyComboParser.parse("ctrl+unknownkey")) { error in
            XCTAssertEqual(error as? KeyComboParserError, .unknownKey("unknownkey"))
        }
        XCTAssertThrowsError(try KeyComboParser.parse("ctrl+a+b")) { error in
            XCTAssertEqual(error as? KeyComboParserError, .multipleMainKeys("b"))
        }
    }
}
