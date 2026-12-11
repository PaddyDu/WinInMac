import Foundation

public enum ProfileResolutionError: Error, LocalizedError, Equatable {
    case emptyTarget
    case notFound(String)
    case ambiguous(String, matches: [String])

    public var errorDescription: String? {
        switch self {
        case .emptyTarget:
            return "目标主机不能为空。"
        case .notFound(let target):
            return "未找到匹配的连接配置：\(target)"
        case .ambiguous(let target, let matches):
            return "目标「\(target)」匹配到多个连接：\(matches.joined(separator: ", "))，请使用更精确的名称或 UUID。"
        }
    }
}

public enum ProfileResolver {
    public static func resolve(target: String, in profiles: [ConnectionProfile]) throws -> ConnectionProfile {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ProfileResolutionError.emptyTarget
        }

        if let uuid = UUID(uuidString: trimmed) {
            if let match = profiles.first(where: { $0.id == uuid }) {
                return match
            }
            throw ProfileResolutionError.notFound(trimmed)
        }

        let lower = trimmed.lowercased()

        // 1. Exact name match (case-insensitive)
        let exactNames = profiles.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lower
        }
        if exactNames.count == 1 {
            return exactNames[0]
        }
        if exactNames.count > 1 {
            throw ProfileResolutionError.ambiguous(trimmed, matches: exactNames.map { "\($0.displayName) (\($0.id.uuidString.prefix(8)))" })
        }

        // 2. Exact host or hostDisplay match (case-insensitive)
        let exactHosts = profiles.filter {
            $0.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == lower ||
            $0.hostDisplay.lowercased() == lower
        }
        if exactHosts.count == 1 {
            return exactHosts[0]
        }
        if exactHosts.count > 1 {
            throw ProfileResolutionError.ambiguous(trimmed, matches: exactHosts.map { "\($0.displayName) (\($0.hostDisplay))" })
        }

        // 3. Unique prefix match on name or host
        let prefixMatches = profiles.filter {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix(lower) ||
            $0.host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix(lower)
        }
        if prefixMatches.count == 1 {
            return prefixMatches[0]
        }
        if prefixMatches.count > 1 {
            throw ProfileResolutionError.ambiguous(trimmed, matches: prefixMatches.map(\.displayName))
        }

        throw ProfileResolutionError.notFound(trimmed)
    }
}
