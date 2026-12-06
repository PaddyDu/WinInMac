import Foundation

public struct TrustedCertificateRecord: Codable, Equatable, Sendable {
    public let hostKey: String
    public let commonName: String
    public let subject: String
    public let issuer: String
    public let sha256Fingerprint: String
    public let trustedAt: Date

    public init(
        hostKey: String,
        commonName: String,
        subject: String,
        issuer: String,
        sha256Fingerprint: String,
        trustedAt: Date = Date()
    ) {
        self.hostKey = hostKey
        self.commonName = commonName
        self.subject = subject
        self.issuer = issuer
        self.sha256Fingerprint = sha256Fingerprint
        self.trustedAt = trustedAt
    }
}

public enum CertificateTrustEvaluation: Equatable, Sendable {
    case trusted
    case unknown
    case mismatch(stored: TrustedCertificateRecord)
}

public final class CertificateTrustStore: @unchecked Sendable {
    public static let shared = CertificateTrustStore()

    private let fileURL: URL
    private let lock = NSLock()
    private var records: [String: TrustedCertificateRecord] = [:]
    private var loadFailedWithIOError = false

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("WinInMac", isDirectory: true)
            self.fileURL = dir.appendingPathComponent("trusted_certs.json")
        }
        load()
    }

    public static func hostKey(host: String, port: Int) -> String {
        "\(host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()):\(port)"
    }

    public func evaluate(host: String, port: Int, fingerprint: String) -> CertificateTrustEvaluation {
        lock.lock()
        defer { lock.unlock() }
        reloadIfNeededLocked()

        let key = Self.hostKey(host: host, port: port)
        let normalized = normalizeFingerprint(fingerprint)
        guard !normalized.isEmpty else {
            if let existing = records[key] {
                return .mismatch(stored: existing)
            }
            return .unknown
        }
        guard let existing = records[key] else {
            return .unknown
        }
        if normalizeFingerprint(existing.sha256Fingerprint) == normalized {
            return .trusted
        }
        return .mismatch(stored: existing)
    }

    public func trust(
        host: String,
        port: Int,
        commonName: String,
        subject: String,
        issuer: String,
        fingerprint: String,
        at date: Date = Date()
    ) {
        lock.lock()
        defer { lock.unlock() }
        reloadIfNeededLocked()

        let normalized = normalizeFingerprint(fingerprint)
        guard !normalized.isEmpty else { return }

        let key = Self.hostKey(host: host, port: port)
        records[key] = TrustedCertificateRecord(
            hostKey: key,
            commonName: commonName,
            subject: subject,
            issuer: issuer,
            sha256Fingerprint: normalized,
            trustedAt: date
        )
        persistLocked()
    }

    public func remove(host: String, port: Int) {
        lock.lock()
        defer { lock.unlock() }
        reloadIfNeededLocked()
        let key = Self.hostKey(host: host, port: port)
        records.removeValue(forKey: key)
        persistLocked()
    }

    private func normalizeFingerprint(_ fp: String) -> String {
        fp.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    private func load() {
        lock.lock()
        defer { lock.unlock() }

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            records = [:]
            loadFailedWithIOError = false
            return
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            AppLogger.security.error("Failed to read certificate trust store: \(error.localizedDescription, privacy: .public)")
            records = [:]
            loadFailedWithIOError = true
            return
        }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            records = try decoder.decode([String: TrustedCertificateRecord].self, from: data)
            loadFailedWithIOError = false
        } catch {
            AppLogger.security.error("Failed to decode certificate trust store: \(error.localizedDescription, privacy: .public)")
            let backupName = "\(fileURL.lastPathComponent).corrupt-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
            let backupURL = fileURL.deletingLastPathComponent().appendingPathComponent(backupName)
            try? FileManager.default.moveItem(at: fileURL, to: backupURL)
            records = [:]
            loadFailedWithIOError = false
        }
    }

    private func reloadIfNeededLocked() {
        guard loadFailedWithIOError else { return }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            loadFailedWithIOError = false
            return
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            AppLogger.security.error("Certificate trust store still unreadable: \(error.localizedDescription, privacy: .public)")
            return
        }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let existingRecords = try decoder.decode([String: TrustedCertificateRecord].self, from: data)
            records = existingRecords.merging(records) { _, new in new }
            loadFailedWithIOError = false
        } catch {
            AppLogger.security.error("Failed to decode certificate trust store on reload: \(error.localizedDescription, privacy: .public)")
            let backupName = "\(fileURL.lastPathComponent).corrupt-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
            let backupURL = fileURL.deletingLastPathComponent().appendingPathComponent(backupName)
            try? FileManager.default.moveItem(at: fileURL, to: backupURL)
            loadFailedWithIOError = false
        }
    }

    private func persistLocked() {
        guard !loadFailedWithIOError else {
            AppLogger.security.error("Skipping trust store overwrite due to prior read failure")
            return
        }
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(records)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            AppLogger.security.error("Failed to persist certificate trust store: \(error.localizedDescription, privacy: .public)")
        }
    }
}
