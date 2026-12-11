import Foundation

public enum CLIInstallationStatus: Equatable, Sendable {
    case notInstalled(defaultPath: String)
    case installedValid(wrapperPath: String, executablePath: String, inShellPath: Bool)
    case installedStale(wrapperPath: String, currentTarget: String, expectedTarget: String, inShellPath: Bool)

    public var isInstalled: Bool {
        switch self {
        case .notInstalled:
            return false
        case .installedValid, .installedStale:
            return true
        }
    }

    public var inShellPath: Bool {
        switch self {
        case .notInstalled:
            return false
        case .installedValid(_, _, let inPath), .installedStale(_, _, _, let inPath):
            return inPath
        }
    }
}

public enum CLIInstallerError: Error, LocalizedError, Equatable {
    case invalidBinaryName(String)
    case notAWinInMacWrapper(String)

    public var errorDescription: String? {
        switch self {
        case .invalidBinaryName(let name):
            return "无效的命令行名称：\(name)"
        case .notAWinInMacWrapper(let path):
            return "文件 \(path) 不是 WinInMac 生成的启动脚本，为避免误删已中止卸载。"
        }
    }
}

public enum CLIInstaller {
    public static let defaultDirectoryPath = "~/.local/bin"
    public static let defaultBinaryName = "wininmac"

    public static func currentExecutablePath() -> String {
        let rawExe = Bundle.main.executablePath ?? CommandLine.arguments[0]
        return URL(fileURLWithPath: rawExe).standardizedFileURL.path
    }

    public static func defaultDirectoryURL() -> URL {
        URL(fileURLWithPath: (defaultDirectoryPath as NSString).expandingTildeInPath, isDirectory: true)
    }

    public static func validateBinaryName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains(".."),
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw CLIInstallerError.invalidBinaryName(name)
        }
        return trimmed
    }

    public static func inspectStatus(
        directory: URL = defaultDirectoryURL(),
        name: String = defaultBinaryName,
        expectedExecutable: String = currentExecutablePath()
    ) -> CLIInstallationStatus {
        let safeName = (try? validateBinaryName(name)) ?? defaultBinaryName
        let wrapperURL = directory.appendingPathComponent(safeName)
        let inPath = isDirectoryConfiguredInShell(directory: directory)

        guard FileManager.default.fileExists(atPath: wrapperURL.path) else {
            return .notInstalled(defaultPath: wrapperURL.path)
        }

        if let content = try? String(contentsOf: wrapperURL, encoding: .utf8),
           let target = extractWrapperTarget(from: content) {
            let normalizedTarget = URL(fileURLWithPath: target).standardizedFileURL.path
            let normalizedExpected = URL(fileURLWithPath: expectedExecutable).standardizedFileURL.path
            if normalizedTarget == normalizedExpected {
                return .installedValid(
                    wrapperPath: wrapperURL.path,
                    executablePath: normalizedTarget,
                    inShellPath: inPath
                )
            }
            return .installedStale(
                wrapperPath: wrapperURL.path,
                currentTarget: normalizedTarget,
                expectedTarget: normalizedExpected,
                inShellPath: inPath
            )
        }

        return .installedStale(
            wrapperPath: wrapperURL.path,
            currentTarget: "(未知目标)",
            expectedTarget: expectedExecutable,
            inShellPath: inPath
        )
    }

    @discardableResult
    public static func install(
        directory: URL = defaultDirectoryURL(),
        name: String = defaultBinaryName,
        executablePath: String = currentExecutablePath()
    ) throws -> CLIInstallationStatus {
        let safeName = try validateBinaryName(name)
        let targetURL = directory.appendingPathComponent(safeName)
        let exeURL = URL(fileURLWithPath: executablePath).standardizedFileURL
        let escapedExe = exeURL.path.replacingOccurrences(of: "\"", with: "\\\"")
        let wrapper = """
        #!/usr/bin/env bash
        # Managed by WinInMac CLI
        set -euo pipefail
        exec "\(escapedExe)" "$@"
        """

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try wrapper.write(to: targetURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: targetURL.path)

        return inspectStatus(directory: directory, name: safeName, expectedExecutable: exeURL.path)
    }

    public static func uninstall(
        directory: URL = defaultDirectoryURL(),
        name: String = defaultBinaryName
    ) throws -> Bool {
        let safeName = try validateBinaryName(name)
        let targetURL = directory.appendingPathComponent(safeName)
        guard FileManager.default.fileExists(atPath: targetURL.path) else {
            return false
        }
        guard let content = try? String(contentsOf: targetURL, encoding: .utf8),
              (content.contains("# Managed by WinInMac") ||
               (content.contains("WinInMac") && extractWrapperTarget(from: content) != nil)) else {
            throw CLIInstallerError.notAWinInMacWrapper(targetURL.path)
        }
        try FileManager.default.removeItem(at: targetURL)
        return true
    }

    @discardableResult
    public static func ensureDirectoryInZshrc(
        directory: URL = defaultDirectoryURL(),
        zshrcURL: URL? = nil
    ) throws -> Bool {
        let targetZshrc = zshrcURL ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".zshrc")
        let dirPath = directory.standardizedFileURL.path
        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let tildeVariant = dirPath.hasPrefix(homePath + "/")
            ? "~" + String(dirPath.dropFirst(homePath.count))
            : dirPath

        let existing = (try? String(contentsOf: targetZshrc, encoding: .utf8)) ?? ""
        if existing.contains(dirPath) || existing.contains(tildeVariant) {
            return false
        }

        let addition = """

        # Added by WinInMac CLI
        export PATH="\(dirPath):$PATH"
        """
        let updated = existing.isEmpty
            ? String(addition.dropFirst())
            : (existing.hasSuffix("\n") ? existing + String(addition.dropFirst()) : existing + addition)
        try updated.write(to: targetZshrc, atomically: true, encoding: .utf8)
        return true
    }

    public static func isDirectoryConfiguredInShell(directory: URL = defaultDirectoryURL()) -> Bool {
        let dirPath = directory.standardizedFileURL.path
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? ""
        if pathEnv.split(separator: ":").contains(where: { URL(fileURLWithPath: String($0)).standardizedFileURL.path == dirPath }) {
            return true
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let tildeVariant = dirPath.hasPrefix(home.standardizedFileURL.path + "/")
            ? "~" + String(dirPath.dropFirst(home.standardizedFileURL.path.count))
            : dirPath
        let rcFiles = [".zshrc", ".zprofile", ".bash_profile", ".bashrc"]
        for rc in rcFiles {
            let url = home.appendingPathComponent(rc)
            if let content = try? String(contentsOf: url, encoding: .utf8),
               (content.contains(dirPath) || content.contains(tildeVariant)) {
                return true
            }
        }
        return false
    }

    private static func extractWrapperTarget(from content: String) -> String? {
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("exec \""), line.hasSuffix("\" \"$@\"") else { continue }
            let start = line.index(line.startIndex, offsetBy: 6)
            let end = line.index(line.endIndex, offsetBy: -6)
            guard start <= end else { continue }
            return String(line[start..<end]).replacingOccurrences(of: "\\\"", with: "\"")
        }
        return nil
    }
}
