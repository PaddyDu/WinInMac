import Darwin
import Foundation

public struct CLIExecResult: Codable, Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String
    public let transport: String
    public let durationMs: Int
    public let timedOut: Bool

    public init(
        exitCode: Int32,
        stdout: String,
        stderr: String,
        transport: String,
        durationMs: Int,
        timedOut: Bool = false
    ) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
        self.transport = transport
        self.durationMs = durationMs
        self.timedOut = timedOut
    }
}

public enum SSHRunnerError: Error, LocalizedError, Equatable {
    case transportUnavailable(String)
    case authenticationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .transportUnavailable(let msg), .authenticationFailed(let msg):
            return msg
        }
    }
}

public enum SSHPowerShellRunner {
    private static let maxOutputBytes = 4 * 1024 * 1024

    public static func validateTarget(host: String, username: String) throws {
        let invalidSet = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        if host.rangeOfCharacter(from: invalidSet) != nil ||
            username.rangeOfCharacter(from: invalidSet) != nil {
            throw SSHRunnerError.transportUnavailable("SSH 主机或用户名包含无效的空白或控制字符。")
        }
        guard !host.isEmpty, !username.isEmpty else {
            throw SSHRunnerError.transportUnavailable("SSH 主机或用户名不能为空。")
        }
        guard !host.hasPrefix("-"), !username.hasPrefix("-") else {
            throw SSHRunnerError.transportUnavailable("SSH 主机或用户名不能以 '-' 开头。")
        }
        guard !host.contains("@") else {
            throw SSHRunnerError.transportUnavailable("SSH 主机地址不能包含 '@'。")
        }
    }

    public static func probeTCP(host: String, port: Int, timeoutSeconds: TimeInterval = 2.0) -> Bool {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, (1...65535).contains(port) else { return false }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(trimmedHost, "\(port)", &hints, &res) == 0, let firstAddr = res else {
            return false
        }
        defer { freeaddrinfo(firstAddr) }

        let timeoutMs = Int32(max(200, min(timeoutSeconds * 1000.0, 15_000)))
        var current: UnsafeMutablePointer<addrinfo>? = firstAddr
        while let addr = current {
            let fd = Darwin.socket(addr.pointee.ai_family, addr.pointee.ai_socktype, addr.pointee.ai_protocol)
            if fd >= 0 {
                let flags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                let rc = Darwin.connect(fd, addr.pointee.ai_addr, addr.pointee.ai_addrlen)
                if rc == 0 {
                    Darwin.close(fd)
                    return true
                }
                if errno == EINPROGRESS {
                    var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let pollRC = Darwin.poll(&pfd, 1, timeoutMs)
                    if pollRC > 0 && (pfd.revents & Int16(POLLOUT)) != 0 {
                        var soErr: Int32 = 0
                        var len = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0 {
                            Darwin.close(fd)
                            return true
                        }
                    }
                }
                Darwin.close(fd)
            }
            current = addr.pointee.ai_next
        }
        return false
    }

    public static func buildSSHArguments(
        host: String,
        port: Int,
        username: String,
        identityFile: String? = nil,
        certificateFile: String? = nil,
        remoteCommand: String,
        connectTimeoutSeconds: Int = 4
    ) -> [String] {
        var args: [String] = [
            "-o", "BatchMode=yes",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-o", "ControlPersist=no",
            "-o", "RequestTTY=no",
            "-o", "PubkeyAuthentication=yes",
            "-o", "PasswordAuthentication=no",
            "-o", "KbdInteractiveAuthentication=no",
            "-o", "PreferredAuthentications=publickey",
            "-o", "ConnectTimeout=\(max(1, connectTimeoutSeconds))",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ServerAliveInterval=15",
            "-o", "LogLevel=ERROR",
            "-p", "\(port)"
        ]

        let trimmedIdentity = identityFile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var resolvedIdentity: String?
        if !trimmedIdentity.isEmpty {
            let expanded = (trimmedIdentity as NSString).expandingTildeInPath
            resolvedIdentity = expanded
            args.append("-i")
            args.append(expanded)
            args.append("-o")
            args.append("IdentitiesOnly=yes")
        } else {
            let managedPath = SSHKeyManager.defaultManagedPrivateKeyURL.path
            if FileManager.default.fileExists(atPath: managedPath) {
                resolvedIdentity = managedPath
                args.append("-i")
                args.append(managedPath)
            }
        }

        let trimmedCert = certificateFile?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedCert.isEmpty {
            args.append("-o")
            args.append("CertificateFile=\((trimmedCert as NSString).expandingTildeInPath)")
        } else if let resolvedIdentity {
            let siblingCert = resolvedIdentity + "-cert.pub"
            if FileManager.default.fileExists(atPath: siblingCert) {
                args.append("-o")
                args.append("CertificateFile=\(siblingCert)")
            }
        }

        args.append("--")
        args.append("\(username)@\(host)")
        args.append(remoteCommand)
        return args
    }

    public static func execute(
        host: String,
        port: Int,
        username: String,
        identityFile: String? = nil,
        certificateFile: String? = nil,
        script: String,
        shell: RemoteShellKind = .powershell,
        workingDirectory: String? = nil,
        connectTimeoutSeconds: Int = 4,
        timeoutSeconds: Int = 30
    ) throws -> CLIExecResult {
        try validateTarget(host: host, username: username)
        let start = Date()
        let remoteCommand = PowerShellCommandBuilder.buildRemoteCommandLine(
            script: script,
            shell: shell,
            workingDirectory: workingDirectory
        )

        let args = buildSSHArguments(
            host: host,
            port: port,
            username: username,
            identityFile: identityFile,
            certificateFile: certificateFile,
            remoteCommand: remoteCommand,
            connectTimeoutSeconds: connectTimeoutSeconds
        )

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
        process.arguments = args

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        final class PipeAccumulator: @unchecked Sendable {
            private let lock = NSLock()
            private var data = Data()
            private var truncated = false
            private let cap: Int

            init(cap: Int) {
                self.cap = cap
            }

            func append(_ chunk: Data) {
                lock.lock()
                if data.count < cap {
                    let remaining = cap - data.count
                    if chunk.count <= remaining {
                        data.append(chunk)
                    } else {
                        data.append(chunk.prefix(remaining))
                        truncated = true
                    }
                } else {
                    truncated = true
                }
                lock.unlock()
            }

            func snapshotString() -> String {
                lock.lock()
                let copy = data
                let wasTruncated = truncated
                lock.unlock()
                let text = String(decoding: copy, as: UTF8.self)
                return wasTruncated ? (text + "\n...[output truncated at 4MB]") : text
            }
        }

        let outBox = PipeAccumulator(cap: maxOutputBytes)
        let errBox = PipeAccumulator(cap: maxOutputBytes)
        let outGroup = DispatchGroup()
        let errGroup = DispatchGroup()

        outGroup.enter()
        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                outGroup.leave()
            } else {
                outBox.append(chunk)
            }
        }

        errGroup.enter()
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                errGroup.leave()
            } else {
                errBox.append(chunk)
            }
        }

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            throw SSHRunnerError.transportUnavailable("启动 ssh 失败：\(error.localizedDescription)")
        }

        let timeout = max(1, timeoutSeconds)
        var timedOut = false
        if exitSemaphore.wait(timeout: .now() + .seconds(timeout)) == .timedOut {
            timedOut = true
            process.terminate()
            if exitSemaphore.wait(timeout: .now() + .seconds(2)) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exitSemaphore.wait(timeout: .now() + .seconds(1))
            }
        }

        _ = outGroup.wait(timeout: .now() + .seconds(2))
        _ = errGroup.wait(timeout: .now() + .seconds(2))
        stdoutPipe.fileHandleForReading.readabilityHandler = nil
        stderrPipe.fileHandleForReading.readabilityHandler = nil

        let stdout = outBox.snapshotString()
        let stderr = errBox.snapshotString()
        let durationMs = max(0, Int(Date().timeIntervalSince(start) * 1000))

        if timedOut {
            return CLIExecResult(
                exitCode: 124,
                stdout: stdout,
                stderr: stderr.isEmpty ? "SSH 命令执行超时（\(timeout)s）" : stderr,
                transport: "ssh",
                durationMs: durationMs,
                timedOut: true
            )
        }

        let status = process.terminationStatus
        // OpenSSH returns exit code 255 on transport / auth / host-key errors before remote command starts.
        if status == 255 {
            let trimmedErr = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedErr.localizedCaseInsensitiveContains("permission denied") ||
               trimmedErr.localizedCaseInsensitiveContains("authentication") {
                throw SSHRunnerError.authenticationFailed("SSH 认证失败：\(trimmedErr)")
            }
            throw SSHRunnerError.transportUnavailable(
                trimmedErr.isEmpty ? "SSH 连接失败 (exit 255)" : "SSH 连接失败：\(trimmedErr)"
            )
        }

        return CLIExecResult(
            exitCode: status,
            stdout: stdout,
            stderr: stderr,
            transport: "ssh",
            durationMs: durationMs,
            timedOut: false
        )
    }
}

public enum SSHSetupScriptBuilder {
    public static func detectLocalDefaultPublicKey() -> String? {
        SSHKeyManager.detectBestLocalKey()?.publicKeyContent
    }

    public static func buildSetupScript(
        publicKey: String?,
        port: Int = 22,
        disablePasswordAuth: Bool = true,
        setDefaultShellToPowerShell: Bool = true
    ) -> String {
        let effectivePort = (1...65535).contains(port) ? port : 22
        let rawKey = publicKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasPublicKey = (rawKey?.isEmpty == false)
        let enforceKeyOnly = disablePasswordAuth && hasPublicKey

        var lines: [String] = [
            "$ErrorActionPreference = 'Stop'",
            "$utf8NoBom = [System.Text.UTF8Encoding]::new($false)",
            "$sshPort = \(effectivePort)",
            "$cap = Get-WindowsCapability -Online | Where-Object Name -like 'OpenSSH.Server*'",
            "if ($cap.State -ne 'Installed') { Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 | Out-Null }",
            "Start-Service sshd",
            "Set-Service -Name sshd -StartupType Automatic"
        ]

        if let rawKey, !rawKey.isEmpty {
            let escapedKey = PowerShellCommandBuilder.escapePowerShellSingleQuoted(rawKey)
            lines.append("""
            $pubKey = '\(escapedKey)'
            $userSshDir = Join-Path $env:USERPROFILE '.ssh'
            if (-not (Test-Path -LiteralPath $userSshDir)) { New-Item -ItemType Directory -Path $userSshDir -Force | Out-Null }
            $userAuth = Join-Path $userSshDir 'authorized_keys'
            $existingUser = if (Test-Path -LiteralPath $userAuth) { [System.IO.File]::ReadAllText($userAuth) } else { '' }
            if ($existingUser -notmatch [regex]::Escape($pubKey)) {
                $next = ($existingUser.TrimEnd() + "`n" + $pubKey + "`n").TrimStart("`r", "`n")
                [System.IO.File]::WriteAllText($userAuth, $next, $utf8NoBom)
            }
            $adminAuth = Join-Path $env:ProgramData 'ssh\\administrators_authorized_keys'
            $adminDir = Split-Path -Parent $adminAuth
            if (-not (Test-Path -LiteralPath $adminDir)) { New-Item -ItemType Directory -Path $adminDir -Force | Out-Null }
            $existingAdmin = if (Test-Path -LiteralPath $adminAuth) { [System.IO.File]::ReadAllText($adminAuth) } else { '' }
            if ($existingAdmin -notmatch [regex]::Escape($pubKey)) {
                $nextAdmin = ($existingAdmin.TrimEnd() + "`n" + $pubKey + "`n").TrimStart("`r", "`n")
                [System.IO.File]::WriteAllText($adminAuth, $nextAdmin, $utf8NoBom)
            }
            icacls.exe $adminAuth /inheritance:r /grant "*S-1-5-32-544:F" /grant "*S-1-5-18:F" | Out-Null
            """)
        }

        var directives: [(String, String)] = [
            ("Port", "$sshPort"),
            ("PubkeyAuthentication", "'yes'")
        ]
        if enforceKeyOnly {
            directives.append(("PasswordAuthentication", "'no'"))
            directives.append(("KbdInteractiveAuthentication", "'no'"))
        }
        let directiveCalls = directives
            .map { key, valExpr in "Set-SshdDirective -Key '\(key)' -Value \(valExpr)" }
            .joined(separator: "\n")

        lines.append("""
        $sshdConfig = Join-Path $env:ProgramData 'ssh\\sshd_config'
        if (Test-Path -LiteralPath $sshdConfig) {
            $backupPath = "$sshdConfig.wininmac.bak"
            if (-not (Test-Path -LiteralPath $backupPath)) {
                Copy-Item -LiteralPath $sshdConfig -Destination $backupPath -Force
            }
            $rawLines = [System.Collections.Generic.List[string]]::new([string[]](Get-Content -LiteralPath $sshdConfig))
            function Set-SshdDirective {
                param([string]$Key, [string]$Value)
                $pattern = "^\\s*#?\\s*$Key\\b"
                $matchIdx = -1
                $replaced = $false
                for ($i = 0; $i -lt $rawLines.Count; $i++) {
                    if ($rawLines[$i] -match '^\\s*Match\\b') {
                        if ($matchIdx -lt 0) { $matchIdx = $i }
                        break
                    }
                    if ($rawLines[$i] -match $pattern) {
                        $rawLines[$i] = "$Key $Value"
                        $replaced = $true
                        break
                    }
                }
                if (-not $replaced) {
                    if ($matchIdx -ge 0) {
                        $rawLines.Insert($matchIdx, "$Key $Value")
                    } else {
                        $rawLines.Add("$Key $Value")
                    }
                }
            }
            \(directiveCalls)
            [System.IO.File]::WriteAllText($sshdConfig, ($rawLines -join "`r`n") + "`r`n", $utf8NoBom)
            $sshdExe = Join-Path $env:WINDIR 'System32\\OpenSSH\\sshd.exe'
            if (Test-Path -LiteralPath $sshdExe) {
                & $sshdExe -t
                if ($LASTEXITCODE -ne 0) {
                    Copy-Item -LiteralPath $backupPath -Destination $sshdConfig -Force
                    throw "sshd_config validation failed (sshd -t exit $LASTEXITCODE); restored backup."
                }
            }
        }
        """)

        let ruleName = effectivePort == 22 ? "OpenSSH-Server-In-TCP" : "WinInMac-OpenSSH-In-TCP-\(effectivePort)"
        let ruleDisplay = effectivePort == 22 ? "OpenSSH Server (sshd)" : "OpenSSH Server (sshd port \(effectivePort))"
        lines.append("""
        if (-not (Get-NetFirewallRule -Name '\(ruleName)' -ErrorAction SilentlyContinue)) {
            New-NetFirewallRule -Name '\(ruleName)' -DisplayName '\(ruleDisplay)' -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort $sshPort | Out-Null
        } else {
            Enable-NetFirewallRule -Name '\(ruleName)' | Out-Null
        }
        """)

        if setDefaultShellToPowerShell {
            lines.append(#"New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell -Value 'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe' -PropertyType String -Force | Out-Null"#)
        }

        let authModeLabel = enforceKeyOnly ? "Pubkey/Cert only" : "Pubkey enabled"
        lines.append("Restart-Service sshd")
        lines.append("Write-Output \"OpenSSH Server configured successfully (port=$sshPort, auth=\(authModeLabel)).\"")
        return lines.joined(separator: "\n")
    }
}
