import Darwin
import Foundation

public enum LocalIPCSocketPath {
    public static func defaultPath() -> String {
        if let override = ProcessInfo.processInfo.environment["WININMAC_IPC_SOCKET"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return override
        }
        if let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let candidate = cachesDir
                .appendingPathComponent("WinInMac", isDirectory: true)
                .appendingPathComponent("ipc.sock")
                .path
            if candidate.utf8.count < 96 {
                return candidate
            }
        }
        let dir = "/tmp/wininmac-\(getuid())"
        return "\(dir)/ipc.sock"
    }
}

public enum IPCAction: String, Codable, Sendable {
    case ping
    case listSessions
    case screenshot
    case input
    case railWindows
    case railLaunch
    case railExec
    case disconnect
}

public struct IPCInputStep: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case click
        case doubleClick
        case rightClick
        case move
        case drag
        case scroll
        case key
        case type
        case sleep
    }

    public var kind: Kind
    public var x: Int?
    public var y: Int?
    public var toX: Int?
    public var toY: Int?
    public var delta: Int?
    public var keyCombo: String?
    public var text: String?
    public var milliseconds: Int?

    public init(
        kind: Kind,
        x: Int? = nil,
        y: Int? = nil,
        toX: Int? = nil,
        toY: Int? = nil,
        delta: Int? = nil,
        keyCombo: String? = nil,
        text: String? = nil,
        milliseconds: Int? = nil
    ) {
        self.kind = kind
        self.x = x
        self.y = y
        self.toX = toX
        self.toY = toY
        self.delta = delta
        self.keyCombo = keyCombo
        self.text = text
        self.milliseconds = milliseconds
    }
}

public struct IPCRequest: Codable, Sendable {
    public var action: IPCAction
    public var profileID: String?
    public var maxWidth: Int?
    public var steps: [IPCInputStep]?
    public var screenshotAfter: Bool?
    public var program: String?
    public var arguments: String?
    public var workingDirectory: String?
    public var script: String?
    public var shell: RemoteShellKind?
    public var timeoutSeconds: Int?
    public var allowDangerous: Bool?

    public init(
        action: IPCAction,
        profileID: String? = nil,
        maxWidth: Int? = nil,
        steps: [IPCInputStep]? = nil,
        screenshotAfter: Bool? = nil,
        program: String? = nil,
        arguments: String? = nil,
        workingDirectory: String? = nil,
        script: String? = nil,
        shell: RemoteShellKind? = nil,
        timeoutSeconds: Int? = nil,
        allowDangerous: Bool? = nil
    ) {
        self.action = action
        self.profileID = profileID
        self.maxWidth = maxWidth
        self.steps = steps
        self.screenshotAfter = screenshotAfter
        self.program = program
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.script = script
        self.shell = shell
        self.timeoutSeconds = timeoutSeconds
        self.allowDangerous = allowDangerous
    }
}

public struct IPCSessionSummary: Codable, Equatable, Sendable {
    public let profileID: String
    public let name: String
    public let host: String
    public let mode: String
    public let state: String
    public let remoteWidth: Int
    public let remoteHeight: Int
    public let railReady: Bool
    public let hasSharedFolder: Bool

    public init(
        profileID: String,
        name: String,
        host: String,
        mode: String,
        state: String,
        remoteWidth: Int,
        remoteHeight: Int,
        railReady: Bool,
        hasSharedFolder: Bool
    ) {
        self.profileID = profileID
        self.name = name
        self.host = host
        self.mode = mode
        self.state = state
        self.remoteWidth = remoteWidth
        self.remoteHeight = remoteHeight
        self.railReady = railReady
        self.hasSharedFolder = hasSharedFolder
    }
}

public struct IPCRailWindowSummary: Codable, Equatable, Sendable {
    public let windowId: UInt32
    public let title: String
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    public let isMinimized: Bool

    public init(
        windowId: UInt32,
        title: String,
        x: Int,
        y: Int,
        width: Int,
        height: Int,
        isMinimized: Bool
    ) {
        self.windowId = windowId
        self.title = title
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.isMinimized = isMinimized
    }
}

public struct IPCScreenshotPayload: Codable, Equatable, Sendable {
    public let pngBase64: String
    public let width: Int
    public let height: Int
    public let originalWidth: Int
    public let originalHeight: Int

    public init(pngBase64: String, width: Int, height: Int, originalWidth: Int, originalHeight: Int) {
        self.pngBase64 = pngBase64
        self.width = width
        self.height = height
        self.originalWidth = originalWidth
        self.originalHeight = originalHeight
    }
}

public struct IPCResponse: Codable, Sendable {
    public var ok: Bool
    public var error: String?
    public var errorCode: String?
    public var appVersion: String?
    public var pid: Int32?
    public var sessions: [IPCSessionSummary]?
    public var screenshot: IPCScreenshotPayload?
    public var railWindows: [IPCRailWindowSummary]?
    public var execResult: CLIExecResult?

    public init(
        ok: Bool,
        error: String? = nil,
        errorCode: String? = nil,
        appVersion: String? = nil,
        pid: Int32? = nil,
        sessions: [IPCSessionSummary]? = nil,
        screenshot: IPCScreenshotPayload? = nil,
        railWindows: [IPCRailWindowSummary]? = nil,
        execResult: CLIExecResult? = nil
    ) {
        self.ok = ok
        self.error = error
        self.errorCode = errorCode
        self.appVersion = appVersion
        self.pid = pid
        self.sessions = sessions
        self.screenshot = screenshot
        self.railWindows = railWindows
        self.execResult = execResult
    }
}

public enum LocalIPCError: Error, LocalizedError, Equatable {
    case socketUnavailable(String)
    case protocolError(String)

    public var errorDescription: String? {
        switch self {
        case .socketUnavailable(let msg), .protocolError(let msg):
            return msg
        }
    }
}

public enum LocalIPCWire {
    public static let maxMessageBytes = 16 * 1024 * 1024

    public static func verifyPeerUID(_ fd: Int32) -> Bool {
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0 else {
            return false
        }
        return euid == getuid()
    }

    public static func verifySafeDirectory(_ path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return false
        }
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        return isDir && st.st_uid == getuid()
    }

    public static func verifyOwnedPathOrAbsent(_ path: String) -> Bool {
        var st = stat()
        if lstat(path, &st) != 0 {
            return errno == ENOENT
        }
        let kind = st.st_mode & S_IFMT
        guard kind == S_IFSOCK || kind == S_IFREG else {
            return false
        }
        return st.st_uid == getuid()
    }

    public static func makeUnixAddress(path: String) throws -> sockaddr_un {
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard utf8.count < maxLen else {
            throw LocalIPCError.protocolError("IPC socket 路径过长（超过 \(maxLen - 1) 字节）：\(path)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for (idx, byte) in utf8.enumerated() {
                buf[idx] = byte
            }
        }
        return addr
    }

    public static func readLine(from fd: Int32, maxBytes: Int = maxMessageBytes) throws -> Data {
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while result.count < maxBytes {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                if errno == EINTR { continue }
                throw LocalIPCError.protocolError("读取 IPC 数据失败 (errno: \(errno))")
            }
            if n == 0 {
                break
            }
            if let newlineIdx = buffer[0..<n].firstIndex(of: 0x0A) {
                result.append(contentsOf: buffer[0..<newlineIdx])
                return result
            }
            result.append(contentsOf: buffer[0..<n])
        }
        if result.count >= maxBytes {
            throw LocalIPCError.protocolError("IPC 消息超过最大限制 \(maxBytes) 字节")
        }
        return result
    }

    public static func writeAll(_ data: Data, to fd: Int32) throws {
        var offset = 0
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            while offset < data.count {
                let written = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw LocalIPCError.protocolError("写入 IPC 数据失败 (errno: \(errno))")
                }
                offset += written
            }
        }
    }
}

public enum LocalIPCClient {
    public static func send(
        _ request: IPCRequest,
        socketPath: String = LocalIPCSocketPath.defaultPath(),
        timeoutSeconds: TimeInterval = 15
    ) throws -> IPCResponse {
        let dirPath = URL(fileURLWithPath: socketPath).deletingLastPathComponent().path
        guard LocalIPCWire.verifySafeDirectory(dirPath) else {
            throw LocalIPCError.socketUnavailable("IPC socket 目录不存在、为符号链接或属主不匹配：\(dirPath)")
        }

        signal(SIGPIPE, SIG_IGN)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw LocalIPCError.socketUnavailable("无法创建 Unix socket (errno: \(errno))")
        }
        defer { Darwin.close(fd) }

        var tv = timeval(
            tv_sec: Int(max(1, timeoutSeconds)),
            tv_usec: Int32((timeoutSeconds.truncatingRemainder(dividingBy: 1)) * 1_000_000)
        )
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = try LocalIPCWire.makeUnixAddress(path: socketPath)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else {
            throw LocalIPCError.socketUnavailable("WinInMac GUI 未运行或 IPC 未就绪 (errno: \(errno))")
        }
        guard LocalIPCWire.verifyPeerUID(fd) else {
            throw LocalIPCError.socketUnavailable("IPC 服务端属主校验失败，已拒绝连接")
        }

        let encoder = JSONEncoder()
        var payload = try encoder.encode(request)
        payload.append(0x0A)
        try LocalIPCWire.writeAll(payload, to: fd)

        let line = try LocalIPCWire.readLine(from: fd)
        guard !line.isEmpty else {
            throw LocalIPCError.protocolError("IPC 返回空响应")
        }
        return try JSONDecoder().decode(IPCResponse.self, from: line)
    }
}
