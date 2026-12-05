import AppKit
import CoreGraphics
import Foundation

public final class ThumbnailStore: @unchecked Sendable {
    public static let shared = ThumbnailStore()

    private let directoryURL: URL
    private let lock = NSLock()

    public init(directoryURL: URL? = nil) {
        if let directoryURL {
            self.directoryURL = directoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            self.directoryURL = appSupport
                .appendingPathComponent("WinInMac", isDirectory: true)
                .appendingPathComponent("thumbnails", isDirectory: true)
        }
    }

    public func fileURL(for profileID: UUID) -> URL {
        directoryURL.appendingPathComponent("\(profileID.uuidString).jpg")
    }

    @discardableResult
    public func saveThumbnail(
        fromBGRXPixels pixels: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        stride: Int,
        for profileID: UUID
    ) -> Bool {
        guard width > 0, height > 0, stride >= width * 4 else { return false }
        let totalBytes = height * stride
        let data = Data(bytes: pixels, count: totalBytes)
        return saveThumbnail(fromBGRXData: data, width: width, height: height, stride: stride, for: profileID)
    }

    @discardableResult
    public func saveThumbnail(
        fromBGRXData data: Data,
        width: Int,
        height: Int,
        stride: Int,
        for profileID: UUID
    ) -> Bool {
        guard width > 0, height > 0, stride >= width * 4, data.count >= height * stride else { return false }
        guard let provider = CGDataProvider(data: data as CFData) else { return false }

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
        ) else { return false }

        let maxTargetWidth = 640
        let targetWidth = min(width, maxTargetWidth)
        let targetHeight = max(1, Int((Double(height) * Double(targetWidth) / Double(width)).rounded()))

        guard let ctx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: targetWidth * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else { return false }

        ctx.interpolationQuality = .high
        ctx.draw(sourceImage, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))

        guard let scaledImage = ctx.makeImage() else { return false }
        let rep = NSBitmapImageRep(cgImage: scaledImage)
        guard let jpegData = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.80]) else {
            return false
        }

        lock.lock()
        defer { lock.unlock() }
        do {
            try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            try jpegData.write(to: fileURL(for: profileID), options: .atomic)
            return true
        } catch {
            AppLogger.ui.error("Failed to save thumbnail: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    public func loadThumbnail(for profileID: UUID) -> NSImage? {
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL(for: profileID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return NSImage(contentsOf: url)
    }

    public func deleteThumbnail(for profileID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        let url = fileURL(for: profileID)
        try? FileManager.default.removeItem(at: url)
    }
}
