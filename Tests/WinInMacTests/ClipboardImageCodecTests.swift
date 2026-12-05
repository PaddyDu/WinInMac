import AppKit
import CoreGraphics
import ImageIO
import XCTest
@testable import WinInMac

final class ClipboardImageCodecTests: XCTestCase {
    func testEncodeAndDecodeDIBRoundTripPreservesTopLeftAndBottomRightPixels() throws {
        // 4x4 top-down RGBA image:
        // (0,0) top-left = pure Red (255, 0, 0, 255)
        // (3,3) bottom-right = pure Blue (0, 0, 255, 255)
        // remaining pixels = Green (0, 255, 0, 255)
        let width = 4
        let height = 4
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                if x == 0 && y == 0 {
                    rgba[idx] = 255; rgba[idx + 1] = 0; rgba[idx + 2] = 0; rgba[idx + 3] = 255
                } else if x == 3 && y == 3 {
                    rgba[idx] = 0; rgba[idx + 1] = 0; rgba[idx + 2] = 255; rgba[idx + 3] = 255
                } else {
                    rgba[idx] = 0; rgba[idx + 1] = 255; rgba[idx + 2] = 0; rgba[idx + 3] = 255
                }
            }
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let srcData = Data(rgba)
        let provider = try XCTUnwrap(CGDataProvider(data: srcData as CFData))
        let cgImage = try XCTUnwrap(
            CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        )
        let rep = NSBitmapImageRep(cgImage: cgImage)
        let inputPNG = try XCTUnwrap(rep.representation(using: .png, properties: [:]))

        let encoded = try XCTUnwrap(ClipboardImageCodec.encodeForWindows(imageData: inputPNG))
        // Canonical 40-byte BITMAPINFOHEADER + 4*4*4 = 104 bytes
        XCTAssertEqual(encoded.dibData.count, 40 + 64)
        XCTAssertEqual(readUInt32LE(encoded.dibData, offset: 0), 40)
        XCTAssertEqual(Int32(bitPattern: readUInt32LE(encoded.dibData, offset: 4)), 4)
        XCTAssertEqual(Int32(bitPattern: readUInt32LE(encoded.dibData, offset: 8)), 4)
        XCTAssertEqual(readUInt16LE(encoded.dibData, offset: 14), 32)

        // Decode Windows CF_DIB back to PNG and verify corners stayed unflipped and BGR->RGB accurate
        let roundTrippedPNG = try XCTUnwrap(ClipboardImageCodec.decodeFromWindows(encoded.dibData, isPng: false))
        let outSource = try XCTUnwrap(CGImageSourceCreateWithData(roundTrippedPNG as CFData, nil))
        let outImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(outSource, 0, nil))
        XCTAssertEqual(outImage.width, 4)
        XCTAssertEqual(outImage.height, 4)

        var outRGBA = [UInt8](repeating: 0, count: width * height * 4)
        outRGBA.withUnsafeMutableBytes { buf in
            let ctx = CGContext(
                data: buf.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            )
            ctx?.draw(outImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        }

        // Top-left (0, 0) in top-down buffer is offset 0 -> Red
        XCTAssertGreaterThan(outRGBA[0], 240)
        XCTAssertLessThan(outRGBA[1], 15)
        XCTAssertLessThan(outRGBA[2], 15)

        // Bottom-right (3, 3) is offset 60 -> Blue
        XCTAssertLessThan(outRGBA[60], 15)
        XCTAssertLessThan(outRGBA[61], 15)
        XCTAssertGreaterThan(outRGBA[62], 240)
    }

    func testDecodeValidPNGPassesThroughAndRejectsCorruptData() throws {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        var ctxPixels = [UInt8](repeating: 255, count: 16)
        let validPNG = try XCTUnwrap(ctxPixels.withUnsafeMutableBytes { buf -> Data? in
            guard let ctx = CGContext(
                data: buf.baseAddress,
                width: 2,
                height: 2,
                bitsPerComponent: 8,
                bytesPerRow: 8,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
            ), let img = ctx.makeImage() else {
                return nil
            }
            return NSBitmapImageRep(cgImage: img).representation(using: .png, properties: [:])
        })

        XCTAssertEqual(ClipboardImageCodec.decodeFromWindows(validPNG, isPng: true), validPNG)
        XCTAssertNil(ClipboardImageCodec.decodeFromWindows(Data(), isPng: true))
        XCTAssertNil(ClipboardImageCodec.decodeFromWindows(Data("not a png".utf8), isPng: true))
        XCTAssertNil(ClipboardImageCodec.decodeFromWindows(Data(count: ClipboardImageCodec.maxImageByteLength + 1), isPng: true))
    }

    func testWrapDIBAsBMPHandlesBitfieldsAndRejectsTruncatedHeaders() throws {
        XCTAssertNil(ClipboardImageCodec.wrapDIBAsBMP(Data(count: 39)))

        var invalidBiSize = Data(count: 48)
        writeUInt32LE(128, to: &invalidBiSize, offset: 0)
        XCTAssertNil(ClipboardImageCodec.wrapDIBAsBMP(invalidBiSize))

        // Valid 40-byte BITMAPINFOHEADER + 12-byte BI_BITFIELDS masks + 4 bytes of pixels
        var bitfieldsDIB = Data(count: 40 + 12 + 4)
        writeUInt32LE(40, to: &bitfieldsDIB, offset: 0)
        writeUInt32LE(1, to: &bitfieldsDIB, offset: 4)
        writeUInt32LE(1, to: &bitfieldsDIB, offset: 8)
        writeUInt16LE(1, to: &bitfieldsDIB, offset: 12)
        writeUInt16LE(32, to: &bitfieldsDIB, offset: 14)
        writeUInt32LE(3, to: &bitfieldsDIB, offset: 16) // BI_BITFIELDS

        let bmp = try XCTUnwrap(ClipboardImageCodec.wrapDIBAsBMP(bitfieldsDIB))
        XCTAssertEqual(bmp[0], 0x42) // 'B'
        XCTAssertEqual(bmp[1], 0x4D) // 'M'
        XCTAssertEqual(readUInt32LE(bmp, offset: 2), UInt32(14 + bitfieldsDIB.count))
        XCTAssertEqual(readUInt32LE(bmp, offset: 10), 14 + 40 + 12)

        let prefixed = Data(repeating: 0xAA, count: 10) + bitfieldsDIB
        let slice = prefixed.dropFirst(10)
        let bmpFromSlice = try XCTUnwrap(ClipboardImageCodec.wrapDIBAsBMP(slice))
        XCTAssertEqual(bmpFromSlice, bmp)
    }

    private func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private func writeUInt16LE(_ value: UInt16, to data: inout Data, offset: Int) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private func writeUInt32LE(_ value: UInt32, to data: inout Data, offset: Int) {
        data[offset] = UInt8(value & 0xFF)
        data[offset + 1] = UInt8((value >> 8) & 0xFF)
        data[offset + 2] = UInt8((value >> 16) & 0xFF)
        data[offset + 3] = UInt8((value >> 24) & 0xFF)
    }
}
