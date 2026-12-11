import Darwin
import Foundation

public enum CLICommandRouter {
    public static let knownVerbs: Set<String> = [
        "ls", "list", "profiles",
        "status",
        "exec", "ps",
        "screenshot", "shot",
        "input",
        "rail",
        "ssh-setup",
        "ssh-keygen",
        "test",
        "prompt",
        "install-cli",
        "uninstall-cli",
        "version", "--version", "-v",
        "help", "--help", "-h"
    ]

    public static func shouldRunCLI(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if environment["XCTestConfigurationFilePath"] != nil ||
            environment["XCTestBundlePath"] != nil {
            return false
        }
        let filtered = filteredArguments(arguments)
        guard let first = filtered.first else {
            return false
        }
        return knownVerbs.contains(first.lowercased())
    }

    public static func filteredArguments(_ arguments: [String]) -> [String] {
        var result: [String] = []
        var skipNext = false
        for arg in arguments.dropFirst() {
            if skipNext {
                skipNext = false
                continue
            }
            if arg.hasPrefix("-psn_") {
                continue
            }
            if arg == "-NSDocumentRevisionsDebugMode" || arg == "-ApplePersistenceIgnoreState" {
                skipNext = true
                continue
            }
            if arg.hasPrefix("-NS") || arg.hasPrefix("-Apple") {
                continue
            }
            result.append(arg)
        }
        return result
    }
}

private enum CLIExitCode {
    static let success: Int32 = 0
    static let runtimeError: Int32 = 1
    static let usageError: Int32 = 2
    static let authOrCertError: Int32 = 3
    static let safetyBlocked: Int32 = 4
    static let timeout: Int32 = 124
}

private struct CLIErrorEnvelope: Codable {
    let ok: Bool
    let exitCode: Int32
    let error: String
    let hint: String?
}

public enum WinInMacCLI {
    public static func run(arguments: [String] = CommandLine.arguments) -> Int32 {
        let args = CLICommandRouter.filteredArguments(arguments)
        guard let verb = args.first?.lowercased() else {
            printUsage()
            return CLIExitCode.usageError
        }
        let rest = Array(args.dropFirst())
        let jsonMode = rest.contains("--json")

        switch verb {
        case "help", "--help", "-h":
            printUsage()
            return CLIExitCode.success

        case "version", "--version", "-v":
            return handleVersion(jsonMode: jsonMode)

        case "ls", "list", "profiles":
            return handleList(jsonMode: jsonMode)

        case "status":
            return handleStatus(jsonMode: jsonMode)

        case "exec", "ps":
            return handleExec(args: rest, jsonMode: jsonMode)

        case "screenshot", "shot":
            return handleScreenshot(args: rest, jsonMode: jsonMode)

        case "input":
            return handleInput(args: rest, jsonMode: jsonMode)

        case "rail":
            return handleRail(args: rest, jsonMode: jsonMode)

        case "ssh-setup":
            return handleSSHSetup(args: rest, jsonMode: jsonMode)

        case "ssh-keygen":
            return handleSSHKeygen(args: rest, jsonMode: jsonMode)

        case "test":
            return handleTest(args: rest, jsonMode: jsonMode)

        case "prompt":
            return handlePrompt(args: rest, jsonMode: jsonMode)

        case "install-cli":
            return handleInstallCLI(args: rest, jsonMode: jsonMode)

        case "uninstall-cli":
            return handleUninstallCLI(args: rest, jsonMode: jsonMode)

        default:
            emitError("未知命令：\(verb)", exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }
    }

    // MARK: - Subcommands

    private static func handleVersion(jsonMode: Bool) -> Int32 {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.7"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "8"
        if jsonMode {
            printJSON([
                "ok": true,
                "version": version,
                "build": build,
                "ipcSocket": LocalIPCSocketPath.defaultPath()
            ])
        } else {
            print("WinInMac \(version) (build \(build))")
        }
        return CLIExitCode.success
    }

    private static func handleList(jsonMode: Bool) -> Int32 {
        let profiles = loadSavedProfiles()
        let activeSessions = (try? LocalIPCClient.send(IPCRequest(action: .listSessions), timeoutSeconds: 1.5))?.sessions ?? []
        let activeMap = Dictionary(uniqueKeysWithValues: activeSessions.map { ($0.profileID.lowercased(), $0) })

        if jsonMode {
            struct ProfileItem: Codable {
                let id: String
                let name: String
                let host: String
                let port: Int
                let username: String
                let sshEnabled: Bool
                let sshHost: String
                let sshPort: Int
                let sshUsername: String
                let sshIdentityFile: String?
                let sshCertificateFile: String?
                let sshAuthMode: String
                let allowHeadlessRDPFallback: Bool
                let savePassword: Bool
                let hasSharedFolder: Bool
                let activeSession: IPCSessionSummary?
            }
            let items = profiles.map { p in
                ProfileItem(
                    id: p.id.uuidString,
                    name: p.displayName,
                    host: p.host,
                    port: p.port,
                    username: p.username,
                    sshEnabled: p.sshEnabled,
                    sshHost: p.effectiveSSHHost,
                    sshPort: p.sshPort,
                    sshUsername: p.effectiveSSHUsername,
                    sshIdentityFile: p.effectiveSSHIdentityFile,
                    sshCertificateFile: p.effectiveSSHCertificateFile,
                    sshAuthMode: "publickey-only",
                    allowHeadlessRDPFallback: p.allowHeadlessRDPFallback,
                    savePassword: p.savePassword,
                    hasSharedFolder: !(p.sharedFolderPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true),
                    activeSession: activeMap[p.id.uuidString.lowercased()]
                )
            }
            printEncodable(items)
            return CLIExitCode.success
        }

        if profiles.isEmpty {
            print("暂无保存的 WinInMac 连接配置。你可以先在 WinInMac GUI 添加主机，或使用 --host / --user 参数直接指定目标。")
            return CLIExitCode.success
        }

        for p in profiles {
            let active = activeMap[p.id.uuidString.lowercased()]
            let activeTag = active.map { " [在线: \($0.mode)/\($0.state)]" } ?? ""
            let sshTag = p.sshEnabled ? "SSH:\(p.effectiveSSHUsername)@\(p.effectiveSSHHost):\(p.sshPort)" : "SSH:off"
            print("\(p.displayName)\t\(p.hostDisplay)\t\(p.username)\t\(sshTag)\t\(p.id.uuidString)\(activeTag)")
        }
        return CLIExitCode.success
    }

    private static func handleStatus(jsonMode: Bool) -> Int32 {
        do {
            let ping = try LocalIPCClient.send(IPCRequest(action: .ping), timeoutSeconds: 2.0)
            let sessionsResp = try LocalIPCClient.send(IPCRequest(action: .listSessions), timeoutSeconds: 2.0)
            let sessions = sessionsResp.sessions ?? []
            if jsonMode {
                struct StatusOut: Codable {
                    let ok: Bool
                    let guiRunning: Bool
                    let pid: Int32?
                    let appVersion: String?
                    let socketPath: String
                    let sessions: [IPCSessionSummary]
                }
                printEncodable(StatusOut(
                    ok: true,
                    guiRunning: ping.ok,
                    pid: ping.pid,
                    appVersion: ping.appVersion,
                    socketPath: LocalIPCSocketPath.defaultPath(),
                    sessions: sessions
                ))
            } else {
                print("WinInMac GUI: 运行中 (pid=\(ping.pid ?? 0), version=\(ping.appVersion ?? "?"))")
                print("IPC Socket: \(LocalIPCSocketPath.defaultPath())")
                if sessions.isEmpty {
                    print("活跃会话: 无")
                } else {
                    for s in sessions {
                        print("  - \(s.name) (\(s.host)) | mode=\(s.mode) state=\(s.state) size=\(s.remoteWidth)x\(s.remoteHeight) railReady=\(s.railReady)")
                    }
                }
            }
            return CLIExitCode.success
        } catch {
            if jsonMode {
                struct StatusOut: Codable {
                    let ok: Bool
                    let guiRunning: Bool
                    let socketPath: String
                    let sessions: [IPCSessionSummary]
                }
                printEncodable(StatusOut(
                    ok: true,
                    guiRunning: false,
                    socketPath: LocalIPCSocketPath.defaultPath(),
                    sessions: []
                ))
            } else {
                print("WinInMac GUI: 未运行（可用无头模式直接连接）")
                print("IPC Socket: \(LocalIPCSocketPath.defaultPath())")
            }
            return CLIExitCode.success
        }
    }

    private static func handleExec(args: [String], jsonMode: Bool) -> Int32 {
        var parsed: ParsedFlags
        do {
            parsed = try parseFlags(args, valueFlags: [
                "--cmd", "-c",
                "--file", "-f",
                "--shell",
                "--transport",
                "--cwd",
                "--timeout",
                "--ssh-connect-timeout",
                "--host",
                "--port",
                "--user",
                "--ssh-host",
                "--ssh-port",
                "--ssh-user",
                "--identity",
                "--cert",
                "--password-env"
            ], boolFlags: [
                "--stdin",
                "--password-stdin",
                "--yes",
                "--allow-dangerous",
                "--allow-hijack",
                "--trust-cert",
                "--trust-changed-cert",
                "--json",
                "--help", "-h"
            ])
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        if parsed.bools.contains("--help") || parsed.bools.contains("-h") {
            printExecUsage()
            return CLIExitCode.success
        }

        let targetSpec: ResolvedTarget
        do {
            targetSpec = try resolveTarget(positionals: parsed.positionals, values: parsed.values)
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        let shellStr = (parsed.values["--shell"] ?? "powershell").lowercased()
        guard let shell = RemoteShellKind(rawValue: shellStr) else {
            emitError("不支持的 shell：\(shellStr)（可选 powershell / pwsh / cmd）", exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        let transport = (parsed.values["--transport"] ?? "auto").lowercased()
        guard ["auto", "ssh", "rail"].contains(transport) else {
            emitError("不支持的 transport：\(transport)（可选 auto / ssh / rail）", exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        if parsed.bools.contains("--stdin") && parsed.bools.contains("--password-stdin") {
            emitError("--stdin 与 --password-stdin 不能同时使用。", exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        let script: String
        do {
            script = try resolveExecScript(parsed: parsed)
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        let allowDangerous = parsed.bools.contains("--yes") || parsed.bools.contains("--allow-dangerous")
        let safety = CommandSafetyGuard.evaluate(script)
        if safety.isDangerous && !allowDangerous {
            let msg = "安全护栏已拦截高危命令（命中规则：\(safety.matchedRules.joined(separator: ", "))）。如确认执行，请显式追加 --yes。"
            CLIAuditLogger.record(
                action: "exec",
                target: targetSpec.label,
                transport: "blocked",
                command: script,
                exitCode: CLIExitCode.safetyBlocked,
                durationMs: 0,
                blocked: true
            )
            emitError(msg, exitCode: CLIExitCode.safetyBlocked, jsonMode: jsonMode)
            return CLIExitCode.safetyBlocked
        }

        let cwd = parsed.values["--cwd"]
        let timeoutSeconds = Int(parsed.values["--timeout"] ?? "30") ?? 30
        let sshConnectTimeout = Int(parsed.values["--ssh-connect-timeout"] ?? "3") ?? 3
        let allowHijack = parsed.bools.contains("--allow-hijack")
        let trustCert = parsed.bools.contains("--trust-cert")
        let trustChangedCert = parsed.bools.contains("--trust-changed-cert")

        let profile = targetSpec.profile
        var sshFailureReason: String?

        if transport == "ssh" || (transport == "auto" && profile.sshEnabled) {
            do {
                let res = try SSHPowerShellRunner.execute(
                    host: profile.effectiveSSHHost,
                    port: profile.sshPort,
                    username: profile.effectiveSSHUsername,
                    identityFile: profile.effectiveSSHIdentityFile,
                    certificateFile: profile.effectiveSSHCertificateFile,
                    script: script,
                    shell: shell,
                    workingDirectory: cwd,
                    connectTimeoutSeconds: sshConnectTimeout,
                    timeoutSeconds: timeoutSeconds
                )
                CLIAuditLogger.record(
                    action: "exec",
                    target: targetSpec.label,
                    transport: res.transport,
                    command: script,
                    exitCode: res.exitCode,
                    durationMs: res.durationMs
                )
                return outputExecResult(res, jsonMode: jsonMode)
            } catch let sshErr as SSHRunnerError {
                sshFailureReason = sshErr.localizedDescription
                if transport == "ssh" || !profile.allowHeadlessRDPFallback {
                    let hint = "若远端尚未开启 OpenSSH，可运行 `wininmac ssh-setup \(targetSpec.label) --apply` 一键开启。"
                    CLIAuditLogger.record(
                        action: "exec",
                        target: targetSpec.label,
                        transport: "ssh",
                        command: script,
                        exitCode: CLIExitCode.runtimeError,
                        durationMs: 0
                    )
                    emitError("\(sshErr.localizedDescription)", hint: hint, exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
                    return CLIExitCode.runtimeError
                }
            } catch {
                sshFailureReason = error.localizedDescription
                if transport == "ssh" || !profile.allowHeadlessRDPFallback {
                    emitError(error.localizedDescription, exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
                    return CLIExitCode.runtimeError
                }
            }
        }

        // RAIL fallback path (1. reuse active GUI RAIL session with shared folder; 2. headless RAIL)
        if let activeSession = findActiveGUISession(profileID: profile.id) {
            if activeSession.mode == "remoteApp" && activeSession.railReady && activeSession.hasSharedFolder {
                let ipcReq = IPCRequest(
                    action: .railExec,
                    profileID: profile.id.uuidString,
                    workingDirectory: cwd,
                    script: script,
                    shell: shell,
                    timeoutSeconds: timeoutSeconds,
                    allowDangerous: allowDangerous
                )
                if let resp = try? LocalIPCClient.send(ipcReq, timeoutSeconds: TimeInterval(timeoutSeconds + 10)),
                   resp.ok,
                   let res = resp.execResult {
                    CLIAuditLogger.record(
                        action: "exec",
                        target: targetSpec.label,
                        transport: res.transport,
                        command: script,
                        exitCode: res.exitCode,
                        durationMs: res.durationMs
                    )
                    return outputExecResult(res, jsonMode: jsonMode)
                }
            } else if !allowHijack {
                let sshPrefix = sshFailureReason.map { "SSH 不可用（\($0)），且" } ?? ""
                let msg = "\(sshPrefix)目标主机当前在 WinInMac GUI 中有活跃会话（mode=\(activeSession.mode)）。为避免顶掉你的桌面会话，已拒绝发起无头 RDP 连接。"
                let hint = "建议运行 `wininmac ssh-setup \(targetSpec.label) --apply` 开启 OpenSSH 实现零干扰并发管理，或追加 `--allow-hijack` 强制接管会话。"
                emitError(msg, hint: hint, exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
                return CLIExitCode.runtimeError
            }
        }

        let password: String
        do {
            password = try resolvePassword(profile: profile, values: parsed.values, bools: parsed.bools)
        } catch {
            let prefix = sshFailureReason.map { "SSH 不可用（\($0)），回退无头 RDP 时" } ?? ""
            emitError("\(prefix)\(error.localizedDescription)", exitCode: CLIExitCode.authOrCertError, jsonMode: jsonMode)
            return CLIExitCode.authOrCertError
        }

        do {
            let res = try HeadlessRDPSession.executePowerShell(
                profile: profile,
                password: password,
                script: script,
                shell: shell,
                workingDirectory: cwd,
                timeoutSeconds: timeoutSeconds,
                trustUnknownCert: trustCert,
                trustChangedCert: trustChangedCert
            )
            CLIAuditLogger.record(
                action: "exec",
                target: targetSpec.label,
                transport: res.transport,
                command: script,
                exitCode: res.exitCode,
                durationMs: res.durationMs
            )
            return outputExecResult(res, jsonMode: jsonMode)
        } catch let rdpErr as HeadlessRDPError {
            let code: Int32
            switch rdpErr {
            case .authenticationFailed, .certificateUntrusted:
                code = CLIExitCode.authOrCertError
            case .timedOut:
                code = CLIExitCode.timeout
            default:
                code = CLIExitCode.runtimeError
            }
            CLIAuditLogger.record(
                action: "exec",
                target: targetSpec.label,
                transport: "rdp-rail-headless",
                command: script,
                exitCode: code,
                durationMs: 0
            )
            let prefix = sshFailureReason.map { "SSH 不可用（\($0)），且无头 RDP 回退失败：" } ?? ""
            emitError("\(prefix)\(rdpErr.localizedDescription)", exitCode: code, jsonMode: jsonMode)
            return code
        } catch {
            let prefix = sshFailureReason.map { "SSH 不可用（\($0)），且无头 RDP 回退失败：" } ?? ""
            emitError("\(prefix)\(error.localizedDescription)", exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
            return CLIExitCode.runtimeError
        }
    }

    private static func handleScreenshot(args: [String], jsonMode: Bool) -> Int32 {
        let parsed: ParsedFlags
        do {
            parsed = try parseFlags(args, valueFlags: [
                "--out", "-o",
                "--max-width",
                "--wait",
                "--width",
                "--height",
                "--timeout",
                "--host",
                "--port",
                "--user",
                "--password-env"
            ], boolFlags: [
                "--password-stdin",
                "--allow-hijack",
                "--trust-cert",
                "--trust-changed-cert",
                "--json",
                "--help", "-h"
            ])
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        if parsed.bools.contains("--help") || parsed.bools.contains("-h") {
            printScreenshotUsage()
            return CLIExitCode.success
        }

        let targetSpec: ResolvedTarget
        do {
            targetSpec = try resolveTarget(positionals: parsed.positionals, values: parsed.values)
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        let maxWidth = parsed.values["--max-width"].flatMap(Int.init)
        let outPath = parsed.values["--out"] ?? parsed.values["-o"] ?? "/tmp/wininmac-shot-\(Int(Date().timeIntervalSince1970)).png"
        let allowHijack = parsed.bools.contains("--allow-hijack")

        if let active = findActiveGUISession(profileID: targetSpec.profile.id) {
            if active.state == "connected" {
                do {
                    let resp = try LocalIPCClient.send(
                        IPCRequest(action: .screenshot, profileID: targetSpec.profile.id.uuidString, maxWidth: maxWidth),
                        timeoutSeconds: 15
                    )
                    if resp.ok, let shot = resp.screenshot, let pngData = Data(base64Encoded: shot.pngBase64) {
                        return writeScreenshotOutput(
                            pngData: pngData,
                            width: shot.width,
                            height: shot.height,
                            originalWidth: shot.originalWidth,
                            originalHeight: shot.originalHeight,
                            transport: "ipc-active-session",
                            outPath: outPath,
                            jsonMode: jsonMode
                        )
                    }
                    emitError(resp.error ?? "截屏失败", exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
                    return CLIExitCode.runtimeError
                } catch {
                    emitError(error.localizedDescription, exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
                    return CLIExitCode.runtimeError
                }
            } else if !allowHijack {
                emitError(
                    "目标主机在 WinInMac GUI 中有活跃会话（state=\(active.state)），为避免顶掉你的桌面已拒绝发起无头截屏（可用 --allow-hijack 强制接管）。",
                    exitCode: CLIExitCode.runtimeError,
                    jsonMode: jsonMode
                )
                return CLIExitCode.runtimeError
            }
        }

        let password: String
        do {
            password = try resolvePassword(profile: targetSpec.profile, values: parsed.values, bools: parsed.bools)
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.authOrCertError, jsonMode: jsonMode)
            return CLIExitCode.authOrCertError
        }

        let width = parsed.values["--width"].flatMap(Int.init) ?? 1280
        let height = parsed.values["--height"].flatMap(Int.init) ?? 800
        let waitSec = parsed.values["--wait"].flatMap(Double.init) ?? 1.0
        let timeoutSec = parsed.values["--timeout"].flatMap(Int.init) ?? 20

        do {
            let shot = try HeadlessRDPSession.captureScreenshot(
                profile: targetSpec.profile,
                password: password,
                width: width,
                height: height,
                maxWidth: maxWidth,
                waitSeconds: waitSec,
                timeoutSeconds: timeoutSec,
                trustUnknownCert: parsed.bools.contains("--trust-cert"),
                trustChangedCert: parsed.bools.contains("--trust-changed-cert")
            )
            CLIAuditLogger.record(
                action: "screenshot",
                target: targetSpec.label,
                transport: "rdp-headless",
                command: "\(shot.width)x\(shot.height)",
                exitCode: 0,
                durationMs: 0
            )
            return writeScreenshotOutput(
                pngData: shot.pngData,
                width: shot.width,
                height: shot.height,
                originalWidth: shot.originalWidth,
                originalHeight: shot.originalHeight,
                transport: "rdp-headless",
                outPath: outPath,
                jsonMode: jsonMode
            )
        } catch let rdpErr as HeadlessRDPError {
            let code: Int32 = switch rdpErr {
            case .authenticationFailed, .certificateUntrusted: CLIExitCode.authOrCertError
            case .timedOut: CLIExitCode.timeout
            default: CLIExitCode.runtimeError
            }
            emitError(rdpErr.localizedDescription, exitCode: code, jsonMode: jsonMode)
            return code
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
            return CLIExitCode.runtimeError
        }
    }

    private static func handleInput(args: [String], jsonMode: Bool) -> Int32 {
        let parsed: ParsedFlags
        do {
            parsed = try parseFlags(args, valueFlags: [
                "--out", "-o",
                "--max-width",
                "--width",
                "--height",
                "--timeout",
                "--json-steps",
                "--steps-file",
                "--host",
                "--port",
                "--user",
                "--password-env"
            ], boolFlags: [
                "--password-stdin",
                "--screenshot-after",
                "--headless",
                "--right",
                "--double",
                "--allow-hijack",
                "--trust-cert",
                "--trust-changed-cert",
                "--json",
                "--help", "-h"
            ])
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        if parsed.bools.contains("--help") || parsed.bools.contains("-h") {
            printInputUsage()
            return CLIExitCode.success
        }

        // First positional may be target or subcommand if --host/--user is given.
        let useAdHoc = parsed.values["--host"] != nil
        var remainingPositionals = parsed.positionals
        let targetSpec: ResolvedTarget
        do {
            if useAdHoc {
                targetSpec = try resolveTarget(positionals: [], values: parsed.values)
            } else {
                guard let first = remainingPositionals.first else {
                    emitError("缺少目标主机参数。", exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
                    return CLIExitCode.usageError
                }
                remainingPositionals.removeFirst()
                targetSpec = try resolveTarget(positionals: [first], values: parsed.values)
            }
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        let steps: [IPCInputStep]
        do {
            steps = try parseInputSteps(positionals: remainingPositionals, values: parsed.values, bools: parsed.bools)
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        let screenshotAfter = parsed.bools.contains("--screenshot-after")
        let maxWidth = parsed.values["--max-width"].flatMap(Int.init)
        let outPath = parsed.values["--out"] ?? parsed.values["-o"] ?? "/tmp/wininmac-after-\(Int(Date().timeIntervalSince1970)).png"
        let totalSleepSeconds = steps.reduce(0.0) { acc, step in
            acc + (step.kind == .sleep ? Double(max(0, step.milliseconds ?? 0)) / 1000.0 : 0.1)
        }
        let ipcTimeout = max(30.0, totalSleepSeconds + 15.0)
        let allowHijack = parsed.bools.contains("--allow-hijack")

        if let active = findActiveGUISession(profileID: targetSpec.profile.id) {
            if active.state == "connected" {
                do {
                    let resp = try LocalIPCClient.send(
                        IPCRequest(
                            action: .input,
                            profileID: targetSpec.profile.id.uuidString,
                            maxWidth: maxWidth,
                            steps: steps,
                            screenshotAfter: screenshotAfter
                        ),
                        timeoutSeconds: ipcTimeout
                    )
                    guard resp.ok else {
                        emitError(resp.error ?? "发送输入失败", exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
                        return CLIExitCode.runtimeError
                    }
                    if screenshotAfter, let shot = resp.screenshot, let pngData = Data(base64Encoded: shot.pngBase64) {
                        return writeScreenshotOutput(
                            pngData: pngData,
                            width: shot.width,
                            height: shot.height,
                            originalWidth: shot.originalWidth,
                            originalHeight: shot.originalHeight,
                            transport: "ipc-active-session",
                            outPath: outPath,
                            jsonMode: jsonMode
                        )
                    }
                    if jsonMode {
                        printJSON(["ok": true, "transport": "ipc-active-session", "stepsCount": steps.count])
                    } else {
                        print("已发送 \(steps.count) 个输入动作 (ipc-active-session)。")
                    }
                    return CLIExitCode.success
                } catch {
                    emitError(error.localizedDescription, exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
                    return CLIExitCode.runtimeError
                }
            } else if !allowHijack {
                emitError(
                    "目标主机在 WinInMac GUI 中有活跃会话（state=\(active.state)），为避免顶掉你的桌面已拒绝无头注入输入（可用 --allow-hijack 强制接管）。",
                    exitCode: CLIExitCode.runtimeError,
                    jsonMode: jsonMode
                )
                return CLIExitCode.runtimeError
            }
        }

        guard parsed.bools.contains("--headless") else {
            emitError(
                "目标主机在 WinInMac GUI 中没有活跃会话。请先在 GUI 打开会话，或追加 --headless 在无头会话中注入输入。",
                exitCode: CLIExitCode.runtimeError,
                jsonMode: jsonMode
            )
            return CLIExitCode.runtimeError
        }

        let password: String
        do {
            password = try resolvePassword(profile: targetSpec.profile, values: parsed.values, bools: parsed.bools)
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.authOrCertError, jsonMode: jsonMode)
            return CLIExitCode.authOrCertError
        }

        do {
            let shot = try HeadlessRDPSession.performInputBatch(
                profile: targetSpec.profile,
                password: password,
                steps: steps,
                width: parsed.values["--width"].flatMap(Int.init) ?? 1280,
                height: parsed.values["--height"].flatMap(Int.init) ?? 800,
                screenshotAfter: screenshotAfter,
                maxWidth: maxWidth,
                timeoutSeconds: parsed.values["--timeout"].flatMap(Int.init) ?? max(25, Int(totalSleepSeconds.rounded(.up)) + 20),
                trustUnknownCert: parsed.bools.contains("--trust-cert"),
                trustChangedCert: parsed.bools.contains("--trust-changed-cert")
            )
            CLIAuditLogger.record(
                action: "input",
                target: targetSpec.label,
                transport: "rdp-headless",
                command: "\(steps.count) step(s)",
                exitCode: 0,
                durationMs: 0
            )
            if let shot {
                return writeScreenshotOutput(
                    pngData: shot.pngData,
                    width: shot.width,
                    height: shot.height,
                    originalWidth: shot.originalWidth,
                    originalHeight: shot.originalHeight,
                    transport: "rdp-headless",
                    outPath: outPath,
                    jsonMode: jsonMode
                )
            }
            if jsonMode {
                printJSON(["ok": true, "transport": "rdp-headless", "stepsCount": steps.count])
            } else {
                print("已通过无头 RDP 发送 \(steps.count) 个输入动作。")
            }
            return CLIExitCode.success
        } catch let rdpErr as HeadlessRDPError {
            let code: Int32 = switch rdpErr {
            case .authenticationFailed, .certificateUntrusted: CLIExitCode.authOrCertError
            case .timedOut: CLIExitCode.timeout
            default: CLIExitCode.runtimeError
            }
            emitError(rdpErr.localizedDescription, exitCode: code, jsonMode: jsonMode)
            return code
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
            return CLIExitCode.runtimeError
        }
    }

    private static func handleRail(args: [String], jsonMode: Bool) -> Int32 {
        let parsed: ParsedFlags
        do {
            parsed = try parseFlags(args, valueFlags: ["--args", "--cwd"], boolFlags: ["--json", "--help", "-h"])
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        if parsed.bools.contains("--help") || parsed.bools.contains("-h") || parsed.positionals.count < 2 {
            print("用法:\n  wininmac rail windows <target> [--json]\n  wininmac rail launch <target> <program> [--args \"...\"] [--cwd \"...\"] [--json]\n  wininmac rail disconnect <target> [--json]")
            return parsed.bools.contains("--help") || parsed.bools.contains("-h") ? CLIExitCode.success : CLIExitCode.usageError
        }

        let sub = parsed.positionals[0].lowercased()
        let targetName = parsed.positionals[1]
        let targetSpec: ResolvedTarget
        do {
            targetSpec = try resolveTarget(positionals: [targetName], values: [:])
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        do {
            switch sub {
            case "windows":
                let resp = try LocalIPCClient.send(IPCRequest(action: .railWindows, profileID: targetSpec.profile.id.uuidString))
                guard resp.ok else {
                    emitError(resp.error ?? "获取 RAIL 窗口失败", exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
                    return CLIExitCode.runtimeError
                }
                let windows = resp.railWindows ?? []
                if jsonMode {
                    printEncodable(windows)
                } else if windows.isEmpty {
                    print("当前没有可见的 RemoteApp 窗口。")
                } else {
                    for w in windows {
                        print("[\(w.windowId)] \(w.title) (\(w.width)x\(w.height) @ \(w.x),\(w.y))\(w.isMinimized ? " [minimized]" : "")")
                    }
                }
                return CLIExitCode.success

            case "launch":
                guard parsed.positionals.count >= 3 else {
                    emitError("缺少要启动的 Windows 程序路径或 ||别名。", exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
                    return CLIExitCode.usageError
                }
                let program = parsed.positionals[2]
                let resp = try LocalIPCClient.send(IPCRequest(
                    action: .railLaunch,
                    profileID: targetSpec.profile.id.uuidString,
                    program: program,
                    arguments: parsed.values["--args"],
                    workingDirectory: parsed.values["--cwd"]
                ))
                guard resp.ok else {
                    emitError(resp.error ?? "启动 RemoteApp 失败", exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
                    return CLIExitCode.runtimeError
                }
                if jsonMode {
                    printJSON(["ok": true, "program": program])
                } else {
                    print("已发送 RemoteApp 启动请求：\(program)")
                }
                return CLIExitCode.success

            case "disconnect":
                let resp = try LocalIPCClient.send(IPCRequest(action: .disconnect, profileID: targetSpec.profile.id.uuidString))
                guard resp.ok else {
                    emitError(resp.error ?? "断开连接失败", exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
                    return CLIExitCode.runtimeError
                }
                if jsonMode {
                    printJSON(["ok": true])
                } else {
                    print("已断开连接。")
                }
                return CLIExitCode.success

            default:
                emitError("不支持的 rail 子命令：\(sub)", exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
                return CLIExitCode.usageError
            }
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
            return CLIExitCode.runtimeError
        }
    }

    private static func handleSSHKeygen(args: [String], jsonMode: Bool) -> Int32 {
        let parsed: ParsedFlags
        do {
            parsed = try parseFlags(args, valueFlags: ["--path", "--comment"], boolFlags: ["--force", "--json", "--help", "-h"])
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        if parsed.bools.contains("--help") || parsed.bools.contains("-h") {
            print("用法: wininmac ssh-keygen [--path ~/.ssh/wininmac_ed25519] [--comment \"...\"] [--force] [--json]")
            return CLIExitCode.success
        }

        let targetURL = parsed.values["--path"].map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath)
        } ?? SSHKeyManager.defaultManagedPrivateKeyURL

        do {
            let info = try SSHKeyManager.generateEd25519KeyPair(
                at: targetURL,
                comment: parsed.values["--comment"],
                force: parsed.bools.contains("--force")
            )
            if jsonMode {
                struct KeyOut: Codable {
                    let ok: Bool
                    let privateKeyPath: String
                    let publicKeyPath: String
                    let publicKey: String
                }
                printEncodable(KeyOut(
                    ok: true,
                    privateKeyPath: info.privateKeyPath,
                    publicKeyPath: info.publicKeyPath,
                    publicKey: info.publicKeyContent
                ))
            } else {
                print("SSH Ed25519 密钥已就绪：")
                print("  私钥: \(info.privateKeyPath)")
                print("  公钥: \(info.publicKeyPath)")
                print("  公钥内容: \(info.publicKeyContent)")
            }
            return CLIExitCode.success
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
            return CLIExitCode.runtimeError
        }
    }

    private static func handleSSHSetup(args: [String], jsonMode: Bool) -> Int32 {
        let parsed: ParsedFlags
        do {
            parsed = try parseFlags(args, valueFlags: [
                "--pubkey",
                "--identity",
                "--host",
                "--port",
                "--ssh-port",
                "--user",
                "--password-env",
                "--timeout"
            ], boolFlags: [
                "--password-stdin",
                "--apply",
                "--generate-key",
                "--keep-password-auth",
                "--no-pubkey",
                "--no-default-shell",
                "--trust-cert",
                "--trust-changed-cert",
                "--json",
                "--help", "-h"
            ])
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        if parsed.bools.contains("--help") || parsed.bools.contains("-h") {
            print("""
            用法:
              wininmac ssh-setup [<target>] [--ssh-port 22] [--pubkey <key_or_path>] [--generate-key] [--keep-password-auth] [--apply] [--json]
            说明:
              默认生成「仅允许密钥/证书登录（禁用密码登录）」的 Windows OpenSSH 加固脚本；
              若指定了 <target>，会自动采用该主机配置的 SSH 端口（默认 22）与私钥对应公钥；
              追加 --apply 时，会通过 WinInMac 无头 RDP RAIL 自动在目标主机执行该配置。
            """)
            return CLIExitCode.success
        }

        let hasExplicitTarget = !parsed.positionals.isEmpty || parsed.values["--host"] != nil
        var resolvedTargetSpec: ResolvedTarget?
        if hasExplicitTarget {
            do {
                resolvedTargetSpec = try resolveTarget(positionals: parsed.positionals, values: parsed.values)
            } catch {
                emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
                return CLIExitCode.usageError
            }
        }

        let sshPort: Int
        if let portStr = parsed.values["--ssh-port"] {
            guard let p = Int(portStr), (1...65535).contains(p) else {
                emitError("SSH 端口需在 1 到 65535 之间：\(portStr)", exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
                return CLIExitCode.usageError
            }
            sshPort = p
        } else {
            sshPort = resolvedTargetSpec?.profile.sshPort ?? 22
        }

        let publicKey: String?
        if parsed.bools.contains("--no-pubkey") {
            publicKey = nil
        } else if let explicit = parsed.values["--pubkey"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !explicit.isEmpty {
            let expanded = (explicit as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded),
               let content = try? String(contentsOfFile: expanded, encoding: .utf8) {
                publicKey = content.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                publicKey = explicit
            }
        } else if let detected = SSHKeyManager.detectBestLocalKey(
            preferredPrivateKeyPath: resolvedTargetSpec?.profile.effectiveSSHIdentityFile ?? parsed.values["--identity"]
        ) {
            publicKey = detected.publicKeyContent
        } else if parsed.bools.contains("--generate-key") {
            do {
                let generated = try SSHKeyManager.generateEd25519KeyPair()
                publicKey = generated.publicKeyContent
            } catch {
                emitError(error.localizedDescription, exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
                return CLIExitCode.runtimeError
            }
        } else {
            emitError(
                "未在本机 ~/.ssh 中检测到 SSH 公钥（wininmac_ed25519.pub / id_ed25519.pub / id_rsa.pub）。为确保 SSH 仅使用密钥认证、禁止密码登录，请先运行 `wininmac ssh-keygen` 或追加 `--generate-key`。",
                exitCode: CLIExitCode.usageError,
                jsonMode: jsonMode
            )
            return CLIExitCode.usageError
        }

        let setDefaultShell = !parsed.bools.contains("--no-default-shell")
        let disablePasswordAuth = !parsed.bools.contains("--keep-password-auth")
        let setupScript = SSHSetupScriptBuilder.buildSetupScript(
            publicKey: publicKey,
            port: sshPort,
            disablePasswordAuth: disablePasswordAuth,
            setDefaultShellToPowerShell: setDefaultShell
        )

        if !parsed.bools.contains("--apply") {
            let oneLiner = PowerShellCommandBuilder.buildRemoteCommandLine(script: setupScript, shell: .powershell)
            if jsonMode {
                struct SetupOut: Codable {
                    let ok: Bool
                    let applied: Bool
                    let sshPort: Int
                    let passwordAuthDisabled: Bool
                    let hasPublicKey: Bool
                    let script: String
                    let encodedOneLiner: String
                }
                printEncodable(SetupOut(
                    ok: true,
                    applied: false,
                    sshPort: sshPort,
                    passwordAuthDisabled: disablePasswordAuth && (publicKey != nil),
                    hasPublicKey: publicKey != nil,
                    script: setupScript,
                    encodedOneLiner: oneLiner
                ))
            } else {
                print("# 请在远端 Windows 管理员 PowerShell 中执行以下脚本（端口=\(sshPort)，仅密钥/证书登录；或追加 --apply 自动部署）：\n")
                print(setupScript)
            }
            return CLIExitCode.success
        }

        guard let targetSpec = resolvedTargetSpec else {
            emitError("使用 --apply 时必须指定目标主机（连接名称或 --host / --user）。", exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        let password: String
        do {
            password = try resolvePassword(profile: targetSpec.profile, values: parsed.values, bools: parsed.bools)
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.authOrCertError, jsonMode: jsonMode)
            return CLIExitCode.authOrCertError
        }

        do {
            let res = try HeadlessRDPSession.executePowerShell(
                profile: targetSpec.profile,
                password: password,
                script: setupScript,
                shell: .powershell,
                timeoutSeconds: parsed.values["--timeout"].flatMap(Int.init) ?? 90,
                trustUnknownCert: parsed.bools.contains("--trust-cert"),
                trustChangedCert: parsed.bools.contains("--trust-changed-cert")
            )
            CLIAuditLogger.record(
                action: "ssh-setup",
                target: targetSpec.label,
                transport: res.transport,
                command: "OpenSSH Server setup (port=\(sshPort), keyOnly=\(disablePasswordAuth && publicKey != nil))",
                exitCode: res.exitCode,
                durationMs: res.durationMs
            )
            return outputExecResult(res, jsonMode: jsonMode)
        } catch let rdpErr as HeadlessRDPError {
            let code: Int32 = switch rdpErr {
            case .authenticationFailed, .certificateUntrusted: CLIExitCode.authOrCertError
            case .timedOut: CLIExitCode.timeout
            default: CLIExitCode.runtimeError
            }
            emitError(rdpErr.localizedDescription, exitCode: code, jsonMode: jsonMode)
            return code
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
            return CLIExitCode.runtimeError
        }
    }

    private static func handleTest(args: [String], jsonMode: Bool) -> Int32 {
        let parsed: ParsedFlags
        do {
            parsed = try parseFlags(args, valueFlags: [
                "--host", "--port", "--user", "--ssh-host", "--ssh-port", "--ssh-user", "--identity", "--cert", "--timeout"
            ], boolFlags: [
                "--json", "--help", "-h"
            ])
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        if parsed.bools.contains("--help") || parsed.bools.contains("-h") {
            print("用法: wininmac test <target> [--timeout <sec>] [--json]")
            return CLIExitCode.success
        }

        let targetSpec: ResolvedTarget
        do {
            targetSpec = try resolveTarget(positionals: parsed.positionals, values: parsed.values)
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        let profile = targetSpec.profile
        let timeoutSec = TimeInterval(parsed.values["--timeout"].flatMap(Int.init) ?? 3)
        let activeSession = findActiveGUISession(profileID: profile.id)
        let sshPortOpen = profile.sshEnabled && SSHPowerShellRunner.probeTCP(
            host: profile.effectiveSSHHost,
            port: profile.sshPort,
            timeoutSeconds: timeoutSec
        )
        let rdpPortOpen = SSHPowerShellRunner.probeTCP(
            host: profile.host,
            port: profile.port,
            timeoutSeconds: timeoutSec
        )

        var sshAuthReady = false
        var sshError: String?
        if sshPortOpen {
            do {
                let res = try SSHPowerShellRunner.execute(
                    host: profile.effectiveSSHHost,
                    port: profile.sshPort,
                    username: profile.effectiveSSHUsername,
                    identityFile: profile.effectiveSSHIdentityFile,
                    certificateFile: profile.effectiveSSHCertificateFile,
                    script: "Write-Output 'WININMAC_OK'",
                    shell: .powershell,
                    connectTimeoutSeconds: max(1, Int(timeoutSec)),
                    timeoutSeconds: max(5, Int(timeoutSec) + 5)
                )
                sshAuthReady = (res.exitCode == 0 && res.stdout.contains("WININMAC_OK"))
                if !sshAuthReady && !res.stderr.isEmpty {
                    sshError = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } catch {
                sshError = error.localizedDescription
            }
        }

        let keychainSaved = (try? KeychainStore.shared.loadPassword(for: profile.id))?.isEmpty == false

        if jsonMode {
            struct TestOut: Codable {
                let ok: Bool
                let target: String
                let sshEnabled: Bool
                let sshPortReachable: Bool
                let sshAuthReady: Bool
                let sshError: String?
                let rdpPortReachable: Bool
                let keychainPasswordSaved: Bool
                let activeSession: IPCSessionSummary?
            }
            printEncodable(TestOut(
                ok: sshAuthReady || rdpPortOpen || activeSession != nil,
                target: targetSpec.label,
                sshEnabled: profile.sshEnabled,
                sshPortReachable: sshPortOpen,
                sshAuthReady: sshAuthReady,
                sshError: sshError,
                rdpPortReachable: rdpPortOpen,
                keychainPasswordSaved: keychainSaved,
                activeSession: activeSession
            ))
        } else {
            print("目标: \(targetSpec.label) (\(profile.hostDisplay))")
            print("  SSH 端口 (\(profile.effectiveSSHHost):\(profile.sshPort)): \(profile.sshEnabled ? (sshPortOpen ? "可达" : "不可达") : "已禁用")")
            if sshPortOpen {
                print("  SSH 免密执行: \(sshAuthReady ? "就绪" : "失败 (\(sshError ?? "未知错误"))")")
            }
            print("  RDP 端口 (\(profile.hostDisplay)): \(rdpPortOpen ? "可达" : "不可达")")
            print("  钥匙串密码: \(keychainSaved ? "已保存" : "未保存")")
            if let activeSession {
                print("  GUI 活跃会话: \(activeSession.mode) (\(activeSession.state))")
            } else {
                print("  GUI 活跃会话: 无")
            }
        }
        return (sshAuthReady || rdpPortOpen || activeSession != nil) ? CLIExitCode.success : CLIExitCode.runtimeError
    }

    private static func handlePrompt(args: [String], jsonMode: Bool) -> Int32 {
        let parsed: ParsedFlags
        do {
            parsed = try parseFlags(args, valueFlags: ["--target", "--cmd-name"], boolFlags: ["--json", "--help", "-h"])
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        if parsed.bools.contains("--help") || parsed.bools.contains("-h") {
            print("用法: wininmac prompt [--target <name>] [--cmd-name wininmac] [--json]")
            return CLIExitCode.success
        }

        var profiles = loadSavedProfiles()
        if let target = parsed.values["--target"], !target.isEmpty {
            do {
                let single = try ProfileResolver.resolve(target: target, in: profiles)
                profiles = [single]
            } catch {
                emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
                return CLIExitCode.usageError
            }
        }

        let cmdName = parsed.values["--cmd-name"] ?? CLIInstaller.defaultBinaryName
        let prompt = AIAgentPromptGenerator.generate(profiles: profiles, cliCommand: cmdName)
        if jsonMode {
            printJSON(["ok": true, "prompt": prompt, "profileCount": profiles.count])
        } else {
            print(prompt)
        }
        return CLIExitCode.success
    }

    private static func handleInstallCLI(args: [String], jsonMode: Bool) -> Int32 {
        let parsed: ParsedFlags
        do {
            parsed = try parseFlags(args, valueFlags: ["--dir", "--name"], boolFlags: ["--add-to-path", "--json", "--help", "-h"])
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        if parsed.bools.contains("--help") || parsed.bools.contains("-h") {
            print("用法: wininmac install-cli [--dir ~/.local/bin] [--name wininmac] [--add-to-path] [--json]")
            return CLIExitCode.success
        }

        let rawDir = parsed.values["--dir"] ?? CLIInstaller.defaultDirectoryPath
        let binDir = URL(fileURLWithPath: (rawDir as NSString).expandingTildeInPath, isDirectory: true)
        let name = parsed.values["--name"] ?? CLIInstaller.defaultBinaryName

        do {
            var status = try CLIInstaller.install(directory: binDir, name: name)
            var zshrcUpdated = false
            if parsed.bools.contains("--add-to-path") {
                zshrcUpdated = try CLIInstaller.ensureDirectoryInZshrc(directory: binDir)
                status = CLIInstaller.inspectStatus(directory: binDir, name: name)
            }

            let wrapperPath: String
            let exePath: String
            switch status {
            case .installedValid(let w, let e, _), .installedStale(let w, _, let e, _):
                wrapperPath = w
                exePath = e
            case .notInstalled(let d):
                wrapperPath = d
                exePath = CLIInstaller.currentExecutablePath()
            }

            if jsonMode {
                struct InstallOut: Codable {
                    let ok: Bool
                    let wrapperPath: String
                    let executablePath: String
                    let inPath: Bool
                    let zshrcUpdated: Bool
                }
                printEncodable(InstallOut(
                    ok: true,
                    wrapperPath: wrapperPath,
                    executablePath: exePath,
                    inPath: status.inShellPath,
                    zshrcUpdated: zshrcUpdated
                ))
            } else {
                print("已安装 CLI 入口：\(wrapperPath)")
                print("指向可执行文件：\(exePath)")
                if zshrcUpdated {
                    print("已自动写入 ~/.zshrc，新开终端即可使用 `\(name)`。")
                } else if !status.inShellPath {
                    print("提示：请将 \(binDir.path) 加入 PATH，例如：\n  export PATH=\"\(binDir.path):$PATH\"")
                }
            }
            return CLIExitCode.success
        } catch {
            emitError("安装 CLI 失败：\(error.localizedDescription)", exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
            return CLIExitCode.runtimeError
        }
    }

    private static func handleUninstallCLI(args: [String], jsonMode: Bool) -> Int32 {
        let parsed: ParsedFlags
        do {
            parsed = try parseFlags(args, valueFlags: ["--dir", "--name"], boolFlags: ["--json", "--help", "-h"])
        } catch {
            emitError(error.localizedDescription, exitCode: CLIExitCode.usageError, jsonMode: jsonMode)
            return CLIExitCode.usageError
        }

        if parsed.bools.contains("--help") || parsed.bools.contains("-h") {
            print("用法: wininmac uninstall-cli [--dir ~/.local/bin] [--name wininmac] [--json]")
            return CLIExitCode.success
        }

        let rawDir = parsed.values["--dir"] ?? CLIInstaller.defaultDirectoryPath
        let binDir = URL(fileURLWithPath: (rawDir as NSString).expandingTildeInPath, isDirectory: true)
        let name = parsed.values["--name"] ?? CLIInstaller.defaultBinaryName

        do {
            let removed = try CLIInstaller.uninstall(directory: binDir, name: name)
            if jsonMode {
                printJSON(["ok": true, "removed": removed, "path": binDir.appendingPathComponent(name).path])
            } else {
                print(removed ? "已移除 CLI 入口：\(binDir.appendingPathComponent(name).path)" : "未找到已安装的 CLI 入口。")
            }
            return CLIExitCode.success
        } catch {
            emitError("卸载 CLI 失败：\(error.localizedDescription)", exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
            return CLIExitCode.runtimeError
        }
    }

    // MARK: - Helpers

    private struct ParsedFlags {
        var positionals: [String] = []
        var values: [String: String] = [:]
        var bools: Set<String> = []
    }

    private struct ResolvedTarget {
        let label: String
        let profile: ConnectionProfile
    }

    private static func parseFlags(
        _ args: [String],
        valueFlags: Set<String>,
        boolFlags: Set<String>
    ) throws -> ParsedFlags {
        var out = ParsedFlags()
        var idx = 0
        var endOfFlags = false
        while idx < args.count {
            let arg = args[idx]
            if !endOfFlags && arg == "--" {
                endOfFlags = true
                idx += 1
                continue
            }
            if !endOfFlags && valueFlags.contains(arg) {
                guard idx + 1 < args.count else {
                    throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "参数 \(arg) 缺少值"])
                }
                out.values[arg] = args[idx + 1]
                idx += 2
                continue
            }
            if !endOfFlags && boolFlags.contains(arg) {
                out.bools.insert(arg)
                idx += 1
                continue
            }
            if !endOfFlags && (arg == "--password" || arg.hasPrefix("--password=")) {
                throw NSError(
                    domain: "WinInMacCLI",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "出于安全原因不支持 --password 明文参数（会暴露在进程列表与历史记录中）。请使用 WinInMac 钥匙串保存密码，或通过 WININMAC_PASSWORD / --password-env / --password-stdin 提供。"]
                )
            }
            if !endOfFlags && arg.hasPrefix("-") && Int(arg) == nil {
                throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "未知参数：\(arg)"])
            }
            out.positionals.append(arg)
            idx += 1
        }
        return out
    }

    private static func loadSavedProfiles() -> [ConnectionProfile] {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let fileURL = appSupport
            .appendingPathComponent("WinInMac", isDirectory: true)
            .appendingPathComponent("connections.json")
        guard let data = try? Data(contentsOf: fileURL) else {
            return []
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ConnectionProfile].self, from: data)) ?? []
    }

    private static func resolveTarget(positionals: [String], values: [String: String]) throws -> ResolvedTarget {
        if let explicitHost = values["--host"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicitHost.isEmpty {
            let user = values["--user"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !user.isEmpty else {
                throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "使用 --host 时必须同时指定 --user"])
            }
            let rdpPort = values["--port"].flatMap(Int.init) ?? 3389
            let sshPort = values["--ssh-port"].flatMap(Int.init) ?? 22
            let profile = ConnectionProfile(
                name: explicitHost,
                host: explicitHost,
                port: rdpPort,
                username: user,
                savePassword: false,
                sshEnabled: true,
                sshHost: values["--ssh-host"],
                sshPort: sshPort,
                sshUsername: values["--ssh-user"],
                sshIdentityFile: values["--identity"],
                sshCertificateFile: values["--cert"]
            )
            return ResolvedTarget(label: explicitHost, profile: profile)
        }

        guard let target = positionals.first?.trimmingCharacters(in: .whitespacesAndNewlines),
              !target.isEmpty else {
            throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "缺少目标主机名称/IP/UUID（或传入 --host 与 --user）。"])
        }

        let profiles = loadSavedProfiles()
        var resolved = try ProfileResolver.resolve(target: target, in: profiles)
        if let sshHost = values["--ssh-host"] { resolved.sshHost = sshHost }
        if let sshPortStr = values["--ssh-port"], let p = Int(sshPortStr) { resolved.sshPort = p }
        if let sshUser = values["--ssh-user"] { resolved.sshUsername = sshUser }
        if let identity = values["--identity"] { resolved.sshIdentityFile = identity }
        if let cert = values["--cert"] { resolved.sshCertificateFile = cert }
        return ResolvedTarget(label: resolved.displayName, profile: resolved)
    }

    private static func resolveExecScript(parsed: ParsedFlags) throws -> String {
        if let cmd = parsed.values["--cmd"] ?? parsed.values["-c"] {
            return cmd
        }
        if let filePath = parsed.values["--file"] ?? parsed.values["-f"] {
            let expanded = (filePath as NSString).expandingTildeInPath
            return try String(contentsOfFile: expanded, encoding: .utf8)
        }
        if parsed.bools.contains("--stdin") {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
                throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "标准输入为空。"])
            }
            return text
        }
        let commandPositionals: [String]
        if parsed.values["--host"] != nil {
            commandPositionals = parsed.positionals
        } else {
            commandPositionals = Array(parsed.positionals.dropFirst())
        }
        let joined = commandPositionals.joined(separator: " ")
        guard !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "缺少要执行的命令（可传入命令参数、--file 或 --stdin）。"])
        }
        return joined
    }

    private static func resolvePassword(profile: ConnectionProfile, values: [String: String], bools: Set<String> = []) throws -> String {
        if bools.contains("--password-stdin") {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            if let text = String(data: data, encoding: .utf8) {
                let firstLine = text.components(separatedBy: .newlines).first ?? ""
                if !firstLine.isEmpty {
                    return firstLine
                }
            }
            throw NSError(
                domain: "WinInMacCLI",
                code: Int(CLIExitCode.authOrCertError),
                userInfo: [NSLocalizedDescriptionKey: "--password-stdin 未读取到有效密码。"]
            )
        }
        if let envName = values["--password-env"],
           let envVal = ProcessInfo.processInfo.environment[envName],
           !envVal.isEmpty {
            return envVal
        }
        if let envVal = ProcessInfo.processInfo.environment["WININMAC_PASSWORD"], !envVal.isEmpty {
            return envVal
        }
        if let saved = try? KeychainStore.shared.loadPassword(for: profile.id), !saved.isEmpty {
            return saved
        }
        if isatty(STDIN_FILENO) != 0,
           let cPass = getpass("Windows 密码 (\(profile.username)@\(profile.hostDisplay)): ") {
            let promptPass = String(cString: cPass)
            if !promptPass.isEmpty {
                return promptPass
            }
        }
        throw NSError(
            domain: "WinInMacCLI",
            code: Int(CLIExitCode.authOrCertError),
            userInfo: [NSLocalizedDescriptionKey: "未找到「\(profile.displayName)」的钥匙串密码。请在 WinInMac 中勾选保存密码，或通过 WININMAC_PASSWORD / --password-env / --password-stdin 提供。"]
        )
    }

    private static func findActiveGUISession(profileID: UUID) -> IPCSessionSummary? {
        guard let resp = try? LocalIPCClient.send(IPCRequest(action: .listSessions), timeoutSeconds: 1.5),
              resp.ok,
              let sessions = resp.sessions else {
            return nil
        }
        return sessions.first { $0.profileID.caseInsensitiveCompare(profileID.uuidString) == .orderedSame }
    }

    private static func parseInputSteps(positionals: [String], values: [String: String], bools: Set<String> = []) throws -> [IPCInputStep] {
        if let jsonStr = values["--json-steps"] {
            return try JSONDecoder().decode([IPCInputStep].self, from: Data(jsonStr.utf8))
        }
        if let filePath = values["--steps-file"] {
            let expanded = (filePath as NSString).expandingTildeInPath
            let data = try Data(contentsOf: URL(fileURLWithPath: expanded))
            return try JSONDecoder().decode([IPCInputStep].self, from: data)
        }
        guard let action = positionals.first?.lowercased() else {
            throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "缺少 input 动作（click / double-click / right-click / move / drag / scroll / key / type / batch）。"])
        }
        let args = Array(positionals.dropFirst())
        switch action {
        case "batch":
            guard let jsonStr = args.first, !jsonStr.isEmpty else {
                throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "batch 需要 JSON 步骤数组，或使用 --json-steps / --steps-file。"])
            }
            return try JSONDecoder().decode([IPCInputStep].self, from: Data(jsonStr.utf8))

        case "click", "double-click", "right-click", "move":
            guard args.count >= 2, let x = Int(args[0]), let y = Int(args[1]) else {
                throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "\(action) 需要 <x> <y> 坐标参数。"])
            }
            let kind: IPCInputStep.Kind = switch action {
            case "click":
                if bools.contains("--right") { .rightClick }
                else if bools.contains("--double") { .doubleClick }
                else { .click }
            case "double-click": .doubleClick
            case "right-click": .rightClick
            default: .move
            }
            return [IPCInputStep(kind: kind, x: x, y: y)]

        case "drag":
            guard args.count >= 4,
                  let x1 = Int(args[0]), let y1 = Int(args[1]),
                  let x2 = Int(args[2]), let y2 = Int(args[3]) else {
                throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "drag 需要 <x1> <y1> <x2> <y2> 参数。"])
            }
            return [IPCInputStep(kind: .drag, x: x1, y: y1, toX: x2, toY: y2)]

        case "scroll":
            guard args.count >= 3, let x = Int(args[0]), let y = Int(args[1]), let delta = Int(args[2]) else {
                throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "scroll 需要 <x> <y> <delta> 参数。"])
            }
            return [IPCInputStep(kind: .scroll, x: x, y: y, delta: delta)]

        case "key":
            guard let combo = args.first, !combo.isEmpty else {
                throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "key 需要组合键参数，例如 ctrl+shift+esc 或 win+r。"])
            }
            _ = try KeyComboParser.parse(combo)
            return [IPCInputStep(kind: .key, keyCombo: combo)]

        case "type":
            let text = args.joined(separator: " ")
            guard !text.isEmpty else {
                throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "type 需要输入文本。"])
            }
            return [IPCInputStep(kind: .type, text: text)]

        default:
            throw NSError(domain: "WinInMacCLI", code: 2, userInfo: [NSLocalizedDescriptionKey: "未知 input 动作：\(action)"])
        }
    }

    private static func outputExecResult(_ res: CLIExecResult, jsonMode: Bool) -> Int32 {
        if jsonMode {
            printEncodable(res)
        } else {
            if !res.stdout.isEmpty {
                FileHandle.standardOutput.write(Data(res.stdout.utf8))
                if !res.stdout.hasSuffix("\n") {
                    print("")
                }
            }
            if !res.stderr.isEmpty {
                FileHandle.standardError.write(Data(res.stderr.utf8))
                if !res.stderr.hasSuffix("\n") {
                    FileHandle.standardError.write(Data("\n".utf8))
                }
            }
        }
        return res.exitCode
    }

    private static func writeScreenshotOutput(
        pngData: Data,
        width: Int,
        height: Int,
        originalWidth: Int,
        originalHeight: Int,
        transport: String,
        outPath: String,
        jsonMode: Bool
    ) -> Int32 {
        let outURL = URL(fileURLWithPath: (outPath as NSString).expandingTildeInPath)
        do {
            try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try pngData.write(to: outURL, options: .atomic)
        } catch {
            emitError("保存截图失败：\(error.localizedDescription)", exitCode: CLIExitCode.runtimeError, jsonMode: jsonMode)
            return CLIExitCode.runtimeError
        }

        if jsonMode {
            struct ShotOut: Codable {
                let ok: Bool
                let path: String
                let width: Int
                let height: Int
                let originalWidth: Int
                let originalHeight: Int
                let bytes: Int
                let transport: String
            }
            printEncodable(ShotOut(
                ok: true,
                path: outURL.path,
                width: width,
                height: height,
                originalWidth: originalWidth,
                originalHeight: originalHeight,
                bytes: pngData.count,
                transport: transport
            ))
        } else {
            print("\(outURL.path) (\(width)x\(height), \(pngData.count) bytes, \(transport))")
        }
        return CLIExitCode.success
    }

    private static func emitError(_ message: String, hint: String? = nil, exitCode: Int32, jsonMode: Bool) {
        if jsonMode {
            printEncodable(CLIErrorEnvelope(ok: false, exitCode: exitCode, error: message, hint: hint))
        } else {
            FileHandle.standardError.write(Data("错误: \(message)\n".utf8))
            if let hint {
                FileHandle.standardError.write(Data("提示: \(hint)\n".utf8))
            }
        }
    }

    private static func printEncodable<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(value),
           let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    private static func printJSON(_ dict: [String: Any]) {
        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    // MARK: - Usage Text

    private static func printUsage() {
        print("""
        WinInMac CLI — 面向 AI 与自动化的 Windows 远程管理命令行

        用法:
          wininmac <command> [options]

        核心命令:
          ls [--json]                                列出已保存的连接及活跃 GUI 会话状态
          status [--json]                            查看 WinInMac GUI 与 Local IPC 状态
          test <target> [--json]                     检测 SSH / RDP 连通性与可用传输方式
          exec <target> "<ps>" [options]             执行 PowerShell / pwsh / cmd（SSH 优先，按需回退 RAIL）
          screenshot <target> [--out <png>]          截取远端桌面画面（优先复用活跃会话，无会话时无头截取）
          input <target> <action> ...                注入鼠标/键盘动作（支持 batch 与 --screenshot-after）
          rail windows|launch|disconnect <target>    控制当前 GUI 中的 RemoteApp 会话
          ssh-keygen [--path ~/.ssh/wininmac_ed25519] 生成本机 Ed25519 密钥对（用于免密登录 Windows）
          ssh-setup [<target>] [--ssh-port 22] [--apply] 生成/部署「仅密钥登录」的 Windows OpenSSH 配置
          prompt [--target <name>] [--json]          输出可复制给 AI Agent 的接入提示词
          install-cli [--dir ~/.local/bin]           在 PATH 中安装 `wininmac` 快捷启动脚本
          uninstall-cli [--dir ~/.local/bin]         卸载 `wininmac` 快捷启动脚本
          version [--json]                           显示版本与 IPC Socket 路径

        常用示例:
          wininmac exec "办公室台式机" "Get-Service | Where-Object Status -eq Running | ConvertTo-Json" --json
          wininmac screenshot "办公室台式机" --out /tmp/win.png --max-width 1280
          wininmac input "办公室台式机" click 420 310 --screenshot-after --out /tmp/after.png
          wininmac ssh-setup "办公室台式机" --apply
        """)
    }

    private static func printExecUsage() {
        print("""
        用法:
          wininmac exec <target> "<script>" [options]
          wininmac exec <target> --file <script.ps1> [options]
          wininmac exec <target> --stdin [options]

        选项:
          --shell powershell|pwsh|cmd    远端解释器（默认 powershell）
          --transport auto|ssh|rail      传输通道（默认 auto：SSH 优先，失败再回退 RAIL）
          --cwd <remotePath>             远端工作目录
          --timeout <sec>                执行超时秒数（默认 30）
          --ssh-connect-timeout <sec>    SSH 建连超时秒数（默认 3）
          --password-env <VAR>           从指定环境变量读取密码（无头 RDP 回退时）
          --password-stdin               从标准输入首行读取密码（不可与 --stdin 同时使用）
          --allow-hijack                 若 GUI 桌面会话在线，允许无头 RAIL 强制接管（谨慎）
          --yes / --allow-dangerous      确认执行高危关机/断网/删系统目录命令
          --trust-cert                   无头模式下首次连接自动信任 TLS 证书
          --json                         输出结构化 JSON（exitCode/stdout/stderr/transport/durationMs）
        """)
    }

    private static func printScreenshotUsage() {
        print("""
        用法:
          wininmac screenshot <target> [--out <path>] [--max-width <px>] [--wait <sec>] [--width <w>] [--height <h>] [--trust-cert] [--json]
        """)
    }

    private static func printInputUsage() {
        print("""
        用法:
          wininmac input <target> click <x> <y> [--right|--double] [--screenshot-after] [--out <path>] [--headless] [--json]
          wininmac input <target> double-click <x> <y>
          wininmac input <target> right-click <x> <y>
          wininmac input <target> move <x> <y>
          wininmac input <target> drag <x1> <y1> <x2> <y2>
          wininmac input <target> scroll <x> <y> <delta>
          wininmac input <target> key <combo>          例如: ctrl+shift+esc, win+r, alt+f4, enter
          wininmac input <target> type "<text>"        使用 Unicode 键盘事件发送中英文文本
          wininmac input <target> batch '[...]' [--screenshot-after]
          wininmac input <target> batch --json-steps '[...]' [--screenshot-after]
        """)
    }
}
