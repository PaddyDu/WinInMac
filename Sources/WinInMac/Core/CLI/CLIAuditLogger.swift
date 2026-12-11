import Foundation

public struct CLIAuditRecord: Codable, Sendable {
    public let timestamp: Date
    public let action: String
    public let target: String
    public let transport: String
    public let commandPreview: String
    public let exitCode: Int32
    public let durationMs: Int
    public let blocked: Bool
}

public enum CLIAuditLogger {
    private static let lock = NSLock()

    public static var defaultLogURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("WinInMac", isDirectory: true)
            .appendingPathComponent("cli-audit.jsonl")
    }

    public static func redactSecrets(in command: String) -> String {
        var redacted = command
        let patterns: [(String, String)] = [
            (#"(?i)\bBearer\s+[A-Za-z0-9._\-~+/]+=*"#, "Bearer ***"),
            (#"(?i)\bConvertTo-SecureString\s+(?:'[^']*'|"[^"]*"|\S+)"#, "ConvertTo-SecureString ***"),
            (#"(?i)(-(?:Password|Pass|Token|ApiKey)\b|password|passwd|secret|api[_-]?key)\s*([:=]|\s+)\s*(?:'[^']*'|"[^"]*"|\S+)"#, "$1$2***")
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(redacted.startIndex..<redacted.endIndex, in: redacted)
                redacted = regex.stringByReplacingMatches(in: redacted, options: [], range: range, withTemplate: replacement)
            }
        }
        return redacted
    }

    public static func record(
        action: String,
        target: String,
        transport: String,
        command: String,
        exitCode: Int32,
        durationMs: Int,
        blocked: Bool = false,
        fileURL: URL? = nil
    ) {
        let url = fileURL ?? defaultLogURL
        let normalizedCommand = redactSecrets(in: command)
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = normalizedCommand.count > 200
            ? String(normalizedCommand.prefix(200)) + "..."
            : normalizedCommand

        let entry = CLIAuditRecord(
            timestamp: Date(),
            action: action,
            target: target,
            transport: transport,
            commandPreview: preview,
            exitCode: exitCode,
            durationMs: durationMs,
            blocked: blocked
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard var line = try? encoder.encode(entry) else { return }
        line.append(0x0A)

        lock.lock()
        defer { lock.unlock() }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(
                atPath: url.path,
                contents: line,
                attributes: [.posixPermissions: 0o600]
            )
            return
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
            _ = chmod(url.path, 0o600)
        }
    }
}
