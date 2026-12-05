import CoreGraphics
import Foundation

public enum RailIconDecoder {
    public static func decodeIcon(_ payload: RailWindowIconPayload) -> CGImage? {
        let width = Int(payload.width)
        let height = Int(payload.height)
        guard width >= 1, width <= 512, height >= 1, height <= 512 else {
            return nil
        }

        let bpp = Int(payload.bpp)
        guard bpp == 32 || bpp == 24 || bpp == 16 || bpp == 8 || bpp == 4 || bpp == 1 else {
            return nil
        }

        let minColorStride = ((width * bpp + 15) / 16) * 2
        let inferredColorStride = payload.bitsColor.count / height
        let colorStride = inferredColorStride >= minColorStride ? inferredColorStride : minColorStride
        guard payload.bitsColor.count >= colorStride * height else {
            return nil
        }

        let minMaskStride = ((width + 15) / 16) * 2
        let maskStride: Int
        if payload.bitsMask.isEmpty {
            maskStride = 0
        } else {
            let inferredMaskStride = payload.bitsMask.count / height
            let candidate = inferredMaskStride >= minMaskStride ? inferredMaskStride : minMaskStride
            maskStride = payload.bitsMask.count >= candidate * height ? candidate : 0
        }

        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        var anyNonZeroAlphaIn32bpp = false

        if bpp == 32 {
            payload.bitsColor.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                for y in 0..<height {
                    let srcRow = base.advanced(by: (height - 1 - y) * colorStride)
                    for x in 0..<width {
                        if srcRow[x * 4 + 3] != 0 {
                            anyNonZeroAlphaIn32bpp = true
                            break
                        }
                    }
                    if anyNonZeroAlphaIn32bpp { break }
                }
            }
        }

        let maxColors = 1 << bpp
        let colorTableEntrySize = (bpp <= 8 && payload.colorTable.count == maxColors * 3) ? 3 : 4

        payload.bitsColor.withUnsafeBytes { colorRaw in
            payload.bitsMask.withUnsafeBytes { maskRaw in
                payload.colorTable.withUnsafeBytes { tableRaw in
                    guard let colorBase = colorRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                    let maskBase = maskStride > 0 ? maskRaw.bindMemory(to: UInt8.self).baseAddress : nil
                    let tableBase = tableRaw.bindMemory(to: UInt8.self).baseAddress
                    let tableCount = payload.colorTable.count

                    for y in 0..<height {
                        let srcRow = colorBase.advanced(by: (height - 1 - y) * colorStride)
                        let maskRow = maskBase?.advanced(by: (height - 1 - y) * maskStride)
                        let dstRowOffset = y * width * 4

                        for x in 0..<width {
                            let maskTransparent: Bool
                            if let maskRow {
                                let bit = (maskRow[x >> 3] >> (7 - (x & 7))) & 1
                                maskTransparent = (bit != 0)
                            } else {
                                maskTransparent = false
                            }

                            var r: UInt8 = 0
                            var g: UInt8 = 0
                            var b: UInt8 = 0
                            var a: UInt8 = maskTransparent ? 0 : 255

                            switch bpp {
                            case 32:
                                let p = x * 4
                                b = srcRow[p]
                                g = srcRow[p + 1]
                                r = srcRow[p + 2]
                                if anyNonZeroAlphaIn32bpp {
                                    a = srcRow[p + 3]
                                }
                            case 24:
                                let p = x * 3
                                b = srcRow[p]
                                g = srcRow[p + 1]
                                r = srcRow[p + 2]
                            case 16:
                                let lo = UInt16(srcRow[x * 2])
                                let hi = UInt16(srcRow[x * 2 + 1])
                                let val = lo | (hi << 8)
                                r = UInt8(((val >> 10) & 0x1F) * 255 / 31)
                                g = UInt8(((val >> 5) & 0x1F) * 255 / 31)
                                b = UInt8((val & 0x1F) * 255 / 31)
                            case 8:
                                (r, g, b) = lookupColor(index: Int(srcRow[x]), table: tableBase, tableCount: tableCount, entrySize: colorTableEntrySize)
                            case 4:
                                let byte = srcRow[x >> 1]
                                let idx = (x & 1) == 0 ? ((byte >> 4) & 0x0F) : (byte & 0x0F)
                                (r, g, b) = lookupColor(index: Int(idx), table: tableBase, tableCount: tableCount, entrySize: colorTableEntrySize)
                            case 1:
                                let idx = (srcRow[x >> 3] >> (7 - (x & 7))) & 1
                                (r, g, b) = lookupColor(index: Int(idx), table: tableBase, tableCount: tableCount, entrySize: colorTableEntrySize)
                            default:
                                break
                            }

                            let dst = dstRowOffset + x * 4
                            if a == 255 {
                                rgba[dst] = r
                                rgba[dst + 1] = g
                                rgba[dst + 2] = b
                                rgba[dst + 3] = 255
                            } else if a == 0 {
                                rgba[dst] = 0
                                rgba[dst + 1] = 0
                                rgba[dst + 2] = 0
                                rgba[dst + 3] = 0
                            } else {
                                rgba[dst] = UInt8((UInt16(r) * UInt16(a) + 127) / 255)
                                rgba[dst + 1] = UInt8((UInt16(g) * UInt16(a) + 127) / 255)
                                rgba[dst + 2] = UInt8((UInt16(b) * UInt16(a) + 127) / 255)
                                rgba[dst + 3] = a
                            }
                        }
                    }
                }
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        let data = Data(rgba)
        guard let provider = CGDataProvider(data: data as CFData) else {
            return nil
        }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func lookupColor(
        index: Int,
        table: UnsafePointer<UInt8>?,
        tableCount: Int,
        entrySize: Int
    ) -> (UInt8, UInt8, UInt8) {
        guard let table, index >= 0 else { return (0, 0, 0) }
        let offset = index * entrySize
        guard offset + entrySize <= tableCount else { return (0, 0, 0) }
        return (table[offset + 2], table[offset + 1], table[offset])
    }
}

public final class RailIconCache {
    public struct CacheKey: Hashable {
        public let cacheId: UInt32
        public let cacheEntry: UInt32
    }

    private var entries: [CacheKey: CGImage] = [:]

    public init() {}

    public func store(_ image: CGImage, cacheId: UInt32, cacheEntry: UInt32) {
        entries[CacheKey(cacheId: cacheId, cacheEntry: cacheEntry)] = image
    }

    public func lookup(cacheId: UInt32, cacheEntry: UInt32) -> CGImage? {
        entries[CacheKey(cacheId: cacheId, cacheEntry: cacheEntry)]
    }

    public func clear() {
        entries.removeAll()
    }
}
