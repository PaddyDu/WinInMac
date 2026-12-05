import XCTest
@testable import WinInMac

final class ThumbnailStoreTests: XCTestCase {
    func testSaveLoadAndDeleteThumbnail() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-thumb-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = ThumbnailStore(directoryURL: dir)
        let id = UUID()
        let width = 32
        let height = 20
        let rowStride = width * 4
        var pixels = [UInt8](repeating: 0, count: height * rowStride)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = 200     // B
            pixels[i + 1] = 120 // G
            pixels[i + 2] = 40  // R
            pixels[i + 3] = 255 // X
        }

        let saved = pixels.withUnsafeBufferPointer { buf in
            store.saveThumbnail(
                fromBGRXPixels: buf.baseAddress!,
                width: width,
                height: height,
                stride: rowStride,
                for: id
            )
        }
        XCTAssertTrue(saved)
        XCTAssertNotNil(store.loadThumbnail(for: id))

        store.deleteThumbnail(for: id)
        XCTAssertNil(store.loadThumbnail(for: id))
    }
}
