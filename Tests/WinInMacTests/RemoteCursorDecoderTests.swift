import AppKit
import XCTest
@testable import WinInMac

final class RemoteCursorDecoderTests: XCTestCase {
    func testLogicalScaleMatchesHiDPICursorSizes() {
        XCTAssertEqual(RemoteCursorDecoder.logicalScale(pixelWidth: 32, pixelHeight: 32, desktopScaleFactor: 100), 1.0)
        XCTAssertEqual(RemoteCursorDecoder.logicalScale(pixelWidth: 32, pixelHeight: 32, desktopScaleFactor: 200), 1.0)
        XCTAssertEqual(RemoteCursorDecoder.logicalScale(pixelWidth: 48, pixelHeight: 48, desktopScaleFactor: 200), 2.0)
        XCTAssertEqual(RemoteCursorDecoder.logicalScale(pixelWidth: 64, pixelHeight: 64, desktopScaleFactor: 100), 2.0)
        XCTAssertEqual(RemoteCursorDecoder.logicalScale(pixelWidth: 64, pixelHeight: 64, desktopScaleFactor: 200), 2.0)
    }

    func testPremultiplyBGRAToRGBAAndMakeCursor() {
        // 2x2 BGRA buffer: opaque white, semi-transparent red, transparent, opaque blue
        let bgra: [UInt8] = [
            255, 255, 255, 255,
            0, 0, 255, 128,
            10, 20, 30, 0,
            255, 0, 0, 255
        ]
        let rgba = RemoteCursorDecoder.premultiplyBGRAToRGBA(
            bgraData: Data(bgra),
            width: 2,
            height: 2
        )
        XCTAssertNotNil(rgba)
        XCTAssertEqual(rgba?.count, 16)
        if let bytes = rgba {
            // Semi-transparent red at pixel 1: R=128, G=0, B=0, A=128
            XCTAssertEqual(bytes[4], 128)
            XCTAssertEqual(bytes[5], 0)
            XCTAssertEqual(bytes[6], 0)
            XCTAssertEqual(bytes[7], 128)
            // Transparent pixel 2 zeroed
            XCTAssertEqual(bytes[8], 0)
            XCTAssertEqual(bytes[9], 0)
            XCTAssertEqual(bytes[10], 0)
            XCTAssertEqual(bytes[11], 0)
        }

        // Valid 64x64 cursor at 200% DPI -> logical 32x32, clamped hotspot
        let cursor64 = Data(repeating: 0xFF, count: 64 * 64 * 4)
        let nsCursor = RemoteCursorDecoder.makeCursor(
            bgraData: cursor64,
            width: 64,
            height: 64,
            hotX: 10,
            hotY: 200,
            desktopScaleFactor: 200
        )
        XCTAssertNotNil(nsCursor)
        XCTAssertEqual(nsCursor?.image.size.width ?? 0, 32.0, accuracy: 0.01)
        XCTAssertEqual(nsCursor?.image.size.height ?? 0, 32.0, accuracy: 0.01)
        XCTAssertEqual(nsCursor?.hotSpot.x ?? -1, 5.0, accuracy: 0.01)
        XCTAssertEqual(nsCursor?.hotSpot.y ?? -1, 31.5, accuracy: 0.01)
    }

    func testRejectsInvalidOrUndersizedBuffers() {
        XCTAssertNil(RemoteCursorDecoder.makeCursor(bgraData: Data(), width: 32, height: 32, hotX: 0, hotY: 0, desktopScaleFactor: 100))
        XCTAssertNil(RemoteCursorDecoder.makeCursor(bgraData: Data(repeating: 0, count: 64), width: 0, height: 32, hotX: 0, hotY: 0, desktopScaleFactor: 100))
        XCTAssertNil(RemoteCursorDecoder.makeCursor(bgraData: Data(repeating: 0, count: 400 * 400 * 4), width: 400, height: 400, hotX: 0, hotY: 0, desktopScaleFactor: 100))
    }
}
