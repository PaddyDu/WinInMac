import AppKit
import CoreGraphics
import Foundation

public struct EncodedPNGSnapshot: Sendable {
    public let pngData: Data
    public let width: Int
    public let height: Int
    public let originalWidth: Int
    public let originalHeight: Int

    public init(pngData: Data, width: Int, height: Int, originalWidth: Int, originalHeight: Int) {
        self.pngData = pngData
        self.width = width
        self.height = height
        self.originalWidth = originalWidth
        self.originalHeight = originalHeight
    }
}

public enum FramebufferImageEncoder {
    public static func encodePNG(
        fromBGRXData data: Data,
        width: Int,
        height: Int,
        stride: Int,
        maxWidth: Int? = nil
    ) -> EncodedPNGSnapshot? {
        guard width > 0, height > 0, stride >= width * 4, data.count >= height * stride else {
            return nil
        }
        guard let provider = CGDataProvider(data: data as CFData) else {
            return nil
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )

        guard let sourceImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: stride,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            return nil
        }

        let targetImage: CGImage
        let outWidth: Int
        let outHeight: Int

        if let maxWidth, maxWidth > 0, maxWidth < width {
            outWidth = maxWidth
            outHeight = max(1, Int((Double(height) * Double(outWidth) / Double(width)).rounded()))
            guard let ctx = CGContext(
                data: nil,
                width: outWidth,
                height: outHeight,
                bitsPerComponent: 8,
                bytesPerRow: outWidth * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else {
                return nil
            }
            ctx.interpolationQuality = .high
            ctx.draw(sourceImage, in: CGRect(x: 0, y: 0, width: outWidth, height: outHeight))
            guard let scaled = ctx.makeImage() else {
                return nil
            }
            targetImage = scaled
        } else {
            outWidth = width
            outHeight = height
            targetImage = sourceImage
        }

        let rep = NSBitmapImageRep(cgImage: targetImage)
        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            return nil
        }
        return EncodedPNGSnapshot(
            pngData: pngData,
            width: outWidth,
            height: outHeight,
            originalWidth: width,
            originalHeight: height
        )
    }
}
