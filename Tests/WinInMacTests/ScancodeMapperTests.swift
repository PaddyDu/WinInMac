import XCTest
import Carbon.HIToolbox
@testable import WinInMac

final class ScancodeMapperTests: XCTestCase {
    func testMapsCommonLettersAndControlKeys() {
        XCTAssertEqual(ScancodeMapper.scancode(forMacKeyCode: UInt16(kVK_ANSI_C)), RDPScancode(code: 0x2E))
        XCTAssertEqual(ScancodeMapper.scancode(forMacKeyCode: UInt16(kVK_ANSI_V)), RDPScancode(code: 0x2F))
        XCTAssertEqual(ScancodeMapper.scancode(forMacKeyCode: UInt16(kVK_Return)), RDPScancode(code: 0x1C))
        XCTAssertEqual(ScancodeMapper.scancode(forMacKeyCode: UInt16(kVK_Tab)), .tab)
    }

    func testMapsExtendedNavigationKeys() {
        XCTAssertEqual(ScancodeMapper.scancode(forMacKeyCode: UInt16(kVK_LeftArrow)), RDPScancode(code: 0x4B, extended: true))
        XCTAssertEqual(ScancodeMapper.scancode(forMacKeyCode: UInt16(kVK_RightArrow)), RDPScancode(code: 0x4D, extended: true))
        XCTAssertEqual(ScancodeMapper.scancode(forMacKeyCode: UInt16(kVK_ForwardDelete)), .deleteForward)
    }

    func testUnknownKeyReturnsNil() {
        XCTAssertNil(ScancodeMapper.scancode(forMacKeyCode: 0xFF))
    }
}
