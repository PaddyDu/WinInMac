import CoreGraphics
import Foundation

public enum RailCoordinateMapper {
    /// Clamps a remote window rect (which on Windows 10/11 can have slight negative DWM drop-shadow margins)
    /// to the active remote desktop bounds.
    public static func clampedRemoteRect(
        for remoteRect: CGRect,
        in remoteDesktopSize: CGSize
    ) -> CGRect {
        guard remoteRect.width > 0,
              remoteRect.height > 0,
              remoteDesktopSize.width > 0,
              remoteDesktopSize.height > 0 else {
            return .zero
        }
        let desktopBounds = CGRect(origin: .zero, size: remoteDesktopSize)
        let clipped = remoteRect.intersection(desktopBounds)
        guard !clipped.isNull, clipped.width > 0, clipped.height > 0 else {
            return .zero
        }
        return clipped
    }

    /// Maps a Windows remote desktop window rect (top-left origin, in remote desktop pixels)
    /// into macOS global screen coordinates (bottom-left origin, points) aligned to `screenVisibleFrame`.
    public static func macScreenFrame(
        forRemoteRect remoteRect: CGRect,
        remoteDesktopSize: CGSize,
        screenVisibleFrame: CGRect
    ) -> CGRect {
        let clamped = clampedRemoteRect(for: remoteRect, in: remoteDesktopSize)
        guard clamped.width > 0,
              clamped.height > 0,
              screenVisibleFrame.width > 0,
              screenVisibleFrame.height > 0 else {
            return .zero
        }

        let scaleX = screenVisibleFrame.width / remoteDesktopSize.width
        let scaleY = screenVisibleFrame.height / remoteDesktopSize.height

        let macW = max(1.0, clamped.width * scaleX)
        let macH = max(1.0, clamped.height * scaleY)
        let macX = screenVisibleFrame.minX + clamped.minX * scaleX
        let macTopY = screenVisibleFrame.maxY - clamped.minY * scaleY
        let macBottomY = macTopY - macH

        return CGRect(x: macX, y: macBottomY, width: macW, height: macH)
    }

    /// Maps an NSView local mouse point inside an individual RAIL NSWindow back to
    /// Windows remote desktop coordinates (top-left origin, integer pixels).
    public static func remotePoint(
        fromLocalViewPoint localPoint: CGPoint,
        viewSize: CGSize,
        remoteWindowRect: CGRect,
        remoteDesktopSize: CGSize,
        isFlipped: Bool = false
    ) -> (x: Int, y: Int)? {
        let clamped = clampedRemoteRect(for: remoteWindowRect, in: remoteDesktopSize)
        guard localPoint.x.isFinite,
              localPoint.y.isFinite,
              viewSize.width > 0,
              viewSize.height > 0,
              clamped.width > 0,
              clamped.height > 0,
              remoteDesktopSize.width > 0,
              remoteDesktopSize.height > 0 else {
            return nil
        }

        let normX = localPoint.x / viewSize.width
        let topDownY = isFlipped ? localPoint.y : (viewSize.height - localPoint.y)
        let normY = topDownY / viewSize.height

        let rawRemoteX = clamped.minX + normX * clamped.width
        let rawRemoteY = clamped.minY + normY * clamped.height

        let maxX = max(0, Int(remoteDesktopSize.width) - 1)
        let maxY = max(0, Int(remoteDesktopSize.height) - 1)

        let clampedX = min(max(Int(rawRemoteX.rounded(.toNearestOrAwayFromZero)), 0), maxX)
        let clampedY = min(max(Int(rawRemoteY.rounded(.toNearestOrAwayFromZero)), 0), maxY)
        return (clampedX, clampedY)
    }

    /// Computes normalized Metal UV sub-rectangle (top-left texture origin) for cropping a RAIL window
    /// out of the shared remote framebuffer texture.
    public static func metalUVRect(
        forRemoteRect remoteRect: CGRect,
        remoteDesktopSize: CGSize
    ) -> (origin: SIMD2<Float>, size: SIMD2<Float>) {
        let clamped = clampedRemoteRect(for: remoteRect, in: remoteDesktopSize)
        guard clamped.width > 0,
              clamped.height > 0 else {
            return (SIMD2<Float>(0, 0), SIMD2<Float>(1, 1))
        }

        let u0 = max(0.0, min(1.0, Float(clamped.minX / remoteDesktopSize.width)))
        let v0 = max(0.0, min(1.0, Float(clamped.minY / remoteDesktopSize.height)))
        let u1 = max(u0, min(1.0, Float(clamped.maxX / remoteDesktopSize.width)))
        let v1 = max(v0, min(1.0, Float(clamped.maxY / remoteDesktopSize.height)))

        return (SIMD2<Float>(u0, v0), SIMD2<Float>(u1 - u0, v1 - v0))
    }
}
