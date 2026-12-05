import AppKit
import CoreGraphics
import CryptoKit
import Foundation
import ImageIO

public enum ClipboardImageCodec {
    public static let maxImageByteLength = 32 * 1024 * 1024
    public static let maxPixelDimension = 8192

    public struct EncodedWindowsImage: Sendable {
        public let pngData: Data
        public let dibData: Data

        public init(pngData: Data, dibData: Data) {
            self.pngData = pngData
            self.dibData = dibData
        }
    }

    public static func sha256Digest(_ data: Data) -> Data {
        Data(SHA256.hash(data: data))
    }

    /// Decodes an incoming Windows clipboard image (`PNG` or `CF_DIB` / `CF_DIBV5`) into validated lossless PNG data.
    public static func decodeFromWindows(_ data: Data, isPng: Bool) -> Data? {
        guard !data.isEmpty, data.count <= maxImageByteLength else { return nil }

        let imageData: Data
        if isPng {
            imageData = data
        } else {
            guard let bmp = wrapDIBAsBMP(data) else { return nil }
            imageData = bmp
        }

        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              hasAcceptableDimensions(source),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
              cgImage.width > 0, cgImage.height > 0,
              cgImage.width <= maxPixelDimension,
              cgImage.height <= maxPixelDimension,
              isWithinDecodedByteLimit(width: cgImage.width, height: cgImage.height) else {
            return nil
        }

        if isPng {
            return data
        }

        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let png = rep.representation(using: .png, properties: [:]),
              png.count <= maxImageByteLength else {
            return nil
        }
        return png
    }

    /// Prepends a 14-byte BITMAPFILEHEADER onto a Windows `CF_DIB` / `CF_DIBV5` buffer so ImageIO can parse it.
    public static func wrapDIBAsBMP(_ dibData: Data) -> Data? {
        guard dibData.count >= 40, dibData.count <= maxImageByteLength else { return nil }

        let biSize = readUInt32LE(dibData, offset: 0)
        guard biSize >= 40, Int(biSize) <= dibData.count else { return nil }

        let biBitCount = readUInt16LE(dibData, offset: 14)
        let biCompression = readUInt32LE(dibData, offset: 16)
        let biClrUsed = readUInt32LE(dibData, offset: 32)

        let extraMasks: Int
        if biSize == 40 && biCompression == 3 {
            extraMasks = 12 // BI_BITFIELDS
        } else if biSize == 40 && biCompression == 6 {
            extraMasks = 16 // BI_ALPHABITFIELDS
        } else {
            extraMasks = 0
        }

        let paletteBytes: Int
        if biBitCount <= 8 {
            let maxEntries = 1 << Int(biBitCount)
            let entries = biClrUsed > 0 ? min(Int(biClrUsed), maxEntries) : maxEntries
            paletteBytes = entries * 4
        } else if biClrUsed > 0 {
            let capped = min(Int(biClrUsed), 4096)
            paletteBytes = capped * 4
        } else {
            paletteBytes = 0
        }

        let pixelOffset = 14 + Int(biSize) + extraMasks + paletteBytes
        let totalSize = 14 + dibData.count
        guard pixelOffset <= totalSize, totalSize <= Int(UInt32.max) else { return nil }

        var bmp = Data(capacity: totalSize)
        bmp.append(contentsOf: [0x42, 0x4D]) // "BM"
        appendUInt32LE(UInt32(totalSize), to: &bmp)
        appendUInt32LE(0, to: &bmp) // bfReserved1 + bfReserved2
        appendUInt32LE(UInt32(pixelOffset), to: &bmp)
        bmp.append(dibData)
        return bmp
    }

    /// Encodes a Mac pasteboard image (`PNG` / `TIFF` / etc.) into both Windows `PNG` and canonical bottom-up 32bpp `CF_DIB`.
    public static func encodeForWindows(imageData: Data) -> EncodedWindowsImage? {
        guard !imageData.isEmpty, imageData.count <= maxImageByteLength,
              let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              hasAcceptableDimensions(source),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0, width <= maxPixelDimension, height <= maxPixelDimension,
              isWithinDecodedByteLimit(width: width, height: height) else {
            return nil
        }

        let rep = NSBitmapImageRep(cgImage: cgImage)
        guard let pngData = rep.representation(using: .png, properties: [:]),
              pngData.count <= maxImageByteLength else {
            return nil
        }

        let bytesPerRow = width * 4
        let pixelByteCount = bytesPerRow * height

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(
            rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        )

        var topDownPixels = Data(count: pixelByteCount)
        let rendered = topDownPixels.withUnsafeMutableBytes { rawBuffer -> Bool in
            guard let basePtr = rawBuffer.baseAddress,
                  let ctx = CGContext(
                      data: basePtr,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo.rawValue
                  ) else {
                return false
            }
            // Composite transparent regions against white for opaque CF_DIB apps like MSPaint/Word.
            ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        var dibData = Data(capacity: 40 + pixelByteCount)
        appendUInt32LE(40, to: &dibData) // biSize
        appendUInt32LE(UInt32(bitPattern: Int32(width)), to: &dibData)
        appendUInt32LE(UInt32(bitPattern: Int32(height)), to: &dibData) // Positive => bottom-up
        appendUInt16LE(1, to: &dibData) // biPlanes
        appendUInt16LE(32, to: &dibData) // biBitCount
        appendUInt32LE(0, to: &dibData) // biCompression (BI_RGB)
        appendUInt32LE(UInt32(pixelByteCount), to: &dibData) // biSizeImage
        appendUInt32LE(2835, to: &dibData) // biXPelsPerMeter (~72 DPI)
        appendUInt32LE(2835, to: &dibData) // biYPelsPerMeter
        appendUInt32LE(0, to: &dibData) // biClrUsed
        appendUInt32LE(0, to: &dibData) // biClrImportant

        // Flip rows to canonical bottom-up order for Windows CF_DIB.
        topDownPixels.withUnsafeBytes { rawSrc in
            let srcBytes = rawSrc.bindMemory(to: UInt8.self).baseAddress!
            for dstRow in 0..<height {
                let srcRow = height - 1 - dstRow
                dibData.append(srcBytes.advanced(by: srcRow * bytesPerRow), count: bytesPerRow)
            }
        }

        return EncodedWindowsImage(pngData: pngData, dibData: dibData)
    }

    private static func hasAcceptableDimensions(_ source: CGImageSource) -> Bool {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else {
            return true
        }
        return isWithinDecodedByteLimit(width: width, height: height)
    }

    private static func isWithinDecodedByteLimit(width: Int, height: Int) -> Bool {
        guard width > 0, height > 0,
              width <= maxPixelDimension, height <= maxPixelDimension else {
            return false
        }
        let (pixels, mulOverflow) = width.multipliedReportingOverflow(by: height)
        guard !mulOverflow else { return false }
        let (pixelBytes, byteOverflow) = pixels.multipliedReportingOverflow(by: 4)
        guard !byteOverflow else { return false }
        let (totalBytes, addOverflow) = pixelBytes.addingReportingOverflow(40)
        return !addOverflow && totalBytes <= maxImageByteLength
    }

    private static func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        let base = data.startIndex + offset
        return UInt16(data[base]) | (UInt16(data[base + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        let base = data.startIndex + offset
        return UInt32(data[base])
            | (UInt32(data[base + 1]) << 8)
            | (UInt32(data[base + 2]) << 16)
            | (UInt32(data[base + 3]) << 24)
    }

    private static func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private static func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }
}
