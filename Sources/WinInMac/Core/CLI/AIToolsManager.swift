import AppKit
import Combine
import Foundation

public enum SSHConnectionTestState: Equatable, Sendable {
    case idle
    case testing(profileID: UUID)
    case succeeded(profileID: UUID, message: String)
    case failed(profileID: UUID, message: String)
}

@MainActor
public final class AIToolsManager: ObservableObject {
    public static let shared = AIToolsManager()

    private static let ipcEnabledDefaultsKey = "WinInMac.LocalIPCEnabled"

    @Published public private(set) var cliStatus: CLIInstallationStatus
    @Published public private(set) var localSSHKey: LocalSSHKeyInfo?
    @Published public var ipcEnabled: Bool {
        didSet {
            UserDefaults.standard.set(ipcEnabled, forKey: Self.ipcEnabledDefaultsKey)
            applyIPCState()
        }
    }
    @Published public var presentSheetToken: UUID?
    @Published public var lastFeedbackMessage: String?
    @Published public var lastFeedbackIsError: Bool = false
    @Published public private(set) var sshTestState: SSHConnectionTestState = .idle

    private var sshTestRequestID: UUID?

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.ipcEnabledDefaultsKey) == nil {
            self.ipcEnabled = true
        } else {
            self.ipcEnabled = defaults.bool(forKey: Self.ipcEnabledDefaultsKey)
        }
        self.cliStatus = CLIInstaller.inspectStatus()
        self.localSSHKey = SSHKeyManager.detectBestLocalKey()
    }

    public func refreshStatus() {
        cliStatus = CLIInstaller.inspectStatus()
        localSSHKey = SSHKeyManager.detectBestLocalKey()
    }

    public func openSheet() {
        refreshStatus()
        presentSheetToken = UUID()
    }

    public func applyIPCState() {
        let env = ProcessInfo.processInfo.environment
        guard env["XCTestConfigurationFilePath"] == nil && env["XCTestBundlePath"] == nil else {
            return
        }
        if ipcEnabled {
            LocalIPCServer.shared.start()
        } else {
            LocalIPCServer.shared.stop()
        }
    }

    @discardableResult
    public func installCLI() -> Bool {
        do {
            let status = try CLIInstaller.install()
            cliStatus = status
            lastFeedbackIsError = false
            if status.inShellPath {
                lastFeedbackMessage = "已安装命令行工具 wininmac 到 ~/.local/bin/wininmac。"
            } else {
                lastFeedbackMessage = "已安装 wininmac，但 ~/.local/bin 尚未加入 PATH（可点击下方按钮自动写入 ~/.zshrc）。"
            }
            return true
        } catch {
            lastFeedbackIsError = true
            lastFeedbackMessage = "安装命令行工具失败：\(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    public func uninstallCLI() -> Bool {
        do {
            let removed = try CLIInstaller.uninstall()
            refreshStatus()
            lastFeedbackIsError = false
            lastFeedbackMessage = removed
                ? "已从 ~/.local/bin/wininmac 移除命令行入口。"
                : "未找到已安装的命令行入口。"
            return true
        } catch {
            lastFeedbackIsError = true
            lastFeedbackMessage = error.localizedDescription
            return false
        }
    }

    public func configureZshPath() {
        do {
            let added = try CLIInstaller.ensureDirectoryInZshrc()
            refreshStatus()
            lastFeedbackIsError = false
            lastFeedbackMessage = added
                ? "已将 ~/.local/bin 写入 ~/.zshrc，新开终端即可直接使用 wininmac。"
                : "~/.zshrc 中已包含 ~/.local/bin。"
        } catch {
            lastFeedbackIsError = true
            lastFeedbackMessage = "写入 ~/.zshrc 失败：\(error.localizedDescription)"
        }
    }

    public func copyAgentPrompt(profiles: [ConnectionProfile]) {
        let prompt = AIAgentPromptGenerator.generate(profiles: profiles)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(prompt, forType: .string)
        lastFeedbackIsError = false
        lastFeedbackMessage = "已复制 AI Agent 提示词到剪贴板，可直接粘贴给你的 AI Agent。"
    }

    @discardableResult
    public func generateSSHKeyPair() -> LocalSSHKeyInfo? {
        do {
            let info = try SSHKeyManager.generateEd25519KeyPair()
            refreshStatus()
            lastFeedbackIsError = false
            lastFeedbackMessage = "Ed25519 密钥已就绪：\(info.privateKeyPath)"
            return info
        } catch {
            lastFeedbackIsError = true
            lastFeedbackMessage = error.localizedDescription
            return nil
        }
    }

    public func copySSHPublicKey() {
        let key = SSHKeyManager.detectBestLocalKey()
        localSSHKey = key
        guard let key else {
            lastFeedbackIsError = true
            lastFeedbackMessage = "未检测到本机 SSH 公钥，请先点击「生成 Ed25519 密钥」。"
            return
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(key.publicKeyContent, forType: .string)
        lastFeedbackIsError = false
        lastFeedbackMessage = "已复制 SSH 公钥（\(URL(fileURLWithPath: key.publicKeyPath).lastPathComponent)）到剪贴板。"
    }

    public func copySSHSetupScript(
        port: Int = 22,
        preferredPrivateKeyPath: String? = nil,
        hostDisplayName: String? = nil
    ) {
        let effectivePort = (1...65535).contains(port) ? port : 22
        var keyInfo = SSHKeyManager.detectBestLocalKey(preferredPrivateKeyPath: preferredPrivateKeyPath)
        if keyInfo == nil {
            keyInfo = generateSSHKeyPair()
        }
        localSSHKey = keyInfo
        guard let pubKey = keyInfo?.publicKeyContent else {
            return
        }
        let script = SSHSetupScriptBuilder.buildSetupScript(
            publicKey: pubKey,
            port: effectivePort,
            disablePasswordAuth: true,
            setDefaultShellToPowerShell: true
        )
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(script, forType: .string)
        lastFeedbackIsError = false
        if let hostDisplayName, !hostDisplayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lastFeedbackMessage = "已复制配置脚本（端口 \(effectivePort)，已同步到「\(hostDisplayName)」）。下一步：在 Windows 上以管理员身份打开 PowerShell，粘贴并回车运行。"
        } else {
            lastFeedbackMessage = "已复制配置脚本（端口 \(effectivePort)）。下一步：在 Windows 上以管理员身份打开 PowerShell，粘贴并回车运行。"
        }
    }

    public func resetSSHTestState() {
        sshTestRequestID = nil
        sshTestState = .idle
    }

    public func testSSHConnection(for profile: ConnectionProfile) {
        lastFeedbackMessage = nil
        lastFeedbackIsError = false
        guard let _ = SSHKeyManager.detectBestLocalKey(preferredPrivateKeyPath: profile.effectiveSSHIdentityFile) else {
            sshTestRequestID = nil
            sshTestState = .failed(
                profileID: profile.id,
                message: "本机还没有 SSH 密钥，请先点击「复制 Windows 配置脚本」（会自动生成密钥）。"
            )
            return
        }

        let reqID = UUID()
        sshTestRequestID = reqID
        sshTestState = .testing(profileID: profile.id)

        let profileID = profile.id
        let host = profile.effectiveSSHHost
        let port = (1...65535).contains(profile.sshPort) ? profile.sshPort : 22
        let username = profile.effectiveSSHUsername
        let identityFile = profile.effectiveSSHIdentityFile
        let certificateFile = profile.effectiveSSHCertificateFile
        let displayName = profile.displayName

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let tcpReachable = SSHPowerShellRunner.probeTCP(host: host, port: port, timeoutSeconds: 3.0)
            if !tcpReachable {
                DispatchQueue.main.async {
                    guard let self, self.sshTestRequestID == reqID else { return }
                    self.sshTestState = .failed(
                        profileID: profileID,
                        message: "无法连通 \(host):\(port)。请确认已在 Windows 管理员 PowerShell 中运行配置脚本，且防火墙或云服务器安全组已放行 \(port) 端口。"
                    )
                }
                return
            }

            do {
                let result = try SSHPowerShellRunner.execute(
                    host: host,
                    port: port,
                    username: username,
                    identityFile: identityFile,
                    certificateFile: certificateFile,
                    script: "Write-Output 'WININMAC_OK'",
                    shell: .powershell,
                    connectTimeoutSeconds: 4,
                    timeoutSeconds: 10
                )
                DispatchQueue.main.async {
                    guard let self, self.sshTestRequestID == reqID else { return }
                    if result.exitCode == 0 && result.stdout.contains("WININMAC_OK") {
                        self.sshTestState = .succeeded(
                            profileID: profileID,
                            message: "连接成功！已通过密钥免密登录「\(displayName)」（\(host):\(port)）。"
                        )
                    } else {
                        let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                        let fallback = detail.isEmpty ? "退出码 \(result.exitCode)" : detail
                        self.sshTestState = .failed(profileID: profileID, message: "SSH 检测失败：\(fallback)")
                    }
                }
            } catch SSHRunnerError.authenticationFailed {
                DispatchQueue.main.async {
                    guard let self, self.sshTestRequestID == reqID else { return }
                    self.sshTestState = .failed(
                        profileID: profileID,
                        message: "端口 \(port) 已通，但 SSH 密钥认证未通过。请在 Windows 管理员 PowerShell 中重新粘贴运行配置脚本以写入本机公钥。"
                    )
                }
            } catch {
                let detail = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async {
                    guard let self, self.sshTestRequestID == reqID else { return }
                    self.sshTestState = .failed(profileID: profileID, message: "SSH 检测失败：\(detail)")
                }
            }
        }
    }

    public func revealAuditLog() {
        let url = CLIAuditLogger.defaultLogURL
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dir)
        }
    }
}
