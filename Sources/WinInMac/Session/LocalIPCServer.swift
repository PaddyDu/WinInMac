import Darwin
import Foundation

public final class LocalIPCServer: @unchecked Sendable {
    public static let shared = LocalIPCServer()

    private let socketPath: String
    private let lock = NSLock()
    private let acceptQueue = DispatchQueue(label: "io.github.wininmac.ipc.accept", qos: .utility)
    private let workerQueue = DispatchQueue(label: "io.github.wininmac.ipc.worker", qos: .userInitiated, attributes: .concurrent)

    private var listenFD: Int32 = -1
    private var isRunning = false

    public var isListening: Bool {
        lock.lock()
        let running = isRunning
        lock.unlock()
        return running
    }

    public init(socketPath: String = LocalIPCSocketPath.defaultPath()) {
        self.socketPath = socketPath
    }

    public func start() {
        lock.lock()
        guard !isRunning else {
            lock.unlock()
            return
        }

        let dirURL = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dirURL.path)
        } catch {
            lock.unlock()
            AppLogger.cli.error("Failed to create IPC socket directory: \(error.localizedDescription, privacy: .public)")
            return
        }

        guard LocalIPCWire.verifySafeDirectory(dirURL.path) else {
            lock.unlock()
            AppLogger.cli.error("IPC socket directory failed safety check (symlink or owner mismatch).")
            return
        }

        guard LocalIPCWire.verifyOwnedPathOrAbsent(socketPath) else {
            lock.unlock()
            AppLogger.cli.error("IPC socket path is not safe to bind.")
            return
        }

        if FileManager.default.fileExists(atPath: socketPath) {
            if isExistingSocketAlive(path: socketPath) {
                lock.unlock()
                AppLogger.cli.info("Another WinInMac IPC server is already active; skipping bind.")
                return
            }
            unlink(socketPath)
        }

        signal(SIGPIPE, SIG_IGN)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            lock.unlock()
            AppLogger.cli.error("Failed to create IPC listen socket (errno: \(errno, privacy: .public))")
            return
        }

        do {
            var addr = try LocalIPCWire.makeUnixAddress(path: socketPath)
            let bindResult = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bindResult == 0 else {
                Darwin.close(fd)
                lock.unlock()
                AppLogger.cli.error("Failed to bind IPC socket (errno: \(errno, privacy: .public))")
                return
            }

            _ = chmod(socketPath, 0o600)
            guard Darwin.listen(fd, 16) == 0 else {
                Darwin.close(fd)
                unlink(socketPath)
                lock.unlock()
                AppLogger.cli.error("Failed to listen on IPC socket (errno: \(errno, privacy: .public))")
                return
            }

            listenFD = fd
            isRunning = true
            lock.unlock()
            AppLogger.cli.info("Local IPC server listening at \(self.socketPath, privacy: .public)")

            acceptQueue.async { [weak self] in
                self?.acceptLoop(listenFD: fd)
            }
        } catch {
            Darwin.close(fd)
            lock.unlock()
            AppLogger.cli.error("IPC socket setup error: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func stop() {
        lock.lock()
        let fd = listenFD
        let wasRunning = isRunning
        listenFD = -1
        isRunning = false
        lock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        if wasRunning {
            unlink(socketPath)
        }
    }

    private func isExistingSocketAlive(path: String) -> Bool {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        guard var addr = try? LocalIPCWire.makeUnixAddress(path: path) else { return false }
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return res == 0
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            lock.lock()
            let active = isRunning && self.listenFD == listenFD
            lock.unlock()
            if !active { break }

            var clientAddr = sockaddr_un()
            var addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &addrLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }

            workerQueue.async { [weak self] in
                self?.handleClient(fd: clientFD)
            }
        }
    }

    private func handleClient(fd: Int32) {
        defer { Darwin.close(fd) }

        guard LocalIPCWire.verifyPeerUID(fd) else {
            sendResponse(IPCResponse(ok: false, error: "Unauthorized IPC peer UID", errorCode: "unauthorized"), to: fd)
            return
        }

        var tv = timeval(tv_sec: 30, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let request: IPCRequest
        do {
            let line = try LocalIPCWire.readLine(from: fd)
            guard !line.isEmpty else {
                sendResponse(IPCResponse(ok: false, error: "Empty IPC request", errorCode: "bad_request"), to: fd)
                return
            }
            request = try JSONDecoder().decode(IPCRequest.self, from: line)
        } catch {
            sendResponse(IPCResponse(ok: false, error: "Invalid IPC request: \(error.localizedDescription)", errorCode: "bad_request"), to: fd)
            return
        }

        let response = dispatchRequestSync(request)
        sendResponse(response, to: fd)
    }

    private func sendResponse(_ response: IPCResponse, to fd: Int32) {
        let encoder = JSONEncoder()
        guard var data = try? encoder.encode(response) else { return }
        data.append(0x0A)
        try? LocalIPCWire.writeAll(data, to: fd)
    }

    private func dispatchRequestSync(_ request: IPCRequest) -> IPCResponse {
        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var response: IPCResponse = IPCResponse(ok: false, error: "Unknown error", errorCode: "internal")
        }
        let box = Box()

        Task {
            box.response = await handleRequest(request)
            sem.signal()
        }
        sem.wait()
        return box.response
    }

    private func handleRequest(_ request: IPCRequest) async -> IPCResponse {
        switch request.action {
        case .ping:
            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.7"
            return IPCResponse(ok: true, appVersion: version, pid: getpid())

        case .listSessions:
            let summaries = await MainActor.run {
                SessionWindowManager.shared.allActiveSessionSummaries()
            }
            return IPCResponse(ok: true, sessions: summaries)

        case .screenshot:
            return await handleScreenshot(request)

        case .input:
            return await handleInput(request)

        case .railWindows:
            return await handleRailWindows(request)

        case .railLaunch:
            return await handleRailLaunch(request)

        case .railExec:
            return await handleRailExec(request)

        case .disconnect:
            return await handleDisconnect(request)
        }
    }

    private enum ActiveControllerLookup {
        case found(controller: RDPSessionController, mode: ActiveSessionMode)
        case error(IPCResponse)
    }

    private enum SharePathLookup {
        case path(String)
        case error(IPCResponse)
    }

    private func resolveActiveController(profileIDString: String?) async -> ActiveControllerLookup {
        await MainActor.run {
            let manager = SessionWindowManager.shared
            if let raw = profileIDString?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                guard let uuid = UUID(uuidString: raw) else {
                    return .error(IPCResponse(ok: false, error: "无效的 profileID: \(raw)", errorCode: "bad_request"))
                }
                guard let pair = manager.activeSessionController(for: uuid) else {
                    return .error(IPCResponse(ok: false, error: "目标主机当前没有活跃的 GUI 会话", errorCode: "no_active_session"))
                }
                return .found(controller: pair.controller, mode: pair.mode)
            }
            if let focused = manager.focusedSessionController {
                let mode: ActiveSessionMode = focused.launchMode.isRemoteApp ? .remoteApp : .desktop
                return .found(controller: focused, mode: mode)
            }
            return .error(IPCResponse(ok: false, error: "请指定目标主机或先激活一个会话", errorCode: "no_active_session"))
        }
    }

    private func handleScreenshot(_ request: IPCRequest) async -> IPCResponse {
        switch await resolveActiveController(profileIDString: request.profileID) {
        case .error(let err):
            return err
        case .found(let controller, _):
            return await MainActor.run {
                guard controller.sessionState.isConnected else {
                    return IPCResponse(ok: false, error: "会话尚未连接就绪", errorCode: "not_connected")
                }
                guard let snapshot = controller.capturePNGSnapshot(maxWidth: request.maxWidth) else {
                    return IPCResponse(ok: false, error: "当前会话帧缓冲不可用", errorCode: "framebuffer_unavailable")
                }
                CLIAuditLogger.record(
                    action: "screenshot",
                    target: controller.profile.displayName,
                    transport: "ipc-active-session",
                    command: "\(snapshot.width)x\(snapshot.height)",
                    exitCode: 0,
                    durationMs: 0
                )
                return IPCResponse(
                    ok: true,
                    screenshot: IPCScreenshotPayload(
                        pngBase64: snapshot.pngData.base64EncodedString(),
                        width: snapshot.width,
                        height: snapshot.height,
                        originalWidth: snapshot.originalWidth,
                        originalHeight: snapshot.originalHeight
                    )
                )
            }
        }
    }

    private func handleInput(_ request: IPCRequest) async -> IPCResponse {
        let steps = request.steps ?? []
        guard !steps.isEmpty else {
            return IPCResponse(ok: false, error: "缺少输入步骤", errorCode: "bad_request")
        }

        let controller: RDPSessionController
        switch await resolveActiveController(profileIDString: request.profileID) {
        case .error(let err):
            return err
        case .found(let resolvedController, _):
            controller = resolvedController
        }

        let isConnected = await MainActor.run { controller.sessionState.isConnected }
        guard isConnected else {
            return IPCResponse(ok: false, error: "会话尚未连接就绪", errorCode: "not_connected")
        }

        for step in steps {
            do {
                try await applyInputStep(step, on: controller)
            } catch {
                return IPCResponse(ok: false, error: error.localizedDescription, errorCode: "bad_request")
            }
        }

        let targetLabel = await MainActor.run { controller.profile.displayName }
        let stepSummary = steps.map { step in
            switch step.kind {
            case .type: return "type(\(step.text?.count ?? 0) chars)"
            case .key: return "key(\(step.keyCombo ?? ""))"
            case .click, .doubleClick, .rightClick, .move: return "\(step.kind.rawValue)(\(step.x ?? 0),\(step.y ?? 0))"
            case .drag: return "drag(\(step.x ?? 0),\(step.y ?? 0)->\(step.toX ?? 0),\(step.toY ?? 0))"
            case .scroll: return "scroll(\(step.delta ?? 0))"
            case .sleep: return "sleep(\(step.milliseconds ?? 0)ms)"
            }
        }.joined(separator: ",")
        CLIAuditLogger.record(
            action: "input",
            target: targetLabel,
            transport: "ipc-active-session",
            command: stepSummary,
            exitCode: 0,
            durationMs: 0
        )

        if request.screenshotAfter == true {
            try? await Task.sleep(nanoseconds: 300_000_000)
            return await MainActor.run {
                guard let snapshot = controller.capturePNGSnapshot(maxWidth: request.maxWidth) else {
                    return IPCResponse(ok: false, error: "输入已发送，但截屏失败", errorCode: "framebuffer_unavailable")
                }
                return IPCResponse(
                    ok: true,
                    screenshot: IPCScreenshotPayload(
                        pngBase64: snapshot.pngData.base64EncodedString(),
                        width: snapshot.width,
                        height: snapshot.height,
                        originalWidth: snapshot.originalWidth,
                        originalHeight: snapshot.originalHeight
                    )
                )
            }
        }

        return IPCResponse(ok: true)
    }

    private func applyInputStep(_ step: IPCInputStep, on controller: RDPSessionController) async throws {
        switch step.kind {
        case .move:
            let x = UInt16(clamping: step.x ?? 0)
            let y = UInt16(clamping: step.y ?? 0)
            await MainActor.run {
                controller.sendMouse(flags: 0x0800, x: x, y: y)
            }
            try? await Task.sleep(nanoseconds: 25_000_000)

        case .click:
            let x = UInt16(clamping: step.x ?? 0)
            let y = UInt16(clamping: step.y ?? 0)
            await MainActor.run {
                controller.sendMouse(flags: 0x0800, x: x, y: y)
                controller.sendMouse(flags: 0x8000 | 0x1000, x: x, y: y)
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
            await MainActor.run {
                controller.sendMouse(flags: 0x1000, x: x, y: y)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)

        case .doubleClick:
            let x = UInt16(clamping: step.x ?? 0)
            let y = UInt16(clamping: step.y ?? 0)
            await MainActor.run {
                controller.sendMouse(flags: 0x0800, x: x, y: y)
            }
            for _ in 0..<2 {
                await MainActor.run {
                    controller.sendMouse(flags: 0x8000 | 0x1000, x: x, y: y)
                }
                try? await Task.sleep(nanoseconds: 25_000_000)
                await MainActor.run {
                    controller.sendMouse(flags: 0x1000, x: x, y: y)
                }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }

        case .rightClick:
            let x = UInt16(clamping: step.x ?? 0)
            let y = UInt16(clamping: step.y ?? 0)
            await MainActor.run {
                controller.sendMouse(flags: 0x0800, x: x, y: y)
                controller.sendMouse(flags: 0x8000 | 0x2000, x: x, y: y)
            }
            try? await Task.sleep(nanoseconds: 30_000_000)
            await MainActor.run {
                controller.sendMouse(flags: 0x2000, x: x, y: y)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)

        case .drag:
            let x1 = UInt16(clamping: step.x ?? 0)
            let y1 = UInt16(clamping: step.y ?? 0)
            let x2 = UInt16(clamping: step.toX ?? Int(x1))
            let y2 = UInt16(clamping: step.toY ?? Int(y1))
            await MainActor.run {
                controller.sendMouse(flags: 0x0800, x: x1, y: y1)
                controller.sendMouse(flags: 0x8000 | 0x1000, x: x1, y: y1)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
            await MainActor.run {
                controller.sendMouse(flags: 0x0800, x: x2, y: y2)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
            await MainActor.run {
                controller.sendMouse(flags: 0x1000, x: x2, y: y2)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)

        case .scroll:
            let x = UInt16(clamping: step.x ?? 0)
            let y = UInt16(clamping: step.y ?? 0)
            let delta = step.delta ?? -120
            let mag = min(abs(delta), 0x00FF)
            var flags: UInt16 = 0x0200 | UInt16(mag & 0x00FF)
            if delta < 0 {
                flags |= 0x0100
            }
            let wheelFlags = flags
            await MainActor.run {
                controller.sendWheel(flags: wheelFlags, x: x, y: y)
            }
            try? await Task.sleep(nanoseconds: 40_000_000)

        case .key:
            let events = try KeyComboParser.parse(step.keyCombo ?? "")
            await MainActor.run {
                controller.sendScancodeEvents(events)
            }
            try? await Task.sleep(nanoseconds: 40_000_000)

        case .type:
            let text = step.text ?? ""
            await MainActor.run {
                controller.sendUnicodeText(text)
            }
            try? await Task.sleep(nanoseconds: 50_000_000)

        case .sleep:
            let ms = max(0, min(step.milliseconds ?? 250, 30_000))
            try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000)
        }
    }

    private func handleRailWindows(_ request: IPCRequest) async -> IPCResponse {
        switch await resolveActiveController(profileIDString: request.profileID) {
        case .error(let err):
            return err
        case .found(let controller, let mode):
            return await MainActor.run {
                guard mode == .remoteApp else {
                    return IPCResponse(ok: false, error: "当前会话处于桌面模式，非 RemoteApp 模式", errorCode: "not_rail_mode")
                }
                let items = controller.railWindows.values
                    .sorted { $0.windowId < $1.windowId }
                    .map { w in
                        IPCRailWindowSummary(
                            windowId: w.windowId,
                            title: w.title,
                            x: Int(w.windowOffsetX),
                            y: Int(w.windowOffsetY),
                            width: Int(w.windowWidth),
                            height: Int(w.windowHeight),
                            isMinimized: w.isMinimized
                        )
                    }
                return IPCResponse(ok: true, railWindows: items)
            }
        }
    }

    private func handleRailLaunch(_ request: IPCRequest) async -> IPCResponse {
        guard let program = request.program?.trimmingCharacters(in: .whitespacesAndNewlines),
              !program.isEmpty else {
            return IPCResponse(ok: false, error: "缺少启动程序路径", errorCode: "bad_request")
        }
        switch await resolveActiveController(profileIDString: request.profileID) {
        case .error(let err):
            return err
        case .found(let controller, let mode):
            return await MainActor.run {
                guard mode == .remoteApp, controller.sessionState.isConnected, controller.railReady else {
                    return IPCResponse(ok: false, error: "当前 RemoteApp 会话未就绪", errorCode: "not_rail_mode")
                }
                let app = RemoteAppDefinition(
                    name: program,
                    program: program,
                    arguments: request.arguments ?? "",
                    workingDirectory: request.workingDirectory ?? ""
                )
                controller.executeRemoteApp(app)
                CLIAuditLogger.record(
                    action: "rail-launch",
                    target: controller.profile.displayName,
                    transport: "ipc-rail",
                    command: program,
                    exitCode: 0,
                    durationMs: 0
                )
                return IPCResponse(ok: true)
            }
        }
    }

    private func handleRailExec(_ request: IPCRequest) async -> IPCResponse {
        guard let script = request.script, !script.isEmpty else {
            return IPCResponse(ok: false, error: "缺少执行脚本", errorCode: "bad_request")
        }
        let controller: RDPSessionController
        let sharedPath: String
        let targetLabel: String
        switch await resolveActiveController(profileIDString: request.profileID) {
        case .error(let err):
            return err
        case .found(let resolvedController, let mode):
            controller = resolvedController
            targetLabel = await MainActor.run { controller.profile.displayName }
            let safety = CommandSafetyGuard.evaluate(script)
            if safety.isDangerous && request.allowDangerous != true {
                CLIAuditLogger.record(
                    action: "exec",
                    target: targetLabel,
                    transport: "blocked",
                    command: script,
                    exitCode: 4,
                    durationMs: 0,
                    blocked: true
                )
                return IPCResponse(
                    ok: false,
                    error: "安全护栏已拦截高危命令（命中规则：\(safety.matchedRules.joined(separator: ", "))）。如确认执行，请显式传入 allowDangerous。",
                    errorCode: "safety_blocked"
                )
            }
            let checkResult: SharePathLookup = await MainActor.run {
                guard mode == .remoteApp,
                      controller.sessionState.isConnected,
                      controller.railReady else {
                    return .error(IPCResponse(ok: false, error: "当前会话不是已就绪的 RemoteApp 会话", errorCode: "not_rail_ready"))
                }
                let rawShare = controller.profile.sharedFolderPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !rawShare.isEmpty, FileManager.default.fileExists(atPath: rawShare) else {
                    return .error(IPCResponse(ok: false, error: "当前 RemoteApp 会话未挂载 Mac 共享文件夹，无法复用共享通道", errorCode: "no_shared_folder"))
                }
                return .path(rawShare)
            }
            switch checkResult {
            case .error(let err):
                return err
            case .path(let path):
                sharedPath = path
            }
        }

        let start = Date()
        let subName = ".wininmac-cli-\(UUID().uuidString)"
        let exchangeURL = URL(fileURLWithPath: sharedPath).appendingPathComponent(subName, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: exchangeURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return IPCResponse(ok: false, error: "创建临时交换目录失败：\(error.localizedDescription)", errorCode: "io_error")
        }
        defer {
            try? FileManager.default.removeItem(at: exchangeURL)
        }

        let shareName = RDPSessionController.sanitizedDriveShareName(for: sharedPath)
        let remoteExchange = "\\\\tsclient\\\(shareName)\\\(subName)"
        let bundle = PowerShellCommandBuilder.buildRAILWrapperScript(
            userScript: script,
            shell: request.shell ?? .powershell,
            workingDirectory: request.workingDirectory,
            remoteExchangeDir: remoteExchange
        )
        do {
            try bundle.scriptFileData.write(to: exchangeURL.appendingPathComponent("run.ps1"), options: .atomic)
        } catch {
            return IPCResponse(ok: false, error: "写入临时脚本失败：\(error.localizedDescription)", errorCode: "io_error")
        }

        let railArgs = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -EncodedCommand \(bundle.bootstrapEncodedCommand)"
        await MainActor.run {
            let app = RemoteAppDefinition(
                name: "WinInMac CLI Runner",
                program: #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#,
                arguments: railArgs
            )
            controller.executeRemoteApp(app)
        }

        let timeout = max(5, request.timeoutSeconds ?? 30)
        let deadline = Date().addingTimeInterval(TimeInterval(timeout))
        let doneURL = exchangeURL.appendingPathComponent("done.flag")

        while Date() < deadline {
            if FileManager.default.fileExists(atPath: doneURL.path) {
                let stdout = PowerShellCommandBuilder.readCappedUTF8File(at: exchangeURL.appendingPathComponent("stdout.txt"))
                let stderr = PowerShellCommandBuilder.readCappedUTF8File(at: exchangeURL.appendingPathComponent("stderr.txt"))
                let exitStr = (try? String(contentsOf: exchangeURL.appendingPathComponent("exitcode.txt"), encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
                let exitCode = Int32(exitStr) ?? 0
                let durationMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
                CLIAuditLogger.record(
                    action: "exec",
                    target: targetLabel,
                    transport: "rdp-rail-ipc",
                    command: script,
                    exitCode: exitCode,
                    durationMs: durationMs
                )
                return IPCResponse(
                    ok: true,
                    execResult: CLIExecResult(
                        exitCode: exitCode,
                        stdout: stdout,
                        stderr: stderr,
                        transport: "rdp-rail-ipc",
                        durationMs: durationMs,
                        timedOut: false
                    )
                )
            }

            let stateError: String? = await MainActor.run {
                if !controller.sessionState.isConnected {
                    return "RemoteApp 会话已断开"
                }
                if let execErr = controller.railExecError {
                    return execErr.message
                }
                return nil
            }
            if let stateError {
                return IPCResponse(ok: false, error: stateError, errorCode: "rail_exec_failed")
            }

            try? await Task.sleep(nanoseconds: 100_000_000)
        }

        return IPCResponse(ok: false, error: "复用 RemoteApp 会话执行超时（\(timeout)s）", errorCode: "timeout")
    }

    private func handleDisconnect(_ request: IPCRequest) async -> IPCResponse {
        switch await resolveActiveController(profileIDString: request.profileID) {
        case .error(let err):
            return err
        case .found(let controller, _):
            await MainActor.run {
                SessionWindowManager.shared.disconnect(for: controller.profile.id)
            }
            return IPCResponse(ok: true)
        }
    }
}
