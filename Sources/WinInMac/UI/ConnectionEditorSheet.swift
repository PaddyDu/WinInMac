import AppKit
import SwiftUI

public struct ConnectionEditorSheet: View {
    @Environment(\.dismiss) private var dismiss

    let existingProfile: ConnectionProfile?
    let onSave: (ConnectionProfile, String?) -> Void

    @State private var name: String
    @State private var host: String
    @State private var portText: String
    @State private var username: String
    @State private var savePassword: Bool
    @State private var password: String = ""
    @State private var clipboardEnabled: Bool
    @State private var shortcutMappingEnabled: Bool
    @State private var retinaEnabled: Bool
    @State private var audioEnabled: Bool
    @State private var sharedFolderPath: String?
    @State private var sshEnabled: Bool
    @State private var sshHost: String
    @State private var sshPortText: String
    @State private var sshUsername: String
    @State private var sshIdentityFile: String?
    @State private var sshCertificateFile: String?
    @State private var allowHeadlessRDPFallback: Bool
    @State private var isSSHAdvancedExpanded: Bool = false
    @State private var sshFeedbackMessage: String?
    @State private var sshFeedbackIsError: Bool = false
    @State private var validationError: String?
    @FocusState private var initialFieldFocused: Bool

    public init(
        existingProfile: ConnectionProfile?,
        onSave: @escaping (ConnectionProfile, String?) -> Void
    ) {
        self.existingProfile = existingProfile
        self.onSave = onSave

        _name = State(initialValue: existingProfile?.name ?? "")
        _host = State(initialValue: existingProfile?.host ?? "")
        _portText = State(initialValue: String(existingProfile?.port ?? 3389))
        _username = State(initialValue: existingProfile?.username ?? "")
        _savePassword = State(initialValue: existingProfile?.savePassword ?? false)
        _clipboardEnabled = State(initialValue: existingProfile?.clipboardEnabled ?? true)
        _shortcutMappingEnabled = State(initialValue: existingProfile?.shortcutMappingEnabled ?? true)
        _retinaEnabled = State(initialValue: existingProfile?.retinaEnabled ?? true)
        _audioEnabled = State(initialValue: existingProfile?.audioEnabled ?? true)
        _sharedFolderPath = State(initialValue: existingProfile?.sharedFolderPath)
        _sshEnabled = State(initialValue: existingProfile?.sshEnabled ?? true)
        _sshHost = State(initialValue: existingProfile?.sshHost ?? "")
        _sshPortText = State(initialValue: String(existingProfile?.sshPort ?? 22))
        _sshUsername = State(initialValue: existingProfile?.sshUsername ?? "")
        _sshIdentityFile = State(initialValue: existingProfile?.sshIdentityFile)
        _sshCertificateFile = State(initialValue: existingProfile?.sshCertificateFile)
        _allowHeadlessRDPFallback = State(initialValue: existingProfile?.allowHeadlessRDPFallback ?? true)
    }

    public var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("连接目标") {
                    TextField("显示名称（可选）", text: $name, prompt: Text("例如：办公室台式机"))
                        .focused($initialFieldFocused)
                    TextField("主机或 IP", text: $host, prompt: Text("192.168.1.100 或 pc.local"))
                    TextField("端口", text: $portText)
                    TextField("用户名", text: $username, prompt: Text("Administrator 或 DOMAIN\\user"))
                }

                Section("凭据") {
                    Toggle("将密码保存到 macOS 钥匙串", isOn: $savePassword)
                    if savePassword {
                        SecureField(
                            existingProfile?.savePassword == true ? "留空保持当前已保存密码" : "输入 Windows 登录密码",
                            text: $password
                        )
                    } else {
                        Text("默认不保存密码，每次连接时手动输入。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("桌面与交互") {
                    Toggle("启用双向剪贴板与文件拖放", isOn: $clipboardEnabled)
                    Toggle("Mac 快捷键映射（⌘C/V/T/F/←/→、⌥←/→ 等）", isOn: $shortcutMappingEnabled)
                    Toggle("Retina 高分屏自适应分辨率", isOn: $retinaEnabled)
                    Toggle("播放 Windows 声音到 Mac", isOn: $audioEnabled)
                }

                Section("共享 Mac 文件夹") {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(sharedFolderSummaryTitle)
                                .foregroundStyle(sharedFolderPath == nil ? .secondary : .primary)
                            if let sharedFolderPath {
                                Text(sharedFolderPath)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        Spacer()
                        Menu(sharedFolderPath == nil ? "选择文件夹…" : "更改") {
                            Button("下载 (Downloads)") {
                                sharedFolderPath = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
                            }
                            Button("桌面 (Desktop)") {
                                sharedFolderPath = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first?.path
                            }
                            Button("选择其他文件夹…") {
                                pickSharedFolder()
                            }
                            if sharedFolderPath != nil {
                                Divider()
                                Button("关闭文件夹共享", role: .destructive) {
                                    sharedFolderPath = nil
                                }
                            }
                        }
                        .fixedSize()
                    }
                }

                Section("SSH 密钥管理（AI / CLI）") {
                    Toggle("启用 SSH 密钥/证书连接（推荐，不干扰桌面）", isOn: $sshEnabled)
                    if sshEnabled {
                        TextField("SSH 端口", text: $sshPortText, prompt: Text("22"))

                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sshIdentitySummaryTitle)
                                    .foregroundStyle(sshIdentityFile == nil ? .secondary : .primary)
                                if let sshIdentityFile {
                                    Text(sshIdentityFile)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            Spacer()
                            Button(sshIdentityFile == nil ? "选择私钥…" : "更改") {
                                pickSSHIdentityFile()
                            }
                            Button("生成密钥") {
                                generateAndSelectSSHKey()
                            }
                            if sshIdentityFile != nil {
                                Button("清除", role: .destructive) {
                                    sshIdentityFile = nil
                                }
                            }
                        }

                        Text("SSH 连接强制使用公钥/证书认证，禁止密码登录。")
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        DisclosureGroup(isExpanded: $isSSHAdvancedExpanded) {
                            TextField("SSH 用户名（可选）", text: $sshUsername, prompt: Text("默认复用 Windows 用户名"))
                            TextField("SSH 主机覆盖（可选）", text: $sshHost, prompt: Text("默认复用 RDP 主机"))
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(sshCertificateSummaryTitle)
                                        .foregroundStyle(sshCertificateFile == nil ? .secondary : .primary)
                                    if let sshCertificateFile {
                                        Text(sshCertificateFile)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                Spacer()
                                Button(sshCertificateFile == nil ? "选择证书…" : "更改") {
                                    pickSSHCertificateFile()
                                }
                                if sshCertificateFile != nil {
                                    Button("清除", role: .destructive) {
                                        sshCertificateFile = nil
                                    }
                                }
                            }
                            HStack {
                                Button("复制远端 OpenSSH 加固脚本（端口 \(resolvedSSHPortDisplay)）") {
                                    copyHostSSHSetupScript()
                                }
                                Spacer()
                            }
                        } label: {
                            Text("高级选项与远端加固脚本")
                                .foregroundStyle(.secondary)
                        }
                    }

                    Toggle("SSH 不可用时允许无头 RDP RAIL 回退", isOn: $allowHeadlessRDPFallback)

                    if let sshFeedbackMessage {
                        Text(sshFeedbackMessage)
                            .font(.caption)
                            .foregroundStyle(sshFeedbackIsError ? .red : .green)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .formStyle(.grouped)

            if let validationError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(validationError)
                        .foregroundStyle(.red)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.08))
            }

            Divider()

            HStack {
                Spacer()
                Button("取消") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button(existingProfile == nil ? "添加连接" : "保存更改") {
                    save()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(
            width: 500,
            height: 700
        )
        .onAppear {
            if existingProfile == nil {
                DispatchQueue.main.async {
                    initialFieldFocused = true
                }
            }
        }
    }

    private var sharedFolderSummaryTitle: String {
        guard let path = sharedFolderPath, !path.isEmpty else {
            return "未开启（Windows 中可直接访问 Mac 文件夹）"
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private var resolvedSSHPortDisplay: String {
        let trimmed = sshPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "22" : trimmed
    }

    private var sshIdentitySummaryTitle: String {
        guard let path = sshIdentityFile?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            if let detected = SSHKeyManager.detectBestLocalKey() {
                return "自动使用：\(URL(fileURLWithPath: detected.privateKeyPath).lastPathComponent)"
            }
            return "未选择私钥（请点击右侧选择或生成）"
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private var sshCertificateSummaryTitle: String {
        guard let path = sshCertificateFile?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            return "OpenSSH 证书（可选，*-cert.pub）"
        }
        return URL(fileURLWithPath: path).lastPathComponent
    }

    private func pickSharedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "共享此文件夹"
        if panel.runModal() == .OK, let url = panel.url {
            sharedFolderPath = url.path
        }
    }

    private func pickSSHIdentityFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)
        panel.prompt = "选择私钥"
        if panel.runModal() == .OK, let url = panel.url {
            sshIdentityFile = url.path
        }
    }

    private func pickSSHCertificateFile() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh", isDirectory: true)
        panel.prompt = "选择 SSH 证书"
        if panel.runModal() == .OK, let url = panel.url {
            sshCertificateFile = url.path
        }
    }

    private func generateAndSelectSSHKey() {
        do {
            let info = try SSHKeyManager.generateEd25519KeyPair()
            sshIdentityFile = info.privateKeyPath
            sshFeedbackIsError = false
            sshFeedbackMessage = "已生成并选用 Ed25519 私钥：\(info.privateKeyPath)"
        } catch {
            sshFeedbackIsError = true
            sshFeedbackMessage = error.localizedDescription
        }
    }

    private func copyHostSSHSetupScript() {
        let trimmedPort = sshPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = trimmedPort.isEmpty ? 22 : Int(trimmedPort), (1...65535).contains(port) else {
            sshFeedbackIsError = true
            sshFeedbackMessage = "请先填写有效的 SSH 端口（1-65535）。"
            return
        }
        var keyInfo = SSHKeyManager.detectBestLocalKey(preferredPrivateKeyPath: sshIdentityFile)
        if keyInfo == nil {
            do {
                keyInfo = try SSHKeyManager.generateEd25519KeyPair()
                if sshIdentityFile == nil {
                    sshIdentityFile = keyInfo?.privateKeyPath
                }
            } catch {
                sshFeedbackIsError = true
                sshFeedbackMessage = error.localizedDescription
                return
            }
        }
        guard let pubKey = keyInfo?.publicKeyContent else { return }
        let script = SSHSetupScriptBuilder.buildSetupScript(
            publicKey: pubKey,
            port: port,
            disablePasswordAuth: true,
            setDefaultShellToPowerShell: true
        )
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(script, forType: .string)
        sshFeedbackIsError = false
        sshFeedbackMessage = "已复制端口 \(port) 的 OpenSSH 加固脚本（仅密钥/证书登录）。"
    }

    private func save() {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            validationError = "请输入主机地址或 IP。"
            return
        }
        let hasInvalidChars = trimmedHost.unicodeScalars.contains {
            CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0)
        } || trimmedHost.contains("/")
        let colonCount = trimmedHost.filter { $0 == ":" }.count
        let isSingleColonHostPort = colonCount == 1
        if hasInvalidChars || isSingleColonHostPort {
            validationError = "主机地址格式无效：请勿包含空格、协议前缀或端口号（端口请在下方单独填写）。"
            return
        }
        guard let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1...65535).contains(port) else {
            validationError = "端口需在 1 到 65535 之间。"
            return
        }
        let parsedSSHPort: Int
        if sshEnabled {
            let trimmedSSHPort = sshPortText.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawSSHPort = trimmedSSHPort.isEmpty ? 22 : Int(trimmedSSHPort)
            guard let validSSHPort = rawSSHPort, (1...65535).contains(validSSHPort) else {
                validationError = "SSH 端口需在 1 到 65535 之间。"
                return
            }
            parsedSSHPort = validSSHPort
        } else {
            parsedSSHPort = existingProfile?.sshPort ?? 22
        }
        guard !trimmedUser.isEmpty else {
            validationError = "请输入 Windows 用户名。"
            return
        }
        let cleanedShare = sharedFolderPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedSSHHost = sshHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedSSHUser = sshUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedSSHIdentity = sshIdentityFile?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedSSHCert = sshCertificateFile?.trimmingCharacters(in: .whitespacesAndNewlines)
        let draftProfile = ConnectionProfile(
            id: existingProfile?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            host: trimmedHost,
            port: port,
            username: trimmedUser,
            savePassword: savePassword,
            clipboardEnabled: clipboardEnabled,
            shortcutMappingEnabled: shortcutMappingEnabled,
            retinaEnabled: retinaEnabled,
            audioEnabled: audioEnabled,
            sharedFolderPath: (cleanedShare?.isEmpty == false) ? cleanedShare : nil,
            savedWindowFrame: existingProfile?.savedWindowFrame,
            lastConnectedAt: existingProfile?.lastConnectedAt,
            savedRemoteApps: existingProfile?.savedRemoteApps ?? [],
            sshEnabled: sshEnabled,
            sshHost: cleanedSSHHost.isEmpty ? nil : cleanedSSHHost,
            sshPort: parsedSSHPort,
            sshUsername: cleanedSSHUser.isEmpty ? nil : cleanedSSHUser,
            sshIdentityFile: (cleanedSSHIdentity?.isEmpty == false) ? cleanedSSHIdentity : nil,
            sshCertificateFile: (cleanedSSHCert?.isEmpty == false) ? cleanedSSHCert : nil,
            allowHeadlessRDPFallback: allowHeadlessRDPFallback
        )
        guard !draftProfile.parsedDomainAndUser.user.isEmpty else {
            validationError = "用户名不能为空（若含域名，请使用 域名\\用户名 格式）。"
            return
        }
        if savePassword && existingProfile?.savePassword != true && password.isEmpty {
            validationError = "开启保存密码到钥匙串时请输入 Windows 密码。"
            return
        }

        let passwordToSave = savePassword && !password.isEmpty ? password : nil
        onSave(draftProfile, passwordToSave)
        dismiss()
    }
}
