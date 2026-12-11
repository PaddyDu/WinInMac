import XCTest
@testable import WinInMac

final class PowerShellCommandBuilderTests: XCTestCase {
    func testEncodeUTF16LEBase64RoundTrip() throws {
        let original = "Write-Output '你好 WinInMac'; $a = 1 + 2"
        let b64 = PowerShellCommandBuilder.encodeUTF16LEBase64(original)
        let data = try XCTUnwrap(Data(base64Encoded: b64))
        let decoded = try XCTUnwrap(String(data: data, encoding: .utf16LittleEndian))
        XCTAssertEqual(decoded, original)
    }

    func testBuildRemoteCommandLineInjectsUTF8AndWorkingDir() throws {
        let cmd = PowerShellCommandBuilder.buildRemoteCommandLine(
            script: "Get-Date",
            shell: .powershell,
            workingDirectory: #"C:\Program Files\App's"#
        )
        XCTAssertTrue(cmd.hasPrefix("powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand "))
        let b64 = String(cmd.split(separator: " ").last ?? "")
        let data = try XCTUnwrap(Data(base64Encoded: b64))
        let script = try XCTUnwrap(String(data: data, encoding: .utf16LittleEndian))

        XCTAssertTrue(script.contains("[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)"))
        XCTAssertTrue(script.contains("Set-Location -LiteralPath 'C:\\Program Files\\App''s'"))
        XCTAssertTrue(script.hasSuffix("\nGet-Date"))
    }

    func testBuildRAILWrapperScriptHasUTF8BOMAndBootstrap() throws {
        let result = PowerShellCommandBuilder.buildRAILWrapperScript(
            userScript: "Get-Service",
            shell: .powershell,
            workingDirectory: #"C:\Temp"#,
            remoteExchangeDir: #"\\tsclient\WIMCLI"#
        )

        XCTAssertTrue(result.scriptFileData.starts(with: [0xEF, 0xBB, 0xBF]))
        let runText = try XCTUnwrap(String(data: result.scriptFileData.dropFirst(3), encoding: .utf8))
        XCTAssertTrue(runText.contains("ReadToEndAsync()"))
        XCTAssertTrue(runText.contains("done.flag"))
        XCTAssertTrue(runText.contains(#"\\tsclient\WIMCLI"#))

        let bootData = try XCTUnwrap(Data(base64Encoded: result.bootstrapEncodedCommand))
        let bootText = try XCTUnwrap(String(data: bootData, encoding: .utf16LittleEndian))
        XCTAssertTrue(bootText.contains(#"\\tsclient\WIMCLI\run.ps1"#))
        XCTAssertTrue(bootText.contains("Test-Path"))
    }

    func testCommandSafetyGuardBlocksDangerousAndAllowsSafeCommands() {
        XCTAssertTrue(CommandSafetyGuard.evaluate("Stop-Computer -Force").isDangerous)
        XCTAssertTrue(CommandSafetyGuard.evaluate("Restart-Computer").isDangerous)
        XCTAssertTrue(CommandSafetyGuard.evaluate("shutdown /r /t 0").isDangerous)
        XCTAssertTrue(CommandSafetyGuard.evaluate("Disable-NetAdapter -Name Ethernet -Confirm:$false").isDangerous)
        XCTAssertTrue(CommandSafetyGuard.evaluate("Set-NetFirewallProfile -Profile Domain,Public,Private -Enabled False").isDangerous)
        XCTAssertTrue(CommandSafetyGuard.evaluate("Stop-Service sshd").isDangerous)
        XCTAssertTrue(CommandSafetyGuard.evaluate(#"Remove-Item -Recurse -Force C:\Windows"#).isDangerous)

        XCTAssertFalse(CommandSafetyGuard.evaluate("Get-Service | Where-Object Status -eq Running | ConvertTo-Json").isDangerous)
        XCTAssertFalse(CommandSafetyGuard.evaluate("Get-Process | Select-Object -First 5").isDangerous)
        XCTAssertFalse(CommandSafetyGuard.evaluate(#"Remove-Item -Recurse -Force C:\Temp\my-build-cache"#).isDangerous)
    }
}
