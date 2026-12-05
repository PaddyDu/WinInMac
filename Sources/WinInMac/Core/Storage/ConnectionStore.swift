import Foundation
import Combine

@MainActor
public final class ConnectionStore: ObservableObject {
    @Published public private(set) var profiles: [ConnectionProfile] = []
    @Published public var lastError: String?

    private let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("WinInMac", isDirectory: true)
            self.fileURL = dir.appendingPathComponent("connections.json")
        }
        load()
    }

    public func load() {
        do {
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                profiles = []
                return
            }
            let data = try Data(contentsOf: fileURL)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            profiles = try decoder.decode([ConnectionProfile].self, from: data)
        } catch {
            AppLogger.session.error("Failed to load connection profiles: \(error.localizedDescription, privacy: .public)")
            if FileManager.default.fileExists(atPath: fileURL.path) {
                let backupURL = fileURL.deletingLastPathComponent()
                    .appendingPathComponent("connections.json.corrupt-\(Int(Date().timeIntervalSince1970))")
                try? FileManager.default.copyItem(at: fileURL, to: backupURL)
            }
            profiles = []
            lastError = "读取连接列表失败：\(error.localizedDescription)"
        }
    }

    public func save() {
        do {
            let dir = fileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(profiles)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            AppLogger.session.error("Failed to save connection profiles: \(error.localizedDescription, privacy: .public)")
            lastError = "保存连接列表失败：\(error.localizedDescription)"
        }
    }

    public func add(_ profile: ConnectionProfile) {
        profiles.append(profile)
        save()
    }

    public func update(_ profile: ConnectionProfile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else {
            return
        }
        profiles[index] = profile
        save()
    }

    public func touchLastConnected(id: UUID, at date: Date = Date()) {
        guard let index = profiles.firstIndex(where: { $0.id == id }) else { return }
        profiles[index].lastConnectedAt = date
        save()
    }

    public func delete(
        _ profile: ConnectionProfile,
        deleteSavedPassword: Bool,
        keychain: KeychainStoring = KeychainStore.shared
    ) {
        profiles.removeAll { $0.id == profile.id }
        save()
        ThumbnailStore.shared.deleteThumbnail(for: profile.id)
        if deleteSavedPassword {
            do {
                try keychain.deletePassword(for: profile.id)
            } catch {
                AppLogger.security.error("Failed to delete keychain item: \(error.localizedDescription, privacy: .public)")
                lastError = "连接已删除，但清理钥匙串密码失败：\(error.localizedDescription)"
            }
        }
    }
}
