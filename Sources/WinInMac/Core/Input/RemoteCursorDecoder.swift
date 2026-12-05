import AppKit
import CoreGraphics
import Foundation

public enum RemoteCursorState {
    case defaultArrow
    case hidden
    case custom(NSCursor)
}

public enum RemoteCursorDecoder {
    @MainActor
    public static let hiddenCursor: NSCursor = {
        let image = NSImage(size: NSSize(width: 1, height: 1))
        image.lockFocus()
        NSColor.clear.set()
        NSRect(x: 0, y: 0, width: 1, height: 1).fill()
        image.unlockFocus()
        return NSCursor(image: image, hotSpot: .zero)
    }()

    public static func logicalScale(
        pixelWidth: Int,
        pixelHeight: Int,
        desktopScaleFactor: Int
    ) -> CGFloat {
        let maxSide = max(pixelWidth, pixelHeight)
        if desktopScaleFactor >= 150 && maxSide >= 48 {
            return 2.0
        }
        if maxSide >= 64 {
            return 2.0
        }
        return 1.0
    }

    public static func premultiplyBGRAToRGBA(
        bgraData: Data,
        width: Int,
        height: Int
    ) -> Data? {
        guard width >= 1, height >= 1, width <= 384, height <= 384 else {
            return nil
        }
        let expectedBytes = width * height * 4
        guard bgraData.count >= expectedBytes else {
            return nil
        }

        var rgba = Data(count: expectedBytes)
        bgraData.withUnsafeBytes { srcRaw in
            rgba.withUnsafeMutableBytes { dstRaw in
                guard let src = srcRaw.bindMemory(to: UInt8.self).baseAddress,
                      let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return
                }
                for offset in stride(from: 0, to: expectedBytes, by: 4) {
                    let b = Int(src[offset])
                    let g = Int(src[offset + 1])
                    let r = Int(src[offset + 2])
                    let a = Int(src[offset + 3])
                    if a == 255 {
                        dst[offset] = UInt8(r)
                        dst[offset + 1] = UInt8(g)
                        dst[offset + 2] = UInt8(b)
                        dst[offset + 3] = 255
                    } else if a == 0 {
                        dst[offset] = 0
                        dst[offset + 1] = 0
                        dst[offset + 2] = 0
                        dst[offset + 3] = 0
                    } else {
                        dst[offset] = UInt8((r * a + 127) / 255)
                        dst[offset + 1] = UInt8((g * a + 127) / 255)
                        dst[offset + 2] = UInt8((b * a + 127) / 255)
                        dst[offset + 3] = UInt8(a)
                    }
                }
            }
        }
        return rgba
    }

    public static func makeCursor(
        bgraData: Data,
        width: Int,
        height: Int,
        hotX: Int,
        hotY: Int,
        desktopScaleFactor: Int
    ) -> NSCursor? {
        guard let rgba = premultiplyBGRAToRGBA(bgraData: bgraData, width: width, height: height),
              let provider = CGDataProvider(data: rgba as CFData) else {
            return nil
        }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
            .union(.byteOrder32Big)
        guard let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        ) else {
            return nil
        }

        let scale = logicalScale(
            pixelWidth: width,
            pixelHeight: height,
            desktopScaleFactor: desktopScaleFactor
        )
        let logicalSize = NSSize(
            width: max(1.0, CGFloat(width) / scale),
            height: max(1.0, CGFloat(height) / scale)
        )
        let clampedHotX = CGFloat(min(max(hotX, 0), width - 1)) / scale
        let clampedHotY = CGFloat(min(max(hotY, 0), height - 1)) / scale

        let image = NSImage(cgImage: cgImage, size: logicalSize)
        return NSCursor(image: image, hotSpot: NSPoint(x: clampedHotX, y: clampedHotY))
    }
}
