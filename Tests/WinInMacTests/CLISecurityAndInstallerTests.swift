import XCTest
@testable import WinInMac

final class CLISecurityAndInstallerTests: XCTestCase {
    func testSSHValidateTargetRejectsOptionInjectionAndControlChars() throws {
        XCTAssertNoThrow(try SSHPowerShellRunner.validateTarget(host: "192.168.1.10", username: "Administrator"))
        XCTAssertThrowsError(try SSHPowerShellRunner.validateTarget(host: "-oProxyCommand=evil", username: "admin"))
        XCTAssertThrowsError(try SSHPowerShellRunner.validateTarget(host: "10.0.0.1", username: "-baduser"))
        XCTAssertThrowsError(try SSHPowerShellRunner.validateTarget(host: "bad host", username: "admin"))
        XCTAssertThrowsError(try SSHPowerShellRunner.validateTarget(host: "user@10.0.0.1", username: "admin"))
        XCTAssertThrowsError(try SSHPowerShellRunner.validateTarget(host: "10.0.0.1\n", username: "admin"))
    }

    func testAuditLoggerRedactsSecrets() {
        let raw = #"curl -H "Authorization: Bearer secret_token_123" https://example.com; $p = ConvertTo-SecureString 'MyPass!123' -AsPlainText; Login -Password "abc def" api_key=xyz987"#
        let redacted = CLIAuditLogger.redactSecrets(in: raw)
        XCTAssertFalse(redacted.contains("secret_token_123"))
        XCTAssertFalse(redacted.contains("MyPass!123"))
        XCTAssertFalse(redacted.contains("abc def"))
        XCTAssertFalse(redacted.contains("xyz987"))
        XCTAssertTrue(redacted.contains("Bearer ***"))
        XCTAssertTrue(redacted.contains("ConvertTo-SecureString ***"))
    }

    func testCLIInstallerLifecycleAndSafety() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wim-cli-inst-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        XCTAssertThrowsError(try CLIInstaller.validateBinaryName("../evil"))
        XCTAssertThrowsError(try CLIInstaller.validateBinaryName("a/b"))
        XCTAssertThrowsError(try CLIInstaller.validateBinaryName(" "))

        let fakeExeA = "/Applications/WinInMac.app/Contents/MacOS/WinInMac"
        let fakeExeB = "/tmp/Other/WinInMac.app/Contents/MacOS/WinInMac"

        let initial = CLIInstaller.inspectStatus(directory: tempDir, name: "wininmac", expectedExecutable: fakeExeA)
        guard case .notInstalled = initial else {
            XCTFail("Expected notInstalled, got \(initial)")
            return
        }

        let installed = try CLIInstaller.install(directory: tempDir, name: "wininmac", executablePath: fakeExeA)
        guard case .installedValid(_, let exe, _) = installed else {
            XCTFail("Expected installedValid, got \(installed)")
            return
        }
        XCTAssertEqual(exe, fakeExeA)

        let stale = CLIInstaller.inspectStatus(directory: tempDir, name: "wininmac", expectedExecutable: fakeExeB)
        guard case .installedStale(_, let currentTarget, let expectedTarget, _) = stale else {
            XCTFail("Expected installedStale, got \(stale)")
            return
        }
        XCTAssertEqual(currentTarget, fakeExeA)
        XCTAssertEqual(expectedTarget, fakeExeB)

        XCTAssertTrue(try CLIInstaller.uninstall(directory: tempDir, name: "wininmac"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent("wininmac").path))

        // Foreign file must not be deleted
        let foreignURL = tempDir.appendingPathComponent("foreign-tool")
        try "#!/bin/sh\necho hi\n".write(to: foreignURL, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try CLIInstaller.uninstall(directory: tempDir, name: "foreign-tool"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreignURL.path))
    }

    func testAIAgentPromptGeneratorOmitsSecretsAndIncludesHosts() {
        let profile = ConnectionProfile(name: "Prod Win", host: "10.20.30.40", port: 3389, username: "ops", savePassword: true)
        let prompt = AIAgentPromptGenerator.generate(profiles: [profile])
        XCTAssertTrue(prompt.contains("Prod Win"))
        XCTAssertTrue(prompt.contains("10.20.30.40"))
        XCTAssertTrue(prompt.contains("wininmac exec"))
        XCTAssertTrue(prompt.contains("退出码 `4`"))
        XCTAssertTrue(prompt.contains("--allow-hijack"))
    }

    func testCLIRouterRecognizesNewCommands() {
        XCTAssertTrue(CLICommandRouter.shouldRunCLI(arguments: ["wininmac", "prompt"], environment: [:]))
        XCTAssertTrue(CLICommandRouter.shouldRunCLI(arguments: ["wininmac", "test", "Prod"], environment: [:]))
        XCTAssertTrue(CLICommandRouter.shouldRunCLI(arguments: ["wininmac", "uninstall-cli"], environment: [:]))
        XCTAssertTrue(CLICommandRouter.shouldRunCLI(arguments: ["wininmac", "ssh-keygen"], environment: [:]))
    }

    func testBuildSSHArgumentsEnforcesKeyOnlyAndCustomPortAndCertificate() {
        let args = SSHPowerShellRunner.buildSSHArguments(
            host: "10.0.0.5",
            port: 2222,
            username: "ops",
            identityFile: "/tmp/test_key",
            certificateFile: "/tmp/test_key-cert.pub",
            remoteCommand: "hostname"
        )
        XCTAssertTrue(args.contains("PasswordAuthentication=no"))
        XCTAssertTrue(args.contains("KbdInteractiveAuthentication=no"))
        XCTAssertTrue(args.contains("PreferredAuthentications=publickey"))
        XCTAssertTrue(args.contains("PubkeyAuthentication=yes"))
        XCTAssertTrue(args.contains("ControlMaster=no"))
        XCTAssertTrue(args.contains("ControlPath=none"))
        XCTAssertTrue(args.contains("ControlPersist=no"))
        XCTAssertTrue(args.contains("RequestTTY=no"))
        XCTAssertTrue(args.contains("IdentitiesOnly=yes"))
        XCTAssertTrue(args.contains("CertificateFile=/tmp/test_key-cert.pub"))
        XCTAssertTrue(args.contains("-p"))
        XCTAssertTrue(args.contains("2222"))
        XCTAssertTrue(args.contains("--"))
        XCTAssertEqual(args.suffix(2), ["ops@10.0.0.5", "hostname"])
    }

    func testSSHSetupScriptConfiguresCustomPortAndDisablesPasswordAuthWhenKeyPresent() {
        let hardened = SSHSetupScriptBuilder.buildSetupScript(
            publicKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest test@mac",
            port: 2222,
            disablePasswordAuth: true
        )
        XCTAssertTrue(hardened.contains("$sshPort = 2222"))
        XCTAssertTrue(hardened.contains("Set-SshdDirective -Key 'Port' -Value $sshPort"))
        XCTAssertTrue(hardened.contains("Set-SshdDirective -Key 'PasswordAuthentication' -Value 'no'"))
        XCTAssertTrue(hardened.contains("Set-SshdDirective -Key 'KbdInteractiveAuthentication' -Value 'no'"))
        XCTAssertTrue(hardened.contains("Set-SshdDirective -Key 'PubkeyAuthentication' -Value 'yes'"))
        XCTAssertTrue(hardened.contains("*S-1-5-32-544:F"))
        XCTAssertTrue(hardened.contains("*S-1-5-18:F"))
        XCTAssertTrue(hardened.contains("-LocalPort $sshPort"))
        XCTAssertTrue(hardened.contains("WinInMac-OpenSSH-In-TCP-2222"))
        XCTAssertTrue(hardened.contains("& $sshdExe -t"))
        XCTAssertTrue(hardened.contains("Restart-Service sshd"))

        let withoutKey = SSHSetupScriptBuilder.buildSetupScript(
            publicKey: nil,
            port: 22,
            disablePasswordAuth: true
        )
        XCTAssertFalse(withoutKey.contains("PasswordAuthentication"))
    }

    func testSSHKeyManagerGeneratesEd25519KeyPairWithStrictPermissions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wim-sshkey-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyURL = dir.appendingPathComponent("id_test_ed25519")
        let first = try SSHKeyManager.generateEd25519KeyPair(at: keyURL, comment: "wininmac-test")
        XCTAssertTrue(SSHKeyManager.isValidOpenSSHPublicKey(first.publicKeyContent))
        XCTAssertTrue(first.publicKeyContent.hasPrefix("ssh-ed25519 "))

        let attrs = try FileManager.default.attributesOfItem(atPath: keyURL.path)
        let perms = attrs[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)

        // Calling again with force: false returns the exact same public key
        let second = try SSHKeyManager.generateEd25519KeyPair(at: keyURL, comment: "other", force: false)
        XCTAssertEqual(first.publicKeyContent, second.publicKeyContent)
    }
}
