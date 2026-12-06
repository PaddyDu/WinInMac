import XCTest
@testable import WinInMac

final class ClipboardFileHelperTests: XCTestCase {
    func testSanitizeRelativePathHandlesWindowsBackslashesAndRejectsTraversal() {
        XCTAssertEqual(ClipboardFileHelper.sanitizeRelativePath("report.pdf"), "report.pdf")
        XCTAssertEqual(ClipboardFileHelper.sanitizeRelativePath("Folder\\Sub\\file.txt"), "Folder/Sub/file.txt")
        XCTAssertEqual(ClipboardFileHelper.sanitizeRelativePath("Folder\\"), "Folder")
        XCTAssertEqual(ClipboardFileHelper.sanitizeRelativePath("\\Leading\\slash.txt"), "Leading/slash.txt")

        XCTAssertNil(ClipboardFileHelper.sanitizeRelativePath(""))
        XCTAssertNil(ClipboardFileHelper.sanitizeRelativePath("Folder\\\\Sub"))
        XCTAssertNil(ClipboardFileHelper.sanitizeRelativePath("../escape.txt"))
        XCTAssertNil(ClipboardFileHelper.sanitizeRelativePath("Folder\\..\\escape.txt"))
        XCTAssertNil(ClipboardFileHelper.sanitizeRelativePath("C:\\Users\\test.txt"))
        XCTAssertNil(ClipboardFileHelper.sanitizeRelativePath("a\0b"))
    }

    func testEnumerateLocalFilesIncludesDirectoriesAndNestedFiles() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-clipfile-\(UUID().uuidString)", isDirectory: true)
        let subDir = tmpDir.appendingPathComponent("Docs", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let topFile = tmpDir.appendingPathComponent("readme.txt")
        let nestedFile = subDir.appendingPathComponent("notes.md")
        try Data("hello".utf8).write(to: topFile)
        try Data("world!".utf8).write(to: nestedFile)

        let entries = ClipboardFileHelper.enumerateLocalFiles(from: [topFile, subDir])
        XCTAssertEqual(entries.count, 3)

        XCTAssertEqual(entries[0].relativeWindowsPath, "readme.txt")
        XCTAssertFalse(entries[0].isDirectory)
        XCTAssertEqual(entries[0].fileSize, 5)

        XCTAssertEqual(entries[1].relativeWindowsPath, "Docs")
        XCTAssertTrue(entries[1].isDirectory)
        XCTAssertEqual(entries[1].fileSize, 0)

        XCTAssertEqual(entries[2].relativeWindowsPath, "Docs\\notes.md")
        XCTAssertFalse(entries[2].isDirectory)
        XCTAssertEqual(entries[2].fileSize, 6)
    }

    func testTopLevelStagingURLsDeduplicatesNestedChildren() {
        let root = URL(fileURLWithPath: "/tmp/stage")
        let urls = ClipboardFileHelper.topLevelStagingURLs(
            in: root,
            sanitizedRelativePaths: ["Project", "Project/src/a.swift", "Project/README.md", "solo.zip"]
        )
        XCTAssertEqual(urls.map(\.lastPathComponent), ["Project", "solo.zip"])
    }

    func testAccumulateByteCountPreventsOverflowAndEnforcesCap() {
        let cap = ClipboardFileHelper.maxTotalDownloadBytes
        XCTAssertEqual(ClipboardFileHelper.accumulateByteCount(100, adding: 250), 350)
        XCTAssertEqual(ClipboardFileHelper.accumulateByteCount(cap, adding: 0), cap)
        XCTAssertEqual(ClipboardFileHelper.accumulateByteCount(cap - 10, adding: 10), cap)
        XCTAssertNil(ClipboardFileHelper.accumulateByteCount(cap, adding: 1))
        XCTAssertNil(ClipboardFileHelper.accumulateByteCount(cap - 10, adding: 11))
        XCTAssertNil(ClipboardFileHelper.accumulateByteCount(1024, adding: UInt64.max))
    }

    func testEnumerateLocalFilesSkipsSymlinksAndIncludesPackageContents() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-pkg-\(UUID().uuidString)", isDirectory: true)
        let pkgDir = tmpDir.appendingPathComponent("Note.rtfd", isDirectory: true)
        try FileManager.default.createDirectory(at: pkgDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let targetFile = tmpDir.appendingPathComponent("real.txt")
        let innerFile = pkgDir.appendingPathComponent("TXT.rtf")
        let symlinkURL = tmpDir.appendingPathComponent("alias.txt")
        try Data("ok".utf8).write(to: targetFile)
        try Data("rtf".utf8).write(to: innerFile)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetFile)

        let entries = ClipboardFileHelper.enumerateLocalFiles(from: [targetFile, symlinkURL, pkgDir])
        XCTAssertEqual(
            entries.map(\.relativeWindowsPath),
            ["real.txt", "Note.rtfd", "Note.rtfd\\TXT.rtf"]
        )
    }

    func testPruneStaleStagingDirectoriesDeletesOnlyExpiredAndUnkept() throws {
        let baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-prune-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }

        let expiredDir = baseDir.appendingPathComponent("expired", isDirectory: true)
        let keptExpiredDir = baseDir.appendingPathComponent("kept", isDirectory: true)
        let freshDir = baseDir.appendingPathComponent("fresh", isDirectory: true)
        for dir in [expiredDir, keptExpiredDir, freshDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let now = Date()
        let oldDate = now.addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: expiredDir.path)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: keptExpiredDir.path)

        ClipboardFileHelper.pruneStaleStagingDirectories(
            olderThan: 3600,
            keeping: keptExpiredDir,
            in: baseDir,
            now: now
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: expiredDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: keptExpiredDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshDir.path))
    }

    func testEnumerateLocalFilesSkipsPathsExceedingWindowsLimit() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-longpath-\(UUID().uuidString)", isDirectory: true)
        let longFolderName = String(repeating: "a", count: 140)
        let subFolderName = String(repeating: "b", count: 140)
        let nestedDir = tmpDir
            .appendingPathComponent(longFolderName, isDirectory: true)
            .appendingPathComponent(subFolderName, isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let longFile = nestedDir.appendingPathComponent("deep.txt")
        let shortFile = tmpDir.appendingPathComponent("short.txt")
        try Data("deep".utf8).write(to: longFile)
        try Data("ok".utf8).write(to: shortFile)

        let entries = ClipboardFileHelper.enumerateLocalFiles(from: [shortFile, tmpDir.appendingPathComponent(longFolderName, isDirectory: true)])
        let relPaths = entries.map(\.relativeWindowsPath)
        XCTAssertTrue(relPaths.contains("short.txt"))
        XCTAssertTrue(relPaths.contains(longFolderName))
        XCTAssertFalse(relPaths.contains { $0.hasSuffix("deep.txt") })
        XCTAssertFalse(relPaths.contains { $0.contains(subFolderName) })
    }

    func testEnumerateLocalFilesRejectsBackslashInjectionInMacFilenames() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-backslash-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let badFile = tmpDir.appendingPathComponent("..\\evil.txt")
        let goodFile = tmpDir.appendingPathComponent("safe.txt")
        try Data("bad".utf8).write(to: badFile)
        try Data("ok".utf8).write(to: goodFile)

        let entries = ClipboardFileHelper.enumerateLocalFiles(from: [badFile, goodFile])
        XCTAssertEqual(entries.map(\.relativeWindowsPath), ["safe.txt"])
    }
}
