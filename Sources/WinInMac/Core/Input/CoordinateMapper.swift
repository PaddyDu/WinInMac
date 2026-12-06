import Foundation
import CoreGraphics

public enum CoordinateMapper {
    /// Computes the aspect-fit rectangle in view coordinates (points) where the remote desktop is drawn.
    public static func aspectFitRect(remoteSize: CGSize, viewSize: CGSize) -> CGRect {
        guard remoteSize.width > 0, remoteSize.height > 0,
              viewSize.width > 0, viewSize.height > 0 else {
            return .zero
        }

        let remoteAspect = remoteSize.width / remoteSize.height
        let viewAspect = viewSize.width / viewSize.height

        let drawnSize: CGSize
        if viewAspect > remoteAspect {
            let height = viewSize.height
            drawnSize = CGSize(width: height * remoteAspect, height: height)
        } else {
            let width = viewSize.width
            drawnSize = CGSize(width: width, height: width / remoteAspect)
        }

        let originX = (viewSize.width - drawnSize.width) / 2.0
        let originY = (viewSize.height - drawnSize.height) / 2.0
        return CGRect(origin: CGPoint(x: originX, y: originY), size: drawnSize)
    }

    /// Maps an NSView point (AppKit bottom-left origin when isFlipped == false) to remote desktop pixel coordinates (top-left origin).
    public static func mapPoint(
        viewPoint: CGPoint,
        viewSize: CGSize,
        remoteSize: CGSize,
        isFlipped: Bool = false
    ) -> (x: Int, y: Int)? {
        let contentRect = aspectFitRect(remoteSize: remoteSize, viewSize: viewSize)
        guard contentRect.width > 0, contentRect.height > 0 else { return nil }

        // Normalize viewPoint into top-left origin coordinate space matching visual screen layout
        let topLeftY = isFlipped ? viewPoint.y : (viewSize.height - viewPoint.y)
        let topLeftRectOriginY = viewSize.height - contentRect.maxY

        let localX = viewPoint.x - contentRect.minX
        let localY = topLeftY - topLeftRectOriginY

        let clampedX = min(max(localX / contentRect.width, 0.0), 1.0)
        let clampedY = min(max(localY / contentRect.height, 0.0), 1.0)

        let maxRemoteX = max(0, Int(remoteSize.width) - 1)
        let maxRemoteY = max(0, Int(remoteSize.height) - 1)

        let remoteX = min(max(Int((clampedX * remoteSize.width).rounded(.toNearestOrAwayFromZero)), 0), maxRemoteX)
        let remoteY = min(max(Int((clampedY * remoteSize.height).rounded(.toNearestOrAwayFromZero)), 0), maxRemoteY)
        return (remoteX, remoteY)
    }

    /// Computes the effective Windows DesktopScaleFactor (100 or 200) for the given macOS backing scale.
    public static func effectiveDesktopScaleFactor(
        backingScaleFactor: CGFloat,
        retinaEnabled: Bool
    ) -> Int {
        (retinaEnabled && backingScaleFactor >= 2.0) ? 200 : 100
    }

    /// Clamps and rounds requested desktop dimensions to valid even RDP bounds [200, 8192].
    public static func normalizeRemoteDimensions(
        logicalSize: CGSize,
        backingScaleFactor: CGFloat,
        retinaEnabled: Bool
    ) -> (width: Int, height: Int, desktopScaleFactor: Int) {
        let scaleFactor = effectiveDesktopScaleFactor(
            backingScaleFactor: backingScaleFactor,
            retinaEnabled: retinaEnabled
        )
        let effectiveScale: CGFloat = (scaleFactor >= 200) ? 2.0 : 1.0
        let rawWidth = Int((logicalSize.width * effectiveScale).rounded())
        let rawHeight = Int((logicalSize.height * effectiveScale).rounded())

        let clampedWidth = min(max(rawWidth, 200), 8192) & ~1
        let clampedHeight = min(max(rawHeight, 200), 8192) & ~1

        return (max(200, clampedWidth), max(200, clampedHeight), scaleFactor)
    }
}
