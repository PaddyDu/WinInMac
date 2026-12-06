import XCTest
@testable import WinInMac

final class CoordinateMapperTests: XCTestCase {
    func testDirectMappingWhenAspectMatches() {
        let pt = CoordinateMapper.mapPoint(
            viewPoint: CGPoint(x: 500, y: 250),
            viewSize: CGSize(width: 1000, height: 500),
            remoteSize: CGSize(width: 2000, height: 1000),
            isFlipped: false
        )
        XCTAssertEqual(pt?.x, 1000)
        XCTAssertEqual(pt?.y, 500)
    }

    func testAspectFitLetterboxedMapping() {
        // Remote is 16:9 (1600x900). View is 1600x1100 -> vertical padding 100px top and 100px bottom.
        let rect = CoordinateMapper.aspectFitRect(
            remoteSize: CGSize(width: 1600, height: 900),
            viewSize: CGSize(width: 1600, height: 1100)
        )
        XCTAssertEqual(rect.origin.x, 0, accuracy: 0.1)
        XCTAssertEqual(rect.origin.y, 100, accuracy: 0.1)
        XCTAssertEqual(rect.width, 1600, accuracy: 0.1)
        XCTAssertEqual(rect.height, 900, accuracy: 0.1)

        // Click near top of drawn remote area (AppKit y = 1000 is 100px down from top)
        let topPoint = CoordinateMapper.mapPoint(
            viewPoint: CGPoint(x: 800, y: 1000),
            viewSize: CGSize(width: 1600, height: 1100),
            remoteSize: CGSize(width: 1600, height: 900),
            isFlipped: false
        )
        XCTAssertEqual(topPoint?.x, 800)
        XCTAssertEqual(topPoint?.y, 0)
    }

    func testNormalizeRemoteDimensionsClampsAndEvens() {
        let retina = CoordinateMapper.normalizeRemoteDimensions(
            logicalSize: CGSize(width: 1201, height: 801),
            backingScaleFactor: 2.0,
            retinaEnabled: true
        )
        XCTAssertEqual(retina.width, 2402)
        XCTAssertEqual(retina.height, 1602)
        XCTAssertEqual(retina.desktopScaleFactor, 200)

        let nonRetina = CoordinateMapper.normalizeRemoteDimensions(
            logicalSize: CGSize(width: 1201, height: 801),
            backingScaleFactor: 2.0,
            retinaEnabled: false
        )
        XCTAssertEqual(nonRetina.width, 1200)
        XCTAssertEqual(nonRetina.height, 800)
        XCTAssertEqual(nonRetina.desktopScaleFactor, 100)
    }

    func testEffectiveDesktopScaleFactorMatchesDisplayBackingScale() {
        XCTAssertEqual(
            CoordinateMapper.effectiveDesktopScaleFactor(backingScaleFactor: 2.0, retinaEnabled: true),
            200
        )
        XCTAssertEqual(
            CoordinateMapper.effectiveDesktopScaleFactor(backingScaleFactor: 1.0, retinaEnabled: true),
            100
        )
        XCTAssertEqual(
            CoordinateMapper.effectiveDesktopScaleFactor(backingScaleFactor: 2.0, retinaEnabled: false),
            100
        )
        XCTAssertEqual(
            CoordinateMapper.effectiveDesktopScaleFactor(backingScaleFactor: 1.5, retinaEnabled: true),
            100
        )
    }
}
