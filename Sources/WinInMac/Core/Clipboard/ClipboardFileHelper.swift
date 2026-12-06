import Foundation

public struct LocalClipboardFileEntry: Equatable, Sendable {
    public let localPath: String
    public let relativeWindowsPath: String
    public let fileSize: UInt64
    public let lastWriteTimeUnixSec: UInt64
    public let isDirectory: Bool

    public init(
        localPath: String,
        relativeWindowsPath: String,
        fileSize: UInt64,
        lastWriteTimeUnixSec: UInt64,
        isDirectory: Bool
    ) {
        self.localPath = localPath
        self.relativeWindowsPath = relativeWindowsPath
        self.fileSize = fileSize
        self.lastWriteTimeUnixSec = lastWriteTimeUnixSec
        self.isDirectory = isDirectory
    }
}

public struct RemoteClipboardFileEntry: Equatable, Sendable {
    public let listIndex: UInt32
    public let relativePath: String
    public let fileSize: UInt64
    public let hasFileSize: Bool
    public let isDirectory: Bool

    public init(
        listIndex: UInt32,
        relativePath: String,
        fileSize: UInt64,
        hasFileSize: Bool,
        isDirectory: Bool
    ) {
        self.listIndex = listIndex
        self.relativePath = relativePath
        self.fileSize = fileSize
        self.hasFileSize = hasFileSize
        self.isDirectory = isDirectory
    }
}

public enum ClipboardFileHelper {
    public static let maxTotalDownloadBytes: UInt64 = 512 * 1024 * 1024
    public static let maxLocalFileEntries: Int = 5000
    public static let maxWindowsRelativePathUTF16Length: Int = 259

    public static func accumulateByteCount(
        _ current: UInt64,
        adding bytes: UInt64,
        limit: UInt64 = maxTotalDownloadBytes
    ) -> UInt64? {
        let (next, overflow) = current.addingReportingOverflow(bytes)
        guard !overflow, next <= limit else { return nil }
        return next
    }

    /// Validates and normalizes an incoming relative path from Windows (`\` or `/`) into safe POSIX components.
    /// Rejects drive prefixes (`C:\`), leading separators, `.` or `..` traversal components, and NUL bytes.
    public static func sanitizeRelativePath(_ rawPath: String) -> String? {
        guard !rawPath.contains("\0") else { return nil }
        var normalized = rawPath.replacingOccurrences(of: "\\", with: "/")
        while normalized.hasPrefix("/") {
            normalized.removeFirst()
        }
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        guard !normalized.isEmpty else { return nil }

        let parts = normalized.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !parts.isEmpty else { return nil }

        for (idx, part) in parts.enumerated() {
            if part.isEmpty || part == "." || part == ".." {
                return nil
            }
            if idx == 0 && part.count == 2 && part.hasSuffix(":") {
                return nil
            }
        }
        return parts.joined(separator: "/")
    }

    /// Enumerates local files and nested directories into ordered MS-RDPECLIP descriptors (directories before children).
    public static func enumerateLocalFiles(
        from topLevelURLs: [URL],
        maxEntries: Int = maxLocalFileEntries
    ) -> [LocalClipboardFileEntry] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .isDirectoryKey,
            .isRegularFileKey,
            .isSymbolicLinkKey,
            .fileSizeKey,
            .contentModificationDateKey
        ]

        var results: [LocalClipboardFileEntry] = []
        var seenRelPaths = Set<String>()

        func appendEntry(url: URL, relPosixPath: String, isDir: Bool, fileSize: UInt64, modTimeSec: UInt64) {
            guard results.count < maxEntries else { return }
            let components = relPosixPath.split(separator: "/", omittingEmptySubsequences: false)
            guard !components.isEmpty,
                  components.allSatisfy({ comp in
                      !comp.isEmpty && comp != "." && comp != ".." && !comp.contains("\\")
                  }) else {
                return
            }
            let winPath = relPosixPath.replacingOccurrences(of: "/", with: "\\")
            guard !winPath.isEmpty,
                  winPath.utf16.count <= maxWindowsRelativePathUTF16Length,
                  seenRelPaths.insert(winPath).inserted else { return }
            results.append(
                LocalClipboardFileEntry(
                    localPath: url.path,
                    relativeWindowsPath: winPath,
                    fileSize: fileSize,
                    lastWriteTimeUnixSec: modTimeSec,
                    isDirectory: isDir
                )
            )
        }

        for rawURL in topLevelURLs {
            guard results.count < maxEntries, rawURL.isFileURL else { continue }
            let url = rawURL.standardizedFileURL
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isSymbolicLink != true else {
                continue
            }

            let rootName = url.lastPathComponent
            guard !rootName.isEmpty, rootName != ".", rootName != "..", rootName != "/" else { continue }

            let isDir = values.isDirectory ?? false
            guard isDir || values.isRegularFile == true else { continue }
            let modTimeSec = UInt64(max(0, Int64((values.contentModificationDate ?? Date()).timeIntervalSince1970)))
            let fileSize = UInt64(max(0, values.fileSize ?? 0))

            appendEntry(url: url, relPosixPath: rootName, isDir: isDir, fileSize: isDir ? 0 : fileSize, modTimeSec: modTimeSec)

            if isDir {
                if let enumerator = fm.enumerator(
                    at: url,
                    includingPropertiesForKeys: keys,
                    options: []
                ) {
                    let basePath = url.path.hasSuffix("/") ? url.path : url.path + "/"
                    for case let childURL as URL in enumerator {
                        guard results.count < maxEntries else { break }
                        let stdChild = childURL.standardizedFileURL
                        guard stdChild.path.hasPrefix(basePath) else { continue }
                        guard let childValues = try? stdChild.resourceValues(forKeys: Set(keys)) else {
                            continue
                        }
                        if childValues.isSymbolicLink == true {
                            enumerator.skipDescendants()
                            continue
                        }
                        let childIsDir = childValues.isDirectory ?? false
                        guard childIsDir || childValues.isRegularFile == true else { continue }
                        let subRel = String(stdChild.path.dropFirst(basePath.count))
                        guard !subRel.isEmpty else { continue }
                        let relPosix = "\(rootName)/\(subRel)"
                        let childModSec = UInt64(max(0, Int64((childValues.contentModificationDate ?? Date()).timeIntervalSince1970)))
                        let childSize = UInt64(max(0, childValues.fileSize ?? 0))
                        appendEntry(
                            url: stdChild,
                            relPosixPath: relPosix,
                            isDir: childIsDir,
                            fileSize: childIsDir ? 0 : childSize,
                            modTimeSec: childModSec
                        )
                    }
                }
            }
        }

        return results
    }

    /// Returns unique top-level file/folder URLs inside `rootDir` in announcement order so Finder pastes folders intact.
    public static func topLevelStagingURLs(in rootDir: URL, sanitizedRelativePaths: [String]) -> [URL] {
        var topNames: [String] = []
        var seen = Set<String>()
        for path in sanitizedRelativePaths {
            guard let first = path.split(separator: "/", maxSplits: 1).first.map(String.init),
                  !first.isEmpty else {
                continue
            }
            if seen.insert(first).inserted {
                topNames.append(first)
            }
        }
        return topNames.map { rootDir.appendingPathComponent($0) }
    }

    public static func stagingBaseDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches
            .appendingPathComponent("WinInMac", isDirectory: true)
            .appendingPathComponent("Clipboard", isDirectory: true)
    }

    public static func createStagingDirectory() throws -> URL {
        let base = stagingBaseDirectory()
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let dir = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public static func cleanupOldStagingDirectories(keeping currentDir: URL?) {
        let base = stagingBaseDirectory()
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let keepPath = currentDir?.standardizedFileURL.path
        for child in children where child.standardizedFileURL.path != keepPath {
            try? FileManager.default.removeItem(at: child)
        }
    }

    /// Removes staging directories older than `maxAge` without touching active directories from other open sessions.
    public static func pruneStaleStagingDirectories(
        olderThan maxAge: TimeInterval = 24 * 60 * 60,
        keeping currentDir: URL? = nil,
        in baseDir: URL? = nil,
        now: Date = Date()
    ) {
        let base = baseDir ?? stagingBaseDirectory()
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .creationDateKey]
        guard let children = try? FileManager.default.contentsOfDirectory(
            at: base,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        let cutoff = now.addingTimeInterval(-maxAge)
        let keepPath = currentDir?.standardizedFileURL.path
        for child in children where child.standardizedFileURL.path != keepPath {
            let values = try? child.resourceValues(forKeys: keys)
            let stamp = values?.contentModificationDate ?? values?.creationDate ?? .distantPast
            if stamp < cutoff {
                try? FileManager.default.removeItem(at: child)
            }
        }
    }
}
