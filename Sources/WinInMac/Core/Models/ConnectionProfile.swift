import Foundation

public struct WindowFrameRect: Codable, Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct ConnectionProfile: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: Int
    public var username: String
    public var savePassword: Bool
    public var clipboardEnabled: Bool
    public var shortcutMappingEnabled: Bool
    public var retinaEnabled: Bool
    public var audioEnabled: Bool
    public var sharedFolderPath: String?
    public var savedWindowFrame: WindowFrameRect?
    public var lastConnectedAt: Date?
    public var savedRemoteApps: [RemoteAppDefinition]
    public var sshEnabled: Bool
    public var sshHost: String?
    public var sshPort: Int
    public var sshUsername: String?
    public var sshIdentityFile: String?
    public var sshCertificateFile: String?
    public var allowHeadlessRDPFallback: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case host
        case port
        case username
        case savePassword
        case clipboardEnabled
        case shortcutMappingEnabled
        case retinaEnabled
        case audioEnabled
        case sharedFolderPath
        case savedWindowFrame
        case lastConnectedAt
        case savedRemoteApps
        case sshEnabled
        case sshHost
        case sshPort
        case sshUsername
        case sshIdentityFile
        case sshCertificateFile
        case allowHeadlessRDPFallback
    }

    public init(
        id: UUID = UUID(),
        name: String,
        host: String,
        port: Int = 3389,
        username: String,
        savePassword: Bool = false,
        clipboardEnabled: Bool = true,
        shortcutMappingEnabled: Bool = true,
        retinaEnabled: Bool = true,
        audioEnabled: Bool = true,
        sharedFolderPath: String? = nil,
        savedWindowFrame: WindowFrameRect? = nil,
        lastConnectedAt: Date? = nil,
        savedRemoteApps: [RemoteAppDefinition] = [],
        sshEnabled: Bool = true,
        sshHost: String? = nil,
        sshPort: Int = 22,
        sshUsername: String? = nil,
        sshIdentityFile: String? = nil,
        sshCertificateFile: String? = nil,
        allowHeadlessRDPFallback: Bool = true
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.username = username
        self.savePassword = savePassword
        self.clipboardEnabled = clipboardEnabled
        self.shortcutMappingEnabled = shortcutMappingEnabled
        self.retinaEnabled = retinaEnabled
        self.audioEnabled = audioEnabled
        self.sharedFolderPath = sharedFolderPath
        self.savedWindowFrame = savedWindowFrame
        self.lastConnectedAt = lastConnectedAt
        self.savedRemoteApps = savedRemoteApps
        self.sshEnabled = sshEnabled
        self.sshHost = sshHost
        self.sshPort = sshPort
        self.sshUsername = sshUsername
        self.sshIdentityFile = sshIdentityFile
        self.sshCertificateFile = sshCertificateFile
        self.allowHeadlessRDPFallback = allowHeadlessRDPFallback
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        host = try c.decode(String.self, forKey: .host)
        port = try c.decode(Int.self, forKey: .port)
        username = try c.decode(String.self, forKey: .username)
        savePassword = try c.decode(Bool.self, forKey: .savePassword)
        clipboardEnabled = try c.decode(Bool.self, forKey: .clipboardEnabled)
        shortcutMappingEnabled = try c.decode(Bool.self, forKey: .shortcutMappingEnabled)
        retinaEnabled = try c.decode(Bool.self, forKey: .retinaEnabled)
        audioEnabled = try c.decodeIfPresent(Bool.self, forKey: .audioEnabled) ?? true
        sharedFolderPath = try c.decodeIfPresent(String.self, forKey: .sharedFolderPath)
        savedWindowFrame = try c.decodeIfPresent(WindowFrameRect.self, forKey: .savedWindowFrame)
        lastConnectedAt = try c.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
        savedRemoteApps = try c.decodeIfPresent([RemoteAppDefinition].self, forKey: .savedRemoteApps) ?? []
        sshEnabled = try c.decodeIfPresent(Bool.self, forKey: .sshEnabled) ?? true
        sshHost = try c.decodeIfPresent(String.self, forKey: .sshHost)
        sshPort = try c.decodeIfPresent(Int.self, forKey: .sshPort) ?? 22
        sshUsername = try c.decodeIfPresent(String.self, forKey: .sshUsername)
        sshIdentityFile = try c.decodeIfPresent(String.self, forKey: .sshIdentityFile)
        sshCertificateFile = try c.decodeIfPresent(String.self, forKey: .sshCertificateFile)
        allowHeadlessRDPFallback = try c.decodeIfPresent(Bool.self, forKey: .allowHeadlessRDPFallback) ?? true
    }

    public var sharedFolderDisplayName: String? {
        guard let sharedFolderPath = sharedFolderPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sharedFolderPath.isEmpty else {
            return nil
        }
        let name = URL(fileURLWithPath: sharedFolderPath).lastPathComponent
        return name.isEmpty ? sharedFolderPath : name
    }

    public var hostDisplay: String {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard port != 3389 else { return trimmedHost }
        if trimmedHost.contains(":") && !trimmedHost.hasPrefix("[") {
            return "[\(trimmedHost)]:\(port)"
        }
        return "\(trimmedHost):\(port)"
    }

    public var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? hostDisplay : trimmed
    }

    public var parsedDomainAndUser: (domain: String, user: String) {
        let trimmed = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slashIdx = trimmed.firstIndex(of: "\\") {
            let domain = String(trimmed[..<slashIdx])
            let user = String(trimmed[trimmed.index(after: slashIdx)...])
            return (domain, user)
        }
        return ("", trimmed)
    }

    public var effectiveSSHHost: String {
        if let sshHost = sshHost?.trimmingCharacters(in: .whitespacesAndNewlines), !sshHost.isEmpty {
            return sshHost
        }
        return host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public var effectiveSSHUsername: String {
        if let sshUsername = sshUsername?.trimmingCharacters(in: .whitespacesAndNewlines), !sshUsername.isEmpty {
            return sshUsername
        }
        return parsedDomainAndUser.user
    }

    public var effectiveSSHIdentityFile: String? {
        guard let sshIdentityFile = sshIdentityFile?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sshIdentityFile.isEmpty else {
            return nil
        }
        return (sshIdentityFile as NSString).expandingTildeInPath
    }

    public var effectiveSSHCertificateFile: String? {
        guard let sshCertificateFile = sshCertificateFile?.trimmingCharacters(in: .whitespacesAndNewlines),
              !sshCertificateFile.isEmpty else {
            return nil
        }
        return (sshCertificateFile as NSString).expandingTildeInPath
    }

    public var isValid: Bool {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmedHost.isEmpty && !parsedDomainAndUser.user.isEmpty && (1...65535).contains(port)
    }

    public mutating func recordRemoteAppLaunch(
        _ app: RemoteAppDefinition,
        at date: Date = Date(),
        maxCount: Int = 12
    ) {
        let targetKey = app.stableAppKey
        let targetArgs = app.arguments.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        var merged = app
        if let existingIdx = savedRemoteApps.firstIndex(where: {
            $0.stableAppKey == targetKey &&
                $0.arguments.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == targetArgs
        }) {
            let existing = savedRemoteApps.remove(at: existingIdx)
            if merged.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                merged.name = existing.name
            }
            if merged.symbolName == "macwindow" && existing.symbolName != "macwindow" {
                merged.symbolName = existing.symbolName
            }
        }

        merged.lastLaunchedAt = date
        savedRemoteApps.insert(merged, at: 0)
        if savedRemoteApps.count > max(1, maxCount) {
            savedRemoteApps = Array(savedRemoteApps.prefix(max(1, maxCount)))
        }
    }

    public var quickLaunchRemoteApps: [RemoteAppDefinition] {
        let sortedRecent = savedRemoteApps.enumerated().sorted { lhs, rhs in
            let lDate = lhs.element.lastLaunchedAt ?? .distantPast
            let rDate = rhs.element.lastLaunchedAt ?? .distantPast
            if lDate != rDate {
                return lDate > rDate
            }
            return lhs.offset < rhs.offset
        }.map(\.element)

        var seen: Set<String> = []
        var result: [RemoteAppDefinition] = []
        for item in sortedRecent {
            let sig = "\(item.stableAppKey)::\(item.arguments.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
            if seen.insert(sig).inserted {
                result.append(item)
            }
        }
        for preset in RemoteAppDefinition.builtInPresets {
            let sig = "\(preset.stableAppKey)::"
            if seen.insert(sig).inserted {
                result.append(preset)
            }
        }
        return result
    }
}
