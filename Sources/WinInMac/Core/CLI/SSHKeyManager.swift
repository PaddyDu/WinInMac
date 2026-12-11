import Foundation

public struct LocalSSHKeyInfo: Equatable, Sendable {
    public let privateKeyPath: String
    public let publicKeyPath: String
    public let publicKeyContent: String
    public let certificatePath: String?
    public let isWinInMacManaged: Bool

    public init(
        privateKeyPath: String,
        publicKeyPath: String,
        publicKeyContent: String,
        certificatePath: String?,
        isWinInMacManaged: Bool
    ) {
        self.privateKeyPath = privateKeyPath
        self.publicKeyPath = publicKeyPath
        self.publicKeyContent = publicKeyContent
        self.certificatePath = certificatePath
        self.isWinInMacManaged = isWinInMacManaged
    }
}

public enum SSHKeyManagerError: Error, LocalizedError, Equatable {
    case sshKeygenFailed(String)
    case publicKeyMissing(String)
    case invalidPublicKey(String)

    public var errorDescription: String? {
        switch self {
        case .sshKeygenFailed(let msg):
            return "生成 SSH 密钥失败：\(msg)"
        case .publicKeyMissing(let path):
            return "未找到对应的公钥文件：\(path)"
        case .invalidPublicKey(let msg):
            return msg
        }
    }
}

public enum SSHKeyManager {
    public static var defaultSSHDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)
    }

    public static var defaultManagedPrivateKeyURL: URL {
        defaultSSHDirectoryURL.appendingPathComponent("wininmac_ed25519")
    }

    public static func isValidOpenSSHPublicKey(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\n"),
              !trimmed.contains("\r") else {
            return false
        }
        let prefixes = ["ssh-ed25519 ", "ssh-rsa ", "ecdsa-sha2-", "sk-ssh-ed25519@", "sk-ecdsa-sha2-"]
        return prefixes.contains { trimmed.hasPrefix($0) }
    }

    public static func publicKey(forPrivateKeyPath path: String) -> String? {
        let expanded = (path as NSString).expandingTildeInPath
        let fm = FileManager.default
        if expanded.hasSuffix(".pub"),
           let content = try? String(contentsOfFile: expanded, encoding: .utf8) {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            return isValidOpenSSHPublicKey(trimmed) ? trimmed : nil
        }
        let pubPath = expanded + ".pub"
        guard fm.fileExists(atPath: pubPath),
              let content = try? String(contentsOfFile: pubPath, encoding: .utf8) else {
            return nil
        }
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        return isValidOpenSSHPublicKey(trimmed) ? trimmed : nil
    }

    public static func detectBestLocalKey(preferredPrivateKeyPath: String? = nil) -> LocalSSHKeyInfo? {
        let fm = FileManager.default
        let managedPath = defaultManagedPrivateKeyURL.standardizedFileURL.path
        var candidates: [String] = []

        if let preferred = preferredPrivateKeyPath?.trimmingCharacters(in: .whitespacesAndNewlines),
           !preferred.isEmpty {
            let expanded = URL(fileURLWithPath: (preferred as NSString).expandingTildeInPath).standardizedFileURL.path
            candidates.append(expanded)
        }

        let sshDir = defaultSSHDirectoryURL
        for name in ["wininmac_ed25519", "id_ed25519", "id_ecdsa", "id_rsa"] {
            let path = sshDir.appendingPathComponent(name).standardizedFileURL.path
            if !candidates.contains(path) {
                candidates.append(path)
            }
        }

        for privatePath in candidates {
            guard fm.fileExists(atPath: privatePath) else { continue }
            guard let pubContent = publicKey(forPrivateKeyPath: privatePath) else { continue }
            let pubPath = privatePath.hasSuffix(".pub") ? privatePath : privatePath + ".pub"
            let certCandidate = privatePath + "-cert.pub"
            let certPath = fm.fileExists(atPath: certCandidate) ? certCandidate : nil
            return LocalSSHKeyInfo(
                privateKeyPath: privatePath,
                publicKeyPath: pubPath,
                publicKeyContent: pubContent,
                certificatePath: certPath,
                isWinInMacManaged: privatePath == managedPath
            )
        }
        return nil
    }

    @discardableResult
    public static func generateEd25519KeyPair(
        at privateKeyURL: URL = defaultManagedPrivateKeyURL,
        comment: String? = nil,
        force: Bool = false
    ) throws -> LocalSSHKeyInfo {
        let fm = FileManager.default
        let expandedURL = URL(fileURLWithPath: (privateKeyURL.path as NSString).expandingTildeInPath).standardizedFileURL
        let dirURL = expandedURL.deletingLastPathComponent()
        try fm.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let pubURL = URL(fileURLWithPath: expandedURL.path + ".pub")
        let managedPath = defaultManagedPrivateKeyURL.standardizedFileURL.path

        if fm.fileExists(atPath: expandedURL.path) {
            if !force {
                guard let pubContent = publicKey(forPrivateKeyPath: expandedURL.path) else {
                    throw SSHKeyManagerError.publicKeyMissing(pubURL.path)
                }
                let certCandidate = expandedURL.path + "-cert.pub"
                return LocalSSHKeyInfo(
                    privateKeyPath: expandedURL.path,
                    publicKeyPath: pubURL.path,
                    publicKeyContent: pubContent,
                    certificatePath: fm.fileExists(atPath: certCandidate) ? certCandidate : nil,
                    isWinInMacManaged: expandedURL.path == managedPath
                )
            }
            try? fm.removeItem(at: expandedURL)
            try? fm.removeItem(at: pubURL)
        }

        let effectiveComment = (comment?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "wininmac-\(NSUserName())@\(Host.current().localizedName ?? "mac")"

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = [
            "-t", "ed25519",
            "-N", "",
            "-C", effectiveComment,
            "-f", expandedURL.path
        ]
        let stderrPipe = Pipe()
        process.standardOutput = Pipe()
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        try process.run()
        process.waitUntilExit()

        if process.terminationStatus != 0 {
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            let errMsg = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            throw SSHKeyManagerError.sshKeygenFailed(errMsg.isEmpty ? "exit \(process.terminationStatus)" : errMsg)
        }

        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: expandedURL.path)
        try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: pubURL.path)

        guard let pubContent = publicKey(forPrivateKeyPath: expandedURL.path) else {
            throw SSHKeyManagerError.publicKeyMissing(pubURL.path)
        }

        return LocalSSHKeyInfo(
            privateKeyPath: expandedURL.path,
            publicKeyPath: pubURL.path,
            publicKeyContent: pubContent,
            certificatePath: nil,
            isWinInMacManaged: expandedURL.path == managedPath
        )
    }
}
