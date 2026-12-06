import XCTest
@testable import WinInMac

final class ClipboardTextCodecTests: XCTestCase {
    func testRoundTripChineseEnglishAndNewlines() {
        let original = "你好 Windows!\nLine 2\n第三行：测试 123"
        let encoded = ClipboardTextCodec.encodeForWindows(original)
        let decoded = ClipboardTextCodec.decodeFromWindows(encoded)
        XCTAssertEqual(decoded, original)
    }

    func testEncodeConvertsLFToCRLFAndNullTerminates() {
        let encoded = ClipboardTextCodec.encodeForWindows("a\nb")
        // UTF-16LE for "a\r\nb\0" = 5 code units = 10 bytes
        XCTAssertEqual(encoded.count, 10)
        XCTAssertEqual(Array(encoded.suffix(2)), [0x00, 0x00])
    }

    func testDecodeHandlesEmptyData() {
        XCTAssertEqual(ClipboardTextCodec.decodeFromWindows(Data()), "")
    }

    func testRejectsOversizedClipboardPayloads() {
        let oversizedText = String(repeating: "a", count: (ClipboardTextCodec.maxClipboardByteLength / 2) + 16)
        XCTAssertNil(ClipboardTextCodec.encodeForWindowsIfWithinLimit(oversizedText))

        let oversizedData = Data(count: ClipboardTextCodec.maxClipboardByteLength + 2)
        XCTAssertNil(ClipboardTextCodec.decodeFromWindows(oversizedData))
    }

    func testDecodeIgnoresTrailingInvalidSurrogateSlackAfterNUL() {
        // "Hi\0" followed by an unpaired UTF-16 high surrogate (0x00, 0xD8 -> 0xD800 LE)
        let payload = Data([0x48, 0x00, 0x69, 0x00, 0x00, 0x00, 0x00, 0xD8])
        XCTAssertEqual(ClipboardTextCodec.decodeFromWindows(payload), "Hi")
    }
}
