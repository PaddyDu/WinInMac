import AppKit
import Combine
import CryptoKit
import Foundation

public struct SemanticVersion: Comparable, Equatable, Hashable, CustomStringConvertible, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let prerelease: String?

    public init(major: Int, minor: Int, patch: Int, prerelease: String? = nil) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.prerelease = prerelease
    }

    public init?(_ rawString: String) {
        var trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty else { return nil }

        let buildStripped = trimmed.split(separator: "+", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? trimmed
        let parts = buildStripped.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let corePart = String(parts[0])
        let prereleasePart: String? = parts.count > 1 ? String(parts[1]) : nil
        if let prereleasePart, prereleasePart.isEmpty {
            return nil
        }

        let coreSegments = corePart.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(coreSegments.count) else { return nil }
        var nums: [Int] = []
        nums.reserveCapacity(3)
        for seg in coreSegments {
            guard !seg.isEmpty, seg.allSatisfy(\.isASCII), seg.allSatisfy(\.isNumber), let val = Int(seg), val >= 0 else {
                return nil
            }
            nums.append(val)
        }
        while nums.count < 3 {
            nums.append(0)
        }

        self.major = nums[0]
        self.minor = nums[1]
        self.patch = nums[2]
        self.prerelease = prereleasePart
    }

    public var description: String {
        if let prerelease {
            return "\(major).\(minor).\(patch)-\(prerelease)"
        }
        return "\(major).\(minor).\(patch)"
    }

    public static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }

        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (_?, nil):
            return true
        case (nil, _?):
            return false
        case (let l?, let r?):
            return l.compare(r, options: .numeric) == .orderedAscending
        }
    }
}

public struct AppReleaseInfo: Equatable, Identifiable, Sendable {
    public var id: String { tagName }
    public let tagName: String
    public let version: SemanticVersion
    public let title: String
    public let notes: String
    public let htmlURL: URL
    public let dmgDownloadURL: URL?
    public let dmgAssetName: String?
    public let dmgSizeBytes: Int64?
    public let expectedSHA256: String?
    public let publishedAt: Date?

    public var displayVersion: String {
        "v\(version.description)"
    }
}

public enum GitHubReleaseParser {
    private struct RawAsset: Decodable {
        let name: String
        let size: Int64?
        let browserDownloadURL: String

        enum CodingKeys: String, CodingKey {
            case name
            case size
            case browserDownloadURL = "browser_download_url"
        }
    }

    private struct RawRelease: Decodable {
        let tagName: String
        let name: String?
        let body: String?
        let htmlURL: String
        let draft: Bool
        let prerelease: Bool
        let publishedAt: String?
        let assets: [RawAsset]?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case htmlURL = "html_url"
            case draft
            case prerelease
            case publishedAt = "published_at"
            case assets
        }
    }

    public static func isNewer(remote: SemanticVersion, than current: SemanticVersion) -> Bool {
        remote > current
    }

    public static func isAllowedGitHubURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "github.com"
            || host == "api.github.com"
            || host == "githubusercontent.com"
            || host.hasSuffix(".githubusercontent.com")
    }

    public static func extractExpectedSHA256(
        from body: String,
        preferredAssetName: String? = nil
    ) -> String? {
        guard !body.isEmpty else { return nil }
        let hexPattern = "(?<![0-9a-fA-F])[0-9a-fA-F]{64}(?![0-9a-fA-F])"
        guard let regex = try? NSRegularExpression(pattern: hexPattern) else {
            return nil
        }

        var candidates: [(lineLower: String, hash: String)] = []
        for rawLine in body.components(separatedBy: .newlines) {
            let lower = rawLine.lowercased()
            guard lower.contains("sha-256") || lower.contains("sha256") else { continue }
            let range = NSRange(rawLine.startIndex..., in: rawLine)
            if let match = regex.firstMatch(in: rawLine, range: range),
               let hashRange = Range(match.range, in: rawLine) {
                candidates.append((lineLower: lower, hash: String(rawLine[hashRange]).lowercased()))
            }
        }
        guard !candidates.isEmpty else { return nil }

        if let asset = preferredAssetName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !asset.isEmpty,
           let matched = candidates.first(where: { $0.lineLower.contains(asset) }) {
            return matched.hash
        }
        return candidates[0].hash
    }

    public static func parseRelease(from data: Data) throws -> AppReleaseInfo? {
        let decoder = JSONDecoder()
        let raw = try decoder.decode(RawRelease.self, from: data)
        guard !raw.draft, !raw.prerelease else {
            return nil
        }
        guard let version = SemanticVersion(raw.tagName),
              let htmlURL = URL(string: raw.htmlURL),
              isAllowedGitHubURL(htmlURL) else {
            return nil
        }

        let dmgAssets = (raw.assets ?? []).compactMap { asset -> (asset: RawAsset, url: URL)? in
            guard asset.name.lowercased().hasSuffix(".dmg"),
                  let url = URL(string: asset.browserDownloadURL),
                  isAllowedGitHubURL(url) else {
                return nil
            }
            return (asset, url)
        }
        let preferredDmg = dmgAssets.first { $0.asset.name.lowercased().contains("arm64") } ?? dmgAssets.first

        let body = raw.body ?? ""
        let trimmedTitle = raw.name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (trimmedTitle?.isEmpty == false) ? trimmedTitle! : "WinInMac v\(version.description)"

        let publishedDate: Date? = raw.publishedAt.flatMap { iso in
            let fmt = ISO8601DateFormatter()
            fmt.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = fmt.date(from: iso) { return d }
            fmt.formatOptions = [.withInternetDateTime]
            return fmt.date(from: iso)
        }

        return AppReleaseInfo(
            tagName: raw.tagName,
            version: version,
            title: title,
            notes: body,
            htmlURL: htmlURL,
            dmgDownloadURL: preferredDmg?.url,
            dmgAssetName: preferredDmg?.asset.name,
            dmgSizeBytes: preferredDmg?.asset.size,
            expectedSHA256: extractExpectedSHA256(from: body, preferredAssetName: preferredDmg?.asset.name),
            publishedAt: publishedDate
        )
    }
}

private enum AppUpdateError: LocalizedError {
    case invalidResponse
    case rateLimited
    case checksumMismatch
    case mountFailed(String)
    case appBundleNotFound
    case bundleIdentifierMismatch
    case codeSignatureInvalid
    case targetNotWritable
    case cancelled

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "无法解析 GitHub 版本信息，请稍后重试或前往 GitHub 下载。"
        case .rateLimited:
            return "GitHub API 请求过于频繁，请稍后重试或前往 GitHub 手动下载。"
        case .checksumMismatch:
            return "安装包完整性校验失败，请重试或前往 GitHub 手动下载。"
        case .mountFailed(let detail):
            return "无法打开更新镜像：\(detail)"
        case .appBundleNotFound:
            return "更新镜像中未找到 WinInMac.app。"
        case .bundleIdentifierMismatch:
            return "更新包 Bundle ID 与当前应用不一致，已中止安装。"
        case .codeSignatureInvalid:
            return "更新包签名校验失败，已中止安装。"
        case .targetNotWritable:
            return "当前应用位于只读或无写入权限的目录，请先将 WinInMac 拖入「应用程序」文件夹后再更新，或前往 GitHub 手动下载。"
        case .cancelled:
            return "已取消更新下载。"
        }
    }
}

private final class DMGDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private let onProgress: @Sendable (Int64, Int64) -> Void

    init(
        continuation: CheckedContinuation<URL, Error>,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) {
        self.continuation = continuation
        self.onProgress = onProgress
    }

    private func takeContinuation() -> CheckedContinuation<URL, Error>? {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        return cont
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten, totalBytesExpectedToWrite)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let cont = takeContinuation() else { return }
        if let finalURL = downloadTask.response?.url,
           finalURL.scheme?.lowercased() != "https" {
            cont.resume(throwing: AppUpdateError.invalidResponse)
            return
        }
        if let http = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            cont.resume(throwing: http.statusCode == 403 || http.statusCode == 429 ? AppUpdateError.rateLimited : AppUpdateError.invalidResponse)
            return
        }
        let tempCopy = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-download-\(UUID().uuidString).dmg")
        do {
            try FileManager.default.moveItem(at: location, to: tempCopy)
            cont.resume(returning: tempCopy)
        } catch {
            cont.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        guard let cont = takeContinuation() else { return }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
            cont.resume(throwing: AppUpdateError.cancelled)
        } else {
            cont.resume(throwing: error)
        }
    }
}

@MainActor
public final class AppUpdateManager: ObservableObject {
    public static let shared = AppUpdateManager()

    public static let latestReleasePageURL = URL(string: "https://github.com/PaddyDu/WinInMac/releases/latest")!
    public static let latestReleaseAPIURL = URL(string: "https://api.github.com/repos/PaddyDu/WinInMac/releases/latest")!
    private static let lastCheckDefaultsKey = "WinInMac.LastUpdateCheckAt"
    private static let backgroundCheckInterval: TimeInterval = 4 * 3600
    private static let expectedBundleIdentifier = "io.github.wininmac.app"

    public enum UpdateState: Equatable {
        case idle
        case checking
        case upToDate(checkedAt: Date)
        case available(AppReleaseInfo)
        case downloading(release: AppReleaseInfo, progress: Double, downloadedBytes: Int64, totalBytes: Int64)
        case installing(release: AppReleaseInfo, stage: String)
        case failed(message: String, release: AppReleaseInfo?)
    }

    @Published public private(set) var state: UpdateState = .idle
    @Published public private(set) var availableUpdate: AppReleaseInfo?
    @Published public var presentUpdateSheetToken: UUID?

    private var activeCheckTask: Task<Void, Never>?
    private var activeInstallTask: Task<Void, Never>?
    private var activeDownloadTask: URLSessionDownloadTask?
    private var activeDownloadSession: URLSession?
    private var activeDownloadDelegate: DMGDownloadDelegate?

    private init() {}

    public var currentVersionString: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0.0.0"
    }

    private var currentSemanticVersion: SemanticVersion {
        SemanticVersion(currentVersionString) ?? SemanticVersion(major: 0, minor: 0, patch: 0)
    }

    public var isInstallingUpdate: Bool {
        if case .installing = state {
            return true
        }
        return false
    }

    private var isBusyInstalling: Bool {
        switch state {
        case .downloading, .installing:
            return true
        default:
            return false
        }
    }

    public func checkForUpdatesInBackgroundIfNeeded() {
        guard !isBusyInstalling else { return }
        if case .checking = state { return }

        if let lastCheck = UserDefaults.standard.object(forKey: Self.lastCheckDefaultsKey) as? Date,
           Date().timeIntervalSince(lastCheck) < Self.backgroundCheckInterval {
            return
        }
        checkForUpdates(userInitiated: false)
    }

    public func requestManualCheckAndPresentSheet(forceRecheck: Bool = true) {
        presentUpdateSheetToken = UUID()
        guard !isBusyInstalling else { return }
        if !forceRecheck, let release = availableUpdate {
            state = .available(release)
            return
        }
        checkForUpdates(userInitiated: true)
    }

    public func prepareToPresentAvailableUpdate() {
        guard !isBusyInstalling, let release = availableUpdate else { return }
        switch state {
        case .failed, .idle:
            state = .available(release)
        default:
            break
        }
    }

    public func checkForUpdates(userInitiated: Bool) {
        guard !isBusyInstalling else { return }
        activeCheckTask?.cancel()
        if userInitiated || availableUpdate == nil {
            state = .checking
        }

        let currentVersion = currentSemanticVersion
        let versionString = currentVersionString

        activeCheckTask = Task { [weak self] in
            guard let self else { return }
            do {
                var request = URLRequest(url: Self.latestReleaseAPIURL, timeoutInterval: 15)
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
                request.setValue("WinInMac/\(versionString)", forHTTPHeaderField: "User-Agent")

                let (data, response) = try await URLSession.shared.data(for: request)
                try Task.checkCancellation()

                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 403 || http.statusCode == 429 {
                        throw AppUpdateError.rateLimited
                    }
                    guard (200...299).contains(http.statusCode) else {
                        throw AppUpdateError.invalidResponse
                    }
                }

                guard let release = try GitHubReleaseParser.parseRelease(from: data) else {
                    UserDefaults.standard.set(Date(), forKey: Self.lastCheckDefaultsKey)
                    self.availableUpdate = nil
                    self.state = userInitiated ? .upToDate(checkedAt: Date()) : .idle
                    return
                }

                UserDefaults.standard.set(Date(), forKey: Self.lastCheckDefaultsKey)

                if GitHubReleaseParser.isNewer(remote: release.version, than: currentVersion) {
                    self.availableUpdate = release
                    self.state = .available(release)
                    AppLogger.ui.info("Update available: \(release.displayVersion, privacy: .public)")
                } else {
                    self.availableUpdate = nil
                    self.state = userInitiated ? .upToDate(checkedAt: Date()) : .idle
                }
            } catch is CancellationError {
                return
            } catch {
                AppLogger.ui.error("Update check failed: \(error.localizedDescription, privacy: .public)")
                if userInitiated {
                    self.state = .failed(message: error.localizedDescription, release: self.availableUpdate)
                } else if let existing = self.availableUpdate {
                    self.state = .available(existing)
                } else {
                    self.state = .idle
                }
            }
        }
    }

    public func openReleasePageInBrowser(release: AppReleaseInfo? = nil) {
        let targetURL = release?.htmlURL ?? availableUpdate?.htmlURL ?? Self.latestReleasePageURL
        NSWorkspace.shared.open(targetURL)
    }

    private func cleanupActiveDownloadSession(cancel: Bool) {
        if cancel {
            activeDownloadTask?.cancel()
            activeDownloadSession?.invalidateAndCancel()
        } else {
            activeDownloadSession?.finishTasksAndInvalidate()
        }
        activeDownloadTask = nil
        activeDownloadSession = nil
        activeDownloadDelegate = nil
    }

    public func cancelDownload() {
        cleanupActiveDownloadSession(cancel: true)
        activeInstallTask?.cancel()
        activeInstallTask = nil

        if let release = availableUpdate {
            state = .available(release)
        } else {
            state = .idle
        }
    }

    public func installAvailableUpdate() {
        guard !isBusyInstalling else { return }
        guard let release = availableUpdate else { return }
        guard let downloadURL = release.dmgDownloadURL else {
            openReleasePageInBrowser(release: release)
            return
        }

        let targetAppURL = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        guard isTargetAppWritable(targetAppURL) else {
            state = .failed(message: AppUpdateError.targetNotWritable.localizedDescription, release: release)
            return
        }

        activeInstallTask?.cancel()
        let expectedBytes = release.dmgSizeBytes ?? 0
        state = .downloading(release: release, progress: 0, downloadedBytes: 0, totalBytes: expectedBytes)

        activeInstallTask = Task { [weak self] in
            guard let self else { return }
            let workRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("wininmac-update-\(UUID().uuidString)", isDirectory: true)
            let mountPoint = workRoot.appendingPathComponent("mount", isDirectory: true)
            let stagedDir = workRoot.appendingPathComponent("staged", isDirectory: true)
            let stagedApp = stagedDir.appendingPathComponent("WinInMac.app", isDirectory: true)
            var downloadedDMG: URL?
            var didScheduleReplacement = false

            defer {
                if let dmg = downloadedDMG {
                    try? FileManager.default.removeItem(at: dmg)
                }
                if !didScheduleReplacement {
                    try? FileManager.default.removeItem(at: workRoot)
                }
            }

            do {
                let dmgURL = try await self.downloadDMG(from: downloadURL, release: release, fallbackTotalBytes: expectedBytes)
                downloadedDMG = dmgURL
                try Task.checkCancellation()

                if let expectedSHA256 = release.expectedSHA256 {
                    self.state = .installing(release: release, stage: "正在校验安装包完整性…")
                    let actualSHA256 = try await Task.detached(priority: .userInitiated) {
                        try Self.sha256Hex(of: dmgURL)
                    }.value
                    guard actualSHA256.lowercased() == expectedSHA256.lowercased() else {
                        throw AppUpdateError.checksumMismatch
                    }
                }
                try Task.checkCancellation()

                self.state = .installing(release: release, stage: "正在解压并验证应用签名…")
                try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: stagedDir, withIntermediateDirectories: true)

                try await Task.detached(priority: .userInitiated) {
                    try Self.stageVerifiedApp(
                        fromDMG: dmgURL,
                        mountPoint: mountPoint,
                        stagedAppURL: stagedApp
                    )
                }.value
                try Task.checkCancellation()

                // Remove the downloaded DMG eagerly before terminating so NSApp.terminate / exit(0)
                // does not bypass the Task defer block and leave a ~7 MB file in $TMPDIR.
                if let dmg = downloadedDMG {
                    try? FileManager.default.removeItem(at: dmg)
                    downloadedDMG = nil
                }

                self.state = .installing(release: release, stage: "正在替换并重启 WinInMac…")
                SessionWindowManager.shared.disconnectAllSessionsForUpdate()

                try Self.spawnSelfReplaceAndRelaunch(
                    oldPID: ProcessInfo.processInfo.processIdentifier,
                    stagedAppURL: stagedApp,
                    targetAppURL: targetAppURL,
                    workRoot: workRoot
                )
                didScheduleReplacement = true
                self.terminateForUpdate()
            } catch AppUpdateError.cancelled {
                if case .downloading = self.state {
                    self.state = .available(release)
                }
            } catch is CancellationError {
                if case .downloading = self.state {
                    self.state = .available(release)
                }
            } catch {
                AppLogger.ui.error("Update install failed: \(error.localizedDescription, privacy: .public)")
                self.state = .failed(message: error.localizedDescription, release: release)
            }
        }
    }

    private func isTargetAppWritable(_ targetURL: URL) -> Bool {
        guard targetURL.pathExtension == "app" else { return false }
        let path = targetURL.path
        if path.hasPrefix("/Volumes/") {
            return false
        }
        let parent = targetURL.deletingLastPathComponent()
        return FileManager.default.isWritableFile(atPath: parent.path)
            && FileManager.default.isWritableFile(atPath: targetURL.path)
    }

    private func downloadDMG(from url: URL, release: AppReleaseInfo, fallbackTotalBytes: Int64) async throws -> URL {
        defer { cleanupActiveDownloadSession(cancel: false) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = DMGDownloadDelegate(continuation: continuation) { [weak self] written, expected in
                    let resolvedTotal = expected > 0 ? expected : fallbackTotalBytes
                    let progress = resolvedTotal > 0 ? min(max(Double(written) / Double(resolvedTotal), 0), 1) : 0
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if case .downloading = self.state {
                            self.state = .downloading(
                                release: release,
                                progress: progress,
                                downloadedBytes: written,
                                totalBytes: resolvedTotal
                            )
                        }
                    }
                }
                let config = URLSessionConfiguration.ephemeral
                config.timeoutIntervalForRequest = 30
                config.timeoutIntervalForResource = 600
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                var request = URLRequest(url: url)
                request.setValue("WinInMac/\(currentVersionString)", forHTTPHeaderField: "User-Agent")

                let task = session.downloadTask(with: request)
                self.activeDownloadSession = session
                self.activeDownloadDelegate = delegate
                self.activeDownloadTask = task
                task.resume()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.activeDownloadTask?.cancel()
            }
        }
    }

    private nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        let chunkSize = 256 * 1024
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty {
                break
            }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func stageVerifiedApp(
        fromDMG dmgURL: URL,
        mountPoint: URL,
        stagedAppURL: URL
    ) throws {
        let attachResult = try runTool(
            "/usr/bin/hdiutil",
            arguments: ["attach", dmgURL.path, "-nobrowse", "-readonly", "-mountpoint", mountPoint.path]
        )
        guard attachResult.status == 0 else {
            let detail = attachResult.stderr.isEmpty ? "hdiutil attach exited with \(attachResult.status)" : attachResult.stderr
            throw AppUpdateError.mountFailed(detail)
        }

        defer {
            _ = try? runTool("/usr/bin/hdiutil", arguments: ["detach", mountPoint.path, "-force"])
        }

        let mountedAppURL = mountPoint.appendingPathComponent("WinInMac.app", isDirectory: true)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: mountedAppURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw AppUpdateError.appBundleNotFound
        }

        let infoPlistURL = mountedAppURL.appendingPathComponent("Contents/Info.plist")
        guard let infoDict = NSDictionary(contentsOf: infoPlistURL),
              let bundleID = infoDict["CFBundleIdentifier"] as? String,
              bundleID == expectedBundleIdentifier else {
            throw AppUpdateError.bundleIdentifierMismatch
        }

        let codesignResult = try runTool(
            "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", mountedAppURL.path]
        )
        guard codesignResult.status == 0 else {
            throw AppUpdateError.codeSignatureInvalid
        }

        let dittoResult = try runTool("/usr/bin/ditto", arguments: [mountedAppURL.path, stagedAppURL.path])
        guard dittoResult.status == 0 else {
            throw AppUpdateError.mountFailed(dittoResult.stderr)
        }

        _ = try? runTool("/usr/bin/xattr", arguments: ["-cr", stagedAppURL.path])
    }

    private func terminateForUpdate() {
        Self.performUpdateTermination(
            stopIPC: {
                #if !APP_STORE
                LocalIPCServer.shared.stop()
                #endif
            },
            dismissAttachedSheets: {
                for window in NSApp.windows {
                    var currentParent = window
                    var sheets: [(parent: NSWindow, sheet: NSWindow)] = []
                    while let sheet = currentParent.attachedSheet {
                        sheets.append((parent: currentParent, sheet: sheet))
                        currentParent = sheet
                    }
                    for pair in sheets.reversed() {
                        pair.parent.endSheet(pair.sheet)
                        pair.sheet.orderOut(nil)
                    }
                }
                if NSApp.modalWindow != nil {
                    NSApp.abortModal()
                }
            },
            requestGracefulTerminate: {
                NSApp.terminate(nil)
            },
            forceExit: {
                AppLogger.ui.warning("NSApp.terminate(nil) did not exit in time during update; forcing exit(0)")
                Darwin.exit(0)
            }
        )
    }

    internal static func performUpdateTermination(
        stopIPC: () -> Void,
        dismissAttachedSheets: () -> Void,
        requestGracefulTerminate: () -> Void,
        forceExit: @escaping @Sendable () -> Void,
        fallbackDelay: TimeInterval = 1.0
    ) {
        stopIPC()
        dismissAttachedSheets()
        requestGracefulTerminate()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + fallbackDelay) {
            forceExit()
        }
    }

    private nonisolated static func spawnSelfReplaceAndRelaunch(
        oldPID: Int32,
        stagedAppURL: URL,
        targetAppURL: URL,
        workRoot: URL
    ) throws {
        let logURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/WinInMac-updater.log")
        let script = """
        trap '' HUP
        OLD_PID="$1"
        STAGED_APP="$2"
        TARGET_APP="$3"
        WORK_ROOT="$4"
        LOG_FILE="$5"
        BACKUP_APP="${TARGET_APP}.wim-backup"

        mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
        exec >"$LOG_FILE" 2>&1 || true
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] WinInMac updater started (oldPID=$OLD_PID, target=$TARGET_APP)"

        i=0
        while kill -0 "$OLD_PID" 2>/dev/null && [ $i -lt 150 ]; do
          sleep 0.1
          i=$((i + 1))
        done

        if kill -0 "$OLD_PID" 2>/dev/null; then
          echo "Error: old process $OLD_PID did not exit within timeout"
          rm -rf "$WORK_ROOT"
          exit 1
        fi

        rm -rf "$BACKUP_APP"
        if [ -e "$TARGET_APP" ]; then
          if ! mv "$TARGET_APP" "$BACKUP_APP"; then
            echo "Error: failed to move existing app to backup"
            rm -rf "$WORK_ROOT"
            exit 1
          fi
        fi

        if /usr/bin/ditto "$STAGED_APP" "$TARGET_APP"; then
          rm -rf "$BACKUP_APP"
          /usr/bin/xattr -cr "$TARGET_APP" 2>/dev/null || true
          rm -rf "$WORK_ROOT"
          echo "Replaced app successfully; relaunching..."
          /usr/bin/open -n "$TARGET_APP"
          exit 0
        else
          echo "Error: ditto failed; rolling back backup"
          if [ -e "$BACKUP_APP" ] && [ ! -e "$TARGET_APP" ]; then
            mv "$BACKUP_APP" "$TARGET_APP"
          fi
          rm -rf "$WORK_ROOT"
          exit 1
        fi
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [
            "-c",
            script,
            "wininmac-updater",
            String(oldPID),
            stagedAppURL.path,
            targetAppURL.path,
            workRoot.path,
            logURL.path
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
    }

    private nonisolated static func runTool(
        _ launchPath: String,
        arguments: [String]
    ) throws -> (status: Int32, stdout: String, stderr: String) {
        final class LockedDataBox: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            func set(_ value: Data) {
                lock.lock()
                data = value
                lock.unlock()
            }
            func get() -> Data {
                lock.lock()
                let copy = data
                lock.unlock()
                return copy
            }
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: launchPath)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()

        let errBox = LockedDataBox()
        let errGroup = DispatchGroup()
        errGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.set(errPipe.fileHandleForReading.readDataToEndOfFile())
            errGroup.leave()
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        errGroup.wait()
        proc.waitUntilExit()

        let outStr = String(data: outData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let errStr = String(data: errBox.get(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (proc.terminationStatus, outStr, errStr)
    }
}
