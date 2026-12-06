import CoreGraphics
import XCTest
@testable import WinInMac

final class RailCoordinateMapperTests: XCTestCase {
    func testMacScreenFrameMapsTopLeftAndBottomRightAccurately() {
        let desktopSize = CGSize(width: 2880, height: 1800)
        let visibleFrame = CGRect(x: 0, y: 40, width: 1440, height: 900)

        // Windows window at (200, 100) size 1000x600 in 2x Retina desktop pixels
        let remoteRect = CGRect(x: 200, y: 100, width: 1000, height: 600)
        let macFrame = RailCoordinateMapper.macScreenFrame(
            forRemoteRect: remoteRect,
            remoteDesktopSize: desktopSize,
            screenVisibleFrame: visibleFrame
        )

        // Expected scale = 0.5
        // x = 0 + 200 * 0.5 = 100
        // topY = 940 - 100 * 0.5 = 890
        // width = 500, height = 300 => bottomY = 890 - 300 = 590
        XCTAssertEqual(macFrame.minX, 100, accuracy: 0.01)
        XCTAssertEqual(macFrame.minY, 590, accuracy: 0.01)
        XCTAssertEqual(macFrame.width, 500, accuracy: 0.01)
        XCTAssertEqual(macFrame.height, 300, accuracy: 0.01)
    }

    func testRemotePointMapsAppKitLocalCoordinatesToWindowsDesktop() {
        let desktopSize = CGSize(width: 2880, height: 1800)
        let remoteWindowRect = CGRect(x: 200, y: 100, width: 1000, height: 600)
        let viewSize = CGSize(width: 500, height: 300)

        // Top-left of NSView (AppKit bottom-left origin: x=0, y=300) -> (200, 100)
        let topLeft = RailCoordinateMapper.remotePoint(
            fromLocalViewPoint: CGPoint(x: 0, y: 300),
            viewSize: viewSize,
            remoteWindowRect: remoteWindowRect,
            remoteDesktopSize: desktopSize
        )
        XCTAssertEqual(topLeft?.x, 200)
        XCTAssertEqual(topLeft?.y, 100)

        // Center (250, 150) -> (700, 400)
        let center = RailCoordinateMapper.remotePoint(
            fromLocalViewPoint: CGPoint(x: 250, y: 150),
            viewSize: viewSize,
            remoteWindowRect: remoteWindowRect,
            remoteDesktopSize: desktopSize
        )
        XCTAssertEqual(center?.x, 700)
        XCTAssertEqual(center?.y, 400)
    }

    func testMetalUVRectComputesNormalizedSubRectangle() {
        let desktopSize = CGSize(width: 2000, height: 1000)
        let remoteRect = CGRect(x: 500, y: 250, width: 1000, height: 500)

        let uv = RailCoordinateMapper.metalUVRect(forRemoteRect: remoteRect, remoteDesktopSize: desktopSize)
        XCTAssertEqual(uv.origin.x, 0.25, accuracy: 0.0001)
        XCTAssertEqual(uv.origin.y, 0.25, accuracy: 0.0001)
        XCTAssertEqual(uv.size.x, 0.50, accuracy: 0.0001)
        XCTAssertEqual(uv.size.y, 0.50, accuracy: 0.0001)
    }

    func testMaximizedDwmNegativeMarginClampsToDesktopAndScreen() {
        let desktopSize = CGSize(width: 2880, height: 1800)
        let visibleFrame = CGRect(x: 0, y: 40, width: 1440, height: 900)
        let maximizedDwmRect = CGRect(x: -8, y: -8, width: 2896, height: 1816)

        let clamped = RailCoordinateMapper.clampedRemoteRect(for: maximizedDwmRect, in: desktopSize)
        XCTAssertEqual(clamped, CGRect(x: 0, y: 0, width: 2880, height: 1800))

        let macFrame = RailCoordinateMapper.macScreenFrame(
            forRemoteRect: maximizedDwmRect,
            remoteDesktopSize: desktopSize,
            screenVisibleFrame: visibleFrame
        )
        XCTAssertEqual(macFrame.minX, visibleFrame.minX, accuracy: 0.01)
        XCTAssertEqual(macFrame.minY, visibleFrame.minY, accuracy: 0.01)
        XCTAssertEqual(macFrame.width, visibleFrame.width, accuracy: 0.01)
        XCTAssertEqual(macFrame.height, visibleFrame.height, accuracy: 0.01)

        let uv = RailCoordinateMapper.metalUVRect(forRemoteRect: maximizedDwmRect, remoteDesktopSize: desktopSize)
        XCTAssertEqual(uv.origin.x, 0.0, accuracy: 0.0001)
        XCTAssertEqual(uv.origin.y, 0.0, accuracy: 0.0001)
        XCTAssertEqual(uv.size.x, 1.0, accuracy: 0.0001)
        XCTAssertEqual(uv.size.y, 1.0, accuracy: 0.0001)

        // remotePoint must use the clamped rect so top-left maps to (0, 0) rather than negative DWM shadow
        let topLeft = RailCoordinateMapper.remotePoint(
            fromLocalViewPoint: CGPoint(x: 0, y: 900),
            viewSize: CGSize(width: 1440, height: 900),
            remoteWindowRect: maximizedDwmRect,
            remoteDesktopSize: desktopSize
        )
        XCTAssertEqual(topLeft?.x, 0)
        XCTAssertEqual(topLeft?.y, 0)

        let completelyOffscreen = RailCoordinateMapper.remotePoint(
            fromLocalViewPoint: CGPoint(x: 10, y: 10),
            viewSize: CGSize(width: 200, height: 100),
            remoteWindowRect: CGRect(x: -32000, y: -32000, width: 160, height: 28),
            remoteDesktopSize: desktopSize
        )
        XCTAssertNil(completelyOffscreen)
    }

    func testOutwardDragMapsBeyondWindowBoundsIntoDesktop() {
        let desktopSize = CGSize(width: 2880, height: 1800)
        let remoteWindowRect = CGRect(x: 200, y: 100, width: 1000, height: 600)
        let viewSize = CGSize(width: 500, height: 300)

        // Drag 50pt right of the window's right edge -> +100 remote px -> x = 1300
        let rightOutward = RailCoordinateMapper.remotePoint(
            fromLocalViewPoint: CGPoint(x: 550, y: 150),
            viewSize: viewSize,
            remoteWindowRect: remoteWindowRect,
            remoteDesktopSize: desktopSize
        )
        XCTAssertEqual(rightOutward?.x, 1300)
        XCTAssertEqual(rightOutward?.y, 400)

        // Drag 50pt left of the window's left edge -> -100 remote px -> x = 100
        let leftOutward = RailCoordinateMapper.remotePoint(
            fromLocalViewPoint: CGPoint(x: -50, y: 150),
            viewSize: viewSize,
            remoteWindowRect: remoteWindowRect,
            remoteDesktopSize: desktopSize
        )
        XCTAssertEqual(leftOutward?.x, 100)

        // Far outside desktop clamps cleanly to desktop boundaries [0, width-1]
        let clampedRight = RailCoordinateMapper.remotePoint(
            fromLocalViewPoint: CGPoint(x: 2000, y: 150),
            viewSize: viewSize,
            remoteWindowRect: remoteWindowRect,
            remoteDesktopSize: desktopSize
        )
        XCTAssertEqual(clampedRight?.x, 2879)
    }
}
