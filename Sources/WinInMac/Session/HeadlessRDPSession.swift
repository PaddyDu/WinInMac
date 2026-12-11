import Foundation
import RDPBridge

public enum HeadlessRDPError: Error, LocalizedError {
    case authenticationFailed(String)
    case certificateUntrusted(String)
    case railNotAllowed(String)
    case railExecFailed(UInt16, UInt32, String)
    case connectionFailed(String)
    case timedOut(String)
    case framebufferUnavailable

    public var errorDescription: String? {
        switch self {
        case .authenticationFailed(let msg):
            return msg
        case .certificateUntrusted(let msg):
            return msg
        case .railNotAllowed(let msg):
            return msg
        case .railExecFailed(let code, let raw, let exe):
            return "RemoteApp 启动失败 (code=\(code), raw=\(raw), program=\(exe))"
        case .connectionFailed(let msg):
            return msg
        case .timedOut(let msg):
            return msg
        case .framebufferUnavailable:
            return "远端帧缓冲不可用。"
        }
    }
}

public enum HeadlessRDPSession {
    private final class StateBox: @unchecked Sendable {
        let lock = NSLock()
        let eventSem = DispatchSemaphore(value: 0)
        let trustUnknownCert: Bool
        let trustChangedCert: Bool

        var connected = false
        var railReady = false
        var hasFrame = false
        var disconnected = false
        var authFailed = false
        var certRejected = false
        var certErrorMessage: String?
        var disconnectMessage: String?
        var railExecResult: (execResult: UInt16, rawResult: UInt32, exeOrFile: String)?

        init(trustUnknownCert: Bool, trustChangedCert: Bool) {
            self.trustUnknownCert = trustUnknownCert
            self.trustChangedCert = trustChangedCert
        }

        func signal() {
            eventSem.signal()
        }
    }

    public static func executePowerShell(
        profile: ConnectionProfile,
        password: String,
        script: String,
        shell: RemoteShellKind = .powershell,
        workingDirectory: String? = nil,
        timeoutSeconds: Int = 30,
        trustUnknownCert: Bool = false,
        trustChangedCert: Bool = false
    ) throws -> CLIExecResult {
        let start = Date()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-exec-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: tempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        defer {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let shareName = "WIMCLI"
        let bundle = PowerShellCommandBuilder.buildRAILWrapperScript(
            userScript: script,
            shell: shell,
            workingDirectory: workingDirectory,
            remoteExchangeDir: "\\\\tsclient\\\(shareName)"
        )
        let runURL = tempDir.appendingPathComponent("run.ps1")
        try bundle.scriptFileData.write(to: runURL, options: .atomic)

        let railExe = #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#
        let railArgs = "-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -EncodedCommand \(bundle.bootstrapEncodedCommand)"

        let box = StateBox(trustUnknownCert: trustUnknownCert, trustChangedCert: trustChangedCert)
        let session = try createAndConnect(
            profile: profile,
            password: password,
            width: 1280,
            height: 800,
            remoteAppMode: true,
            remoteAppProgram: railExe,
            remoteAppWorkingDir: "",
            remoteAppArguments: railArgs,
            sharedFolderPath: tempDir.path,
            sharedFolderName: shareName,
            box: box
        )
        defer {
            withExtendedLifetime(box) {
                wim_rdp_session_destroy(session)
            }
        }

        let deadline = Date().addingTimeInterval(TimeInterval(max(5, timeoutSeconds)))
        let doneURL = tempDir.appendingPathComponent("done.flag")

        while Date() < deadline {
            if FileManager.default.fileExists(atPath: doneURL.path) {
                break
            }

            box.lock.lock()
            let disconnected = box.disconnected
            let authFailed = box.authFailed
            let certRejected = box.certRejected
            let certErr = box.certErrorMessage
            let disconnectMsg = box.disconnectMessage
            let execResult = box.railExecResult
            box.lock.unlock()

            if let certErr {
                throw HeadlessRDPError.certificateUntrusted(certErr)
            }
            if certRejected {
                throw HeadlessRDPError.certificateUntrusted(disconnectMsg ?? "TLS 证书校验未通过。")
            }
            if authFailed {
                throw HeadlessRDPError.authenticationFailed(disconnectMsg ?? "RDP 身份验证失败，请检查用户名或密码。")
            }
            if let execResult, execResult.execResult != 0 {
                if execResult.execResult == 5 {
                    throw HeadlessRDPError.railNotAllowed(
                        """
                        Windows 未放行 RemoteApp 启动（RAIL_EXEC_E_NOT_IN_ALLOWLIST）。请在远端管理员 PowerShell 中执行一次：
                        Start-Process reg -Verb RunAs -ArgumentList 'add "HKLM\\SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion\\Terminal Server\\TSAppAllowList" /v fDisabledAllowList /t REG_DWORD /d 1 /f'
                        """
                    )
                }
                throw HeadlessRDPError.railExecFailed(execResult.execResult, execResult.rawResult, execResult.exeOrFile)
            }
            if disconnected {
                throw HeadlessRDPError.connectionFailed(disconnectMsg ?? "RDP 连接已断开。")
            }

            _ = box.eventSem.wait(timeout: .now() + .milliseconds(100))
        }

        let durationMs = max(0, Int(Date().timeIntervalSince(start) * 1000))
        if FileManager.default.fileExists(atPath: doneURL.path) {
            let stdout = PowerShellCommandBuilder.readCappedUTF8File(at: tempDir.appendingPathComponent("stdout.txt"))
            let stderr = PowerShellCommandBuilder.readCappedUTF8File(at: tempDir.appendingPathComponent("stderr.txt"))
            let exitStr = (try? String(contentsOf: tempDir.appendingPathComponent("exitcode.txt"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
            let exitCode = Int32(exitStr) ?? 0
            return CLIExecResult(
                exitCode: exitCode,
                stdout: stdout,
                stderr: stderr,
                transport: "rdp-rail-headless",
                durationMs: durationMs,
                timedOut: false
            )
        }

        throw HeadlessRDPError.timedOut("Headless RDP RAIL 执行超时（\(timeoutSeconds)s）。")
    }

    public static func captureScreenshot(
        profile: ConnectionProfile,
        password: String,
        width: Int = 1280,
        height: Int = 800,
        maxWidth: Int? = nil,
        waitSeconds: TimeInterval = 1.0,
        timeoutSeconds: Int = 20,
        trustUnknownCert: Bool = false,
        trustChangedCert: Bool = false
    ) throws -> EncodedPNGSnapshot {
        let box = StateBox(trustUnknownCert: trustUnknownCert, trustChangedCert: trustChangedCert)
        let session = try createAndConnect(
            profile: profile,
            password: password,
            width: width,
            height: height,
            remoteAppMode: false,
            remoteAppProgram: "",
            remoteAppWorkingDir: "",
            remoteAppArguments: "",
            sharedFolderPath: nil,
            sharedFolderName: nil,
            box: box
        )
        defer {
            withExtendedLifetime(box) {
                wim_rdp_session_destroy(session)
            }
        }

        try waitForConnectedAndFirstFrame(box: box, timeoutSeconds: timeoutSeconds)
        if waitSeconds > 0 {
            Thread.sleep(forTimeInterval: min(waitSeconds, 10.0))
        }
        guard let png = readFramebufferPNG(session: session, maxWidth: maxWidth) else {
            throw HeadlessRDPError.framebufferUnavailable
        }
        return png
    }

    public static func performInputBatch(
        profile: ConnectionProfile,
        password: String,
        steps: [IPCInputStep],
        width: Int = 1280,
        height: Int = 800,
        screenshotAfter: Bool = false,
        maxWidth: Int? = nil,
        timeoutSeconds: Int = 25,
        trustUnknownCert: Bool = false,
        trustChangedCert: Bool = false
    ) throws -> EncodedPNGSnapshot? {
        let box = StateBox(trustUnknownCert: trustUnknownCert, trustChangedCert: trustChangedCert)
        let session = try createAndConnect(
            profile: profile,
            password: password,
            width: width,
            height: height,
            remoteAppMode: false,
            remoteAppProgram: "",
            remoteAppWorkingDir: "",
            remoteAppArguments: "",
            sharedFolderPath: nil,
            sharedFolderName: nil,
            box: box
        )
        defer {
            withExtendedLifetime(box) {
                wim_rdp_session_destroy(session)
            }
        }

        try waitForConnectedAndFirstFrame(box: box, timeoutSeconds: timeoutSeconds)
        Thread.sleep(forTimeInterval: 0.2)

        for step in steps {
            try executeInputStep(step, on: session)
        }

        if screenshotAfter {
            Thread.sleep(forTimeInterval: 0.35)
            guard let png = readFramebufferPNG(session: session, maxWidth: maxWidth) else {
                throw HeadlessRDPError.framebufferUnavailable
            }
            return png
        }
        return nil
    }

    private static func executeInputStep(_ step: IPCInputStep, on session: OpaquePointer) throws {
        switch step.kind {
        case .move:
            let x = UInt16(clamping: step.x ?? 0)
            let y = UInt16(clamping: step.y ?? 0)
            _ = wim_rdp_send_mouse(session, 0x0800, x, y)
            Thread.sleep(forTimeInterval: 0.03)
        case .click:
            let x = UInt16(clamping: step.x ?? 0)
            let y = UInt16(clamping: step.y ?? 0)
            _ = wim_rdp_send_mouse(session, 0x0800, x, y)
            _ = wim_rdp_send_mouse(session, 0x8000 | 0x1000, x, y)
            Thread.sleep(forTimeInterval: 0.03)
            _ = wim_rdp_send_mouse(session, 0x1000, x, y)
            Thread.sleep(forTimeInterval: 0.05)
        case .doubleClick:
            let x = UInt16(clamping: step.x ?? 0)
            let y = UInt16(clamping: step.y ?? 0)
            _ = wim_rdp_send_mouse(session, 0x0800, x, y)
            for _ in 0..<2 {
                _ = wim_rdp_send_mouse(session, 0x8000 | 0x1000, x, y)
                Thread.sleep(forTimeInterval: 0.025)
                _ = wim_rdp_send_mouse(session, 0x1000, x, y)
                Thread.sleep(forTimeInterval: 0.06)
            }
        case .rightClick:
            let x = UInt16(clamping: step.x ?? 0)
            let y = UInt16(clamping: step.y ?? 0)
            _ = wim_rdp_send_mouse(session, 0x0800, x, y)
            _ = wim_rdp_send_mouse(session, 0x8000 | 0x2000, x, y)
            Thread.sleep(forTimeInterval: 0.03)
            _ = wim_rdp_send_mouse(session, 0x2000, x, y)
            Thread.sleep(forTimeInterval: 0.05)
        case .drag:
            let x1 = UInt16(clamping: step.x ?? 0)
            let y1 = UInt16(clamping: step.y ?? 0)
            let x2 = UInt16(clamping: step.toX ?? Int(x1))
            let y2 = UInt16(clamping: step.toY ?? Int(y1))
            _ = wim_rdp_send_mouse(session, 0x0800, x1, y1)
            _ = wim_rdp_send_mouse(session, 0x8000 | 0x1000, x1, y1)
            Thread.sleep(forTimeInterval: 0.05)
            _ = wim_rdp_send_mouse(session, 0x0800, x2, y2)
            Thread.sleep(forTimeInterval: 0.05)
            _ = wim_rdp_send_mouse(session, 0x1000, x2, y2)
            Thread.sleep(forTimeInterval: 0.05)
        case .scroll:
            let x = UInt16(clamping: step.x ?? 0)
            let y = UInt16(clamping: step.y ?? 0)
            let delta = step.delta ?? -120
            let mag = min(abs(delta), 0x00FF)
            var flags: UInt16 = 0x0200 | UInt16(mag & 0x00FF)
            if delta < 0 {
                flags |= 0x0100
            }
            _ = wim_rdp_send_wheel(session, flags, x, y)
            Thread.sleep(forTimeInterval: 0.04)
        case .key:
            let events = try KeyComboParser.parse(step.keyCombo ?? "")
            for event in events {
                _ = wim_rdp_send_scancode(session, event.scancode.code, event.scancode.extended, event.isDown)
            }
            Thread.sleep(forTimeInterval: 0.04)
        case .type:
            let normalized = (step.text ?? "").replacingOccurrences(of: "\r\n", with: "\n")
            for scalar in normalized.unicodeScalars {
                if scalar == "\n" || scalar == "\r" {
                    _ = wim_rdp_send_scancode(session, 0x1C, false, true)
                    _ = wim_rdp_send_scancode(session, 0x1C, false, false)
                } else if scalar == "\t" {
                    _ = wim_rdp_send_scancode(session, 0x0F, false, true)
                    _ = wim_rdp_send_scancode(session, 0x0F, false, false)
                } else {
                    for unit in String(scalar).utf16 {
                        _ = wim_rdp_send_unicode(session, unit, true)
                        _ = wim_rdp_send_unicode(session, unit, false)
                    }
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        case .sleep:
            let ms = max(0, min(step.milliseconds ?? 250, 30_000))
            Thread.sleep(forTimeInterval: TimeInterval(ms) / 1000.0)
        }
    }

    private static func waitForConnectedAndFirstFrame(box: StateBox, timeoutSeconds: Int) throws {
        let deadline = Date().addingTimeInterval(TimeInterval(max(3, timeoutSeconds)))
        while Date() < deadline {
            box.lock.lock()
            let connected = box.connected
            let hasFrame = box.hasFrame
            let disconnected = box.disconnected
            let authFailed = box.authFailed
            let certRejected = box.certRejected
            let certErr = box.certErrorMessage
            let msg = box.disconnectMessage
            box.lock.unlock()

            if let certErr {
                throw HeadlessRDPError.certificateUntrusted(certErr)
            }
            if certRejected {
                throw HeadlessRDPError.certificateUntrusted(msg ?? "TLS 证书校验未通过。")
            }
            if authFailed {
                throw HeadlessRDPError.authenticationFailed(msg ?? "RDP 身份验证失败。")
            }
            if disconnected {
                throw HeadlessRDPError.connectionFailed(msg ?? "RDP 连接失败或被远端断开。")
            }
            if connected && hasFrame {
                return
            }
            _ = box.eventSem.wait(timeout: .now() + .milliseconds(80))
        }

        box.lock.lock()
        let isConnected = box.connected
        box.lock.unlock()
        if !isConnected {
            throw HeadlessRDPError.timedOut("等待 RDP 连接与首帧超时（\(timeoutSeconds)s）。")
        }
    }

    private static func readFramebufferPNG(session: OpaquePointer, maxWidth: Int?) -> EncodedPNGSnapshot? {
        var snapshot: (data: Data, width: Int, height: Int, stride: Int)?
        withUnsafeMutablePointer(to: &snapshot) { boxPtr in
            _ = wim_rdp_with_framebuffer(session, { rawCtx, pixels, w, h, stride in
                guard let rawCtx, let pixels, w > 0, h > 0, stride >= w * 4 else { return }
                let totalBytes = Int(h) * Int(stride)
                let data = Data(bytes: pixels, count: totalBytes)
                let ptr = rawCtx.assumingMemoryBound(to: (data: Data, width: Int, height: Int, stride: Int)?.self)
                ptr.pointee = (data: data, width: Int(w), height: Int(h), stride: Int(stride))
            }, boxPtr)
        }
        guard let captured = snapshot else { return nil }
        return FramebufferImageEncoder.encodePNG(
            fromBGRXData: captured.data,
            width: captured.width,
            height: captured.height,
            stride: captured.stride,
            maxWidth: maxWidth
        )
    }

    private static func createAndConnect(
        profile: ConnectionProfile,
        password: String,
        width: Int,
        height: Int,
        remoteAppMode: Bool,
        remoteAppProgram: String,
        remoteAppWorkingDir: String,
        remoteAppArguments: String,
        sharedFolderPath: String?,
        sharedFolderName: String?,
        box: StateBox
    ) throws -> OpaquePointer {
        let trimmedHost = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, (1...65535).contains(profile.port) else {
            throw HeadlessRDPError.connectionFailed("主机地址或端口配置无效。")
        }

        let parsed = profile.parsedDomainAndUser
        var callbacks = WIMRDPCallbacks()
        callbacks.userData = Unmanaged.passUnretained(box).toOpaque()

        callbacks.onConnected = { userData, _, _ in
            guard let userData else { return }
            let box = Unmanaged<StateBox>.fromOpaque(userData).takeUnretainedValue()
            box.lock.lock()
            box.connected = true
            box.lock.unlock()
            box.signal()
        }

        callbacks.onDisconnected = { userData, _, _, _, isAuth, isCert, message in
            guard let userData else { return }
            let box = Unmanaged<StateBox>.fromOpaque(userData).takeUnretainedValue()
            let msg = message.map { String(cString: $0) } ?? ""
            box.lock.lock()
            box.disconnected = true
            box.authFailed = isAuth
            box.certRejected = isCert
            if !msg.isEmpty {
                box.disconnectMessage = msg
            }
            box.lock.unlock()
            box.signal()
        }

        callbacks.onFrameUpdated = { userData, _, _, _, _ in
            guard let userData else { return }
            let box = Unmanaged<StateBox>.fromOpaque(userData).takeUnretainedValue()
            box.lock.lock()
            let first = !box.hasFrame
            box.hasFrame = true
            box.lock.unlock()
            if first {
                box.signal()
            }
        }

        callbacks.onRailReady = { userData in
            guard let userData else { return }
            let box = Unmanaged<StateBox>.fromOpaque(userData).takeUnretainedValue()
            box.lock.lock()
            box.railReady = true
            box.lock.unlock()
            box.signal()
        }

        callbacks.onRailExecResult = { userData, execResult, rawResult, exePtr in
            guard let userData else { return }
            let box = Unmanaged<StateBox>.fromOpaque(userData).takeUnretainedValue()
            let exe = exePtr.map { String(cString: $0) } ?? ""
            box.lock.lock()
            box.railExecResult = (execResult, rawResult, exe)
            box.lock.unlock()
            box.signal()
        }

        callbacks.onVerifyCertificate = { userData, hostPtr, port, cnPtr, subjectPtr, issuerPtr, fpPtr, _ in
            guard let userData else { return 0 }
            let box = Unmanaged<StateBox>.fromOpaque(userData).takeUnretainedValue()
            let host = hostPtr.map { String(cString: $0) } ?? ""
            let cn = cnPtr.map { String(cString: $0) } ?? ""
            let subject = subjectPtr.map { String(cString: $0) } ?? ""
            let issuer = issuerPtr.map { String(cString: $0) } ?? ""
            let fp = fpPtr.map { String(cString: $0) } ?? ""

            switch CertificateTrustStore.shared.evaluate(host: host, port: Int(port), fingerprint: fp) {
            case .trusted:
                return 2
            case .unknown:
                if box.trustUnknownCert {
                    CertificateTrustStore.shared.trust(
                        host: host,
                        port: Int(port),
                        commonName: cn,
                        subject: subject,
                        issuer: issuer,
                        fingerprint: fp
                    )
                    return 2
                }
                box.lock.lock()
                box.certErrorMessage = "首次连接主机 \(host):\(port) 的 TLS 证书尚未信任（SHA-256: \(fp)）。请在 GUI 中连接一次确认信任，或显式传入 --trust-cert。"
                box.lock.unlock()
                box.signal()
                return 0
            case .mismatch(let stored):
                if box.trustChangedCert {
                    CertificateTrustStore.shared.trust(
                        host: host,
                        port: Int(port),
                        commonName: cn,
                        subject: subject,
                        issuer: issuer,
                        fingerprint: fp
                    )
                    return 2
                }
                box.lock.lock()
                box.certErrorMessage = "警告：主机 \(host):\(port) 证书指纹已变更！旧: \(stored.sha256Fingerprint) -> 新: \(fp)。如需更新信任，请显式传入 --trust-changed-cert。"
                box.lock.unlock()
                box.signal()
                return 0
            }
        }

        callbacks.onVerifyChangedCertificate = { userData, hostPtr, port, cnPtr, subjectPtr, issuerPtr, newFpPtr, _, _, oldFpPtr, _ in
            guard let userData else { return 0 }
            let box = Unmanaged<StateBox>.fromOpaque(userData).takeUnretainedValue()
            let host = hostPtr.map { String(cString: $0) } ?? ""
            let cn = cnPtr.map { String(cString: $0) } ?? ""
            let subject = subjectPtr.map { String(cString: $0) } ?? ""
            let issuer = issuerPtr.map { String(cString: $0) } ?? ""
            let newFp = newFpPtr.map { String(cString: $0) } ?? ""
            let oldFp = oldFpPtr.map { String(cString: $0) } ?? ""

            if CertificateTrustStore.shared.evaluate(host: host, port: Int(port), fingerprint: newFp) == .trusted {
                return 2
            }
            if box.trustChangedCert {
                CertificateTrustStore.shared.trust(
                    host: host,
                    port: Int(port),
                    commonName: cn,
                    subject: subject,
                    issuer: issuer,
                    fingerprint: newFp
                )
                return 2
            }
            box.lock.lock()
            box.certErrorMessage = "警告：主机 \(host):\(port) 证书指纹已变更（旧: \(oldFp) -> 新: \(newFp)）。如需更新信任，请显式传入 --trust-changed-cert。"
            box.lock.unlock()
            box.signal()
            return 0
        }

        let sharePath = sharedFolderPath ?? ""
        let shareName = sharedFolderName ?? ""
        let createdSession: OpaquePointer? = trimmedHost.withCString { hostC in
            parsed.user.withCString { userC in
                password.withCString { passC in
                    parsed.domain.withCString { domainC in
                        remoteAppProgram.withCString { railProgC in
                            remoteAppWorkingDir.withCString { railDirC in
                                remoteAppArguments.withCString { railArgsC in
                                    sharePath.withCString { sharePathC in
                                        shareName.withCString { shareNameC in
                                            var config = WIMRDPConfig()
                                            config.host = hostC
                                            config.port = UInt16(profile.port)
                                            config.username = userC
                                            config.password = passC
                                            config.domain = domainC
                                            config.initialWidth = UInt32(max(640, width))
                                            config.initialHeight = UInt32(max(480, height))
                                            config.desktopScaleFactor = 100
                                            config.clipboardEnabled = false
                                            config.hasReconnectCookie = false
                                            config.remoteAppMode = remoteAppMode
                                            config.remoteAppProgram = remoteAppProgram.isEmpty ? nil : railProgC
                                            config.remoteAppWorkingDir = remoteAppWorkingDir.isEmpty ? nil : railDirC
                                            config.remoteAppArguments = remoteAppArguments.isEmpty ? nil : railArgsC
                                            config.audioEnabled = false
                                            config.sharedFolderPath = sharePath.isEmpty ? nil : sharePathC
                                            config.sharedFolderName = shareName.isEmpty ? nil : shareNameC
                                            return wim_rdp_session_create(&config, callbacks)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }

        guard let createdSession else {
            throw HeadlessRDPError.connectionFailed("初始化 RDP 会话失败。")
        }

        guard wim_rdp_connect(createdSession) else {
            withExtendedLifetime(box) {
                wim_rdp_session_destroy(createdSession)
            }
            throw HeadlessRDPError.connectionFailed("启动 RDP 连接线程失败。")
        }

        return createdSession
    }
}
