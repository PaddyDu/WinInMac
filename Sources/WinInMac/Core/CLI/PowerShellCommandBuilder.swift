import Foundation

public enum RemoteShellKind: String, Codable, CaseIterable, Sendable {
    case powershell
    case pwsh
    case cmd
}

public enum PowerShellCommandBuilder {
    public static func escapePowerShellSingleQuoted(_ value: String) -> String {
        value.replacingOccurrences(of: "'", with: "''")
    }

    public static func encodeUTF16LEBase64(_ script: String) -> String {
        var bytes: [UInt8] = []
        bytes.reserveCapacity(script.utf16.count * 2)
        for unit in script.utf16 {
            bytes.append(UInt8(truncatingIfNeeded: unit & 0xFF))
            bytes.append(UInt8(truncatingIfNeeded: (unit >> 8) & 0xFF))
        }
        return Data(bytes).base64EncodedString()
    }

    public static func wrapPowerShellScript(_ script: String, workingDirectory: String? = nil) -> String {
        var lines: [String] = [
            "[Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)",
            "[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)",
            "$OutputEncoding = [System.Text.UTF8Encoding]::new($false)",
            "if (Get-Variable -Name PSStyle -ErrorAction SilentlyContinue) { $PSStyle.OutputRendering = 'PlainText' }"
        ]
        if let workingDirectory = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !workingDirectory.isEmpty {
            lines.append("Set-Location -LiteralPath '\(escapePowerShellSingleQuoted(workingDirectory))'")
        }
        lines.append(script)
        return lines.joined(separator: "\n")
    }

    public static func buildRemoteCommandLine(
        script: String,
        shell: RemoteShellKind = .powershell,
        workingDirectory: String? = nil
    ) -> String {
        switch shell {
        case .powershell:
            let wrapped = wrapPowerShellScript(script, workingDirectory: workingDirectory)
            let encoded = encodeUTF16LEBase64(wrapped)
            return "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand \(encoded)"
        case .pwsh:
            let wrapped = wrapPowerShellScript(script, workingDirectory: workingDirectory)
            let encoded = encodeUTF16LEBase64(wrapped)
            return "pwsh -NoProfile -NonInteractive -EncodedCommand \(encoded)"
        case .cmd:
            let cmdBase64 = Data(script.utf8).base64EncodedString()
            var psLines: [String] = [
                "[Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)",
                "[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)",
                "$OutputEncoding = [System.Text.UTF8Encoding]::new($false)"
            ]
            if let workingDirectory = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
               !workingDirectory.isEmpty {
                psLines.append("Set-Location -LiteralPath '\(escapePowerShellSingleQuoted(workingDirectory))'")
            }
            psLines.append("""
            $__cmdText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(cmdBase64)'))
            $__tmpBat = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "wim-$([guid]::NewGuid().ToString('N')).cmd")
            [System.IO.File]::WriteAllText($__tmpBat, "@echo off`r`nchcp 65001 >nul`r`n" + $__cmdText + "`r`n", [System.Text.UTF8Encoding]::new($false))
            try {
                & cmd.exe /d /c "`"$__tmpBat`""
                exit $LASTEXITCODE
            } finally {
                Remove-Item -LiteralPath $__tmpBat -Force -ErrorAction SilentlyContinue
            }
            """)
            let encoded = encodeUTF16LEBase64(psLines.joined(separator: "\n"))
            return "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand \(encoded)"
        }
    }

    public static func readCappedUTF8File(at url: URL, maxBytes: Int = 4 * 1024 * 1024) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let chunk = (try? handle.read(upToCount: maxBytes + 1)) ?? Data()
        let truncated = chunk.count > maxBytes
        let slice = truncated ? chunk.prefix(maxBytes) : chunk
        let text = String(decoding: slice, as: UTF8.self)
        return truncated ? (text + "\n...[output truncated at 4MB]") : text
    }

    public static func buildRAILWrapperScript(
        userScript: String,
        shell: RemoteShellKind = .powershell,
        workingDirectory: String? = nil,
        remoteExchangeDir: String = #"\\tsclient\WIMCLI"#
    ) -> (scriptFileData: Data, bootstrapEncodedCommand: String) {
        let escapedExchange = escapePowerShellSingleQuoted(remoteExchangeDir)
        let workingDirExpr: String
        if let wd = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !wd.isEmpty {
            workingDirExpr = "'\(escapePowerShellSingleQuoted(wd))'"
        } else {
            workingDirExpr = "$null"
        }

        let childExe: String
        let childArgs: String
        switch shell {
        case .powershell:
            let wrapped = wrapPowerShellScript(userScript, workingDirectory: workingDirectory)
            let encoded = encodeUTF16LEBase64(wrapped)
            childExe = "powershell.exe"
            childArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand \(encoded)"
        case .pwsh:
            let wrapped = wrapPowerShellScript(userScript, workingDirectory: workingDirectory)
            let encoded = encodeUTF16LEBase64(wrapped)
            childExe = "pwsh.exe"
            childArgs = "-NoProfile -NonInteractive -EncodedCommand \(encoded)"
        case .cmd:
            let cmdBase64 = Data(userScript.utf8).base64EncodedString()
            var psLines: [String] = [
                "[Console]::InputEncoding = [System.Text.UTF8Encoding]::new($false)",
                "[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)",
                "$OutputEncoding = [System.Text.UTF8Encoding]::new($false)"
            ]
            if let wd = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !wd.isEmpty {
                psLines.append("Set-Location -LiteralPath '\(escapePowerShellSingleQuoted(wd))'")
            }
            psLines.append("""
            $__cmdText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('\(cmdBase64)'))
            $__tmpBat = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), "wim-$([guid]::NewGuid().ToString('N')).cmd")
            [System.IO.File]::WriteAllText($__tmpBat, "@echo off`r`nchcp 65001 >nul`r`n" + $__cmdText + "`r`n", [System.Text.UTF8Encoding]::new($false))
            try {
                & cmd.exe /d /c "`"$__tmpBat`""
                exit $LASTEXITCODE
            } finally {
                Remove-Item -LiteralPath $__tmpBat -Force -ErrorAction SilentlyContinue
            }
            """)
            let encoded = encodeUTF16LEBase64(psLines.joined(separator: "\n"))
            childExe = "powershell.exe"
            childArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand \(encoded)"
        }

        let runScript = """
        $ErrorActionPreference = 'Stop'
        $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
        $exchangeDir = '\(escapedExchange)'
        $stdoutPath = Join-Path $exchangeDir 'stdout.txt'
        $stderrPath = Join-Path $exchangeDir 'stderr.txt'
        $exitPath = Join-Path $exchangeDir 'exitcode.txt'
        $donePath = Join-Path $exchangeDir 'done.flag'
        $outText = ''
        $errText = ''
        $exitCode = 1
        try {
            $psi = [System.Diagnostics.ProcessStartInfo]::new()
            $psi.FileName = '\(escapePowerShellSingleQuoted(childExe))'
            $psi.Arguments = '\(escapePowerShellSingleQuoted(childArgs))'
            $psi.UseShellExecute = $false
            $psi.CreateNoWindow = $true
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.StandardOutputEncoding = $utf8NoBom
            $psi.StandardErrorEncoding = $utf8NoBom
            $wd = \(workingDirExpr)
            if (-not [string]::IsNullOrWhiteSpace($wd)) {
                $psi.WorkingDirectory = $wd
            }
            $proc = [System.Diagnostics.Process]::Start($psi)
            $outTask = $proc.StandardOutput.ReadToEndAsync()
            $errTask = $proc.StandardError.ReadToEndAsync()
            $proc.WaitForExit()
            $outText = $outTask.GetAwaiter().GetResult()
            $errText = $errTask.GetAwaiter().GetResult()
            $exitCode = $proc.ExitCode
        } catch {
            $errText = ($errText + "`n" + $_.Exception.ToString()).Trim()
            $exitCode = 1
        }
        [System.IO.File]::WriteAllText($stdoutPath, $outText, $utf8NoBom)
        [System.IO.File]::WriteAllText($stderrPath, $errText, $utf8NoBom)
        [System.IO.File]::WriteAllText($exitPath, [string]$exitCode, $utf8NoBom)
        [System.IO.File]::WriteAllText($donePath, 'ok', $utf8NoBom)
        """

        var scriptData = Data([0xEF, 0xBB, 0xBF])
        scriptData.append(Data(runScript.utf8))

        let runScriptPath = remoteExchangeDir.hasSuffix("\\")
            ? "\(remoteExchangeDir)run.ps1"
            : "\(remoteExchangeDir)\\run.ps1"
        let escapedRunPath = escapePowerShellSingleQuoted(runScriptPath)
        let bootstrapScript = """
        $p = '\(escapedRunPath)'
        for ($i = 0; $i -lt 100; $i++) {
            if (Test-Path -LiteralPath $p) { break }
            Start-Sleep -Milliseconds 150
        }
        if (-not (Test-Path -LiteralPath $p)) { exit 98 }
        & $p
        """
        let bootstrapEncoded = encodeUTF16LEBase64(bootstrapScript)
        return (scriptFileData: scriptData, bootstrapEncodedCommand: bootstrapEncoded)
    }
}

public enum CommandSafetyGuard {
    public struct SafetyCheckResult: Equatable, Sendable {
        public let isDangerous: Bool
        public let matchedRules: [String]

        public init(isDangerous: Bool, matchedRules: [String]) {
            self.isDangerous = isDangerous
            self.matchedRules = matchedRules
        }
    }

    private struct Rule {
        let name: String
        let regex: NSRegularExpression
    }

    private static let rules: [Rule] = {
        let definitions: [(String, String)] = [
            ("power-stop-computer", #"(?i)\b(Stop-Computer|Restart-Computer)\b"#),
            ("power-shutdown", #"(?i)\bshutdown(\.exe)?\s+[^\r\n]*[/\-][srph]\b"#),
            ("network-disable-adapter", #"(?i)\bDisable-NetAdapter\b"#),
            ("network-remove-ip", #"(?i)\bRemove-NetIPAddress\b"#),
            ("firewall-disable", #"(?i)\bSet-NetFirewallProfile\b[^\r\n]*-Enabled\s+False\b"#),
            ("firewall-netsh-off", #"(?i)\bnetsh\s+advfirewall\b[^\r\n]*state\s+off\b"#),
            ("remote-service-stop", #"(?i)\bStop-Service\b[^\r\n]*\b(sshd|TermService)\b"#),
            ("remote-service-disable", #"(?i)\bSet-Service\b[^\r\n]*\b(sshd|TermService)\b[^\r\n]*Disabled\b"#),
            ("disk-destructive", #"(?i)\b(Format-Volume|Clear-Disk|Remove-Partition|diskpart)\b"#),
            ("system-dir-delete", #"(?i)\bRemove-Item\b[^\r\n]*(-Recurse|-r\b)[^\r\n]*(['"]?[A-Za-z]:\\(Windows|Program Files|Users)?['"]?(\s|$)|C:\\Windows)"#),
            ("cmd-rmdir-system", #"(?i)\b(rd|rmdir)\b[^\r\n]*/s[^\r\n]*\\Windows\b"#)
        ]
        return definitions.compactMap { name, pattern in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return Rule(name: name, regex: regex)
        }
    }()

    public static func evaluate(_ script: String) -> SafetyCheckResult {
        let range = NSRange(script.startIndex..<script.endIndex, in: script)
        var matched: [String] = []
        for rule in rules {
            if rule.regex.firstMatch(in: script, options: [], range: range) != nil {
                matched.append(rule.name)
            }
        }
        return SafetyCheckResult(isDangerous: !matched.isEmpty, matchedRules: matched)
    }
}
