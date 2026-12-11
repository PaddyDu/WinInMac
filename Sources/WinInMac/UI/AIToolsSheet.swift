import AppKit
import SwiftUI

public struct AIToolsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: ConnectionStore
    @ObservedObject var aiManager: AIToolsManager

    @State private var selectedProfileID: UUID?
    @State private var sshPortText: String = "22"
    @State private var copiedScriptBriefly: Bool = false
    @State private var copiedPromptBriefly: Bool = false
    @State private var showPromptPreview: Bool = false
    @State private var showAdvanced: Bool = false

    public init(store: ConnectionStore, aiManager: AIToolsManager) {
        self.store = store
        self.aiManager = aiManager
    }

    private var selectedProfile: ConnectionProfile? {
        if let selectedProfileID,
           let matched = store.profiles.first(where: { $0.id == selectedProfileID }) {
            return matched
        }
        return store.profiles.first
    }

    private var isStep1Ready: Bool {
        if case .installedValid(_, _, let inPath) = aiManager.cliStatus {
            return inPath
        }
        return false
    }

    private var isStep2Verified: Bool {
        guard let profile = selectedProfile else { return false }
        if case .succeeded(let testedID, _) = aiManager.sshTestState {
            return testedID == profile.id
        }
        return false
    }

    private var isTestingSelectedProfile: Bool {
        guard let profile = selectedProfile else { return false }
        if case .testing(let testedID) = aiManager.sshTestState {
            return testedID == profile.id
        }
        return false
    }

    private var parsedSSHPort: Int? {
        let trimmed = sshPortText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return 22
        }
        guard let value = Int(trimmed), (1...65535).contains(value) else {
            return nil
        }
        return value
    }

    private var step2IsPrimaryAction: Bool {
        isStep1Ready && !isStep2Verified && !copiedScriptBriefly && !store.profiles.isEmpty
    }

    private var step3IsPrimaryAction: Bool {
        isStep1Ready && (isStep2Verified || copiedScriptBriefly || store.profiles.isEmpty)
    }

    private var exampleHostName: String {
        selectedProfile?.displayName ?? "我的 Windows 电脑"
    }

    private var promptSummaryBadgeText: String {
        if let profile = selectedProfile {
            return "已含「\(profile.displayName)」SSH :\(profile.sshPort)"
        }
        return "含命令规范与安全护栏"
    }

    private var promptPreviewText: String {
        AIAgentPromptGenerator.generate(profiles: store.profiles)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    step1CLICard
                    step2SSHCard
                    step3PromptCard
                    advancedSection
                }
                .padding(20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let message = aiManager.lastFeedbackMessage {
                feedbackBanner(message: message, isError: aiManager.lastFeedbackIsError)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 10)
            }

            Divider()

            HStack {
                Spacer()
                Button("完成") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 620, height: 620)
        .onAppear {
            aiManager.refreshStatus()
            syncSelectionOnAppearOrProfilesChange()
        }
        .onChange(of: store.profiles.map(\.id)) { _, _ in
            syncSelectionOnAppearOrProfilesChange()
        }
        .onChange(of: selectedProfileID) { _, _ in
            syncPortFromSelectedProfile()
            aiManager.resetSSHTestState()
        }
        .onChange(of: sshPortText) { _, _ in
            persistValidPortChangeIfNeeded()
        }
    }

    private var headerSection: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text("让 AI 直接管理你的 Windows")
                    .font(.headline)
                Text("按下面 3 步完成配置，AI 即可在后台安全执行 PowerShell 或操作界面，不顶掉你的桌面。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
    }

    private var step1CLICard: some View {
        StepCard(
            stepNumber: 1,
            title: "第 1 步 · 安装本机命令行工具",
            isCompleted: isStep1Ready,
            statusBadge: step1StatusText,
            statusColor: isStep1Ready ? .green : .orange
        ) {
            if isStep1Ready {
                Text("已就绪，终端与 AI Agent 现在可以直接调用 wininmac 命令。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text(step1GuidanceText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        switch aiManager.cliStatus {
                        case .notInstalled:
                            Button("安装命令行工具") {
                                _ = aiManager.installCLI()
                            }
                            .buttonStyle(.borderedProminent)
                        case .installedStale:
                            Button("更新入口") {
                                _ = aiManager.installCLI()
                            }
                            .buttonStyle(.borderedProminent)
                        case .installedValid(_, _, let inPath) where !inPath:
                            Button("自动写入 PATH") {
                                aiManager.configureZshPath()
                            }
                            .buttonStyle(.borderedProminent)
                        case .installedValid:
                            EmptyView()
                        }
                        Spacer()
                    }
                }
            }
        }
    }

    private var step1StatusText: String {
        switch aiManager.cliStatus {
        case .notInstalled:
            return "未安装"
        case .installedValid(_, _, let inPath):
            return inPath ? "已完成" : "待配置 PATH"
        case .installedStale:
            return "需要更新"
        }
    }

    private var step1GuidanceText: String {
        switch aiManager.cliStatus {
        case .notInstalled:
            return "需要在本机创建 wininmac 命令入口，AI Agent 才能从终端调用（默认复用你保存的钥匙串授权）。"
        case .installedStale:
            return "检测到命令行入口仍指向旧版本 WinInMac，点击下方按钮即可同步到当前应用。"
        case .installedValid(_, _, let inPath) where !inPath:
            return "命令已安装，但 ~/.local/bin 尚未加入 Shell PATH。点击下方按钮自动写入 ~/.zshrc。"
        case .installedValid:
            return ""
        }
    }

    private var step2SSHCard: some View {
        StepCard(
            stepNumber: 2,
            title: "第 2 步 · 在 Windows 上开启免密 SSH（推荐）",
            isCompleted: isStep2Verified,
            statusBadge: isStep2Verified ? "已连通" : (copiedScriptBriefly ? "已复制脚本" : nil),
            statusColor: isStep2Verified ? .green : .accentColor
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("选择目标主机并确认 SSH 端口（修改会自动保存），复制脚本后在 Windows 以「管理员身份」打开 PowerShell，粘贴回车运行即可自动开启 OpenSSH、写入公钥并禁用密码登录。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                hostAndPortRow

                HStack(spacing: 8) {
                    if step2IsPrimaryAction {
                        Button {
                            handleCopySetupScript()
                        } label: {
                            Label(
                                copiedScriptBriefly ? "已复制脚本" : "复制 Windows 配置脚本",
                                systemImage: copiedScriptBriefly ? "checkmark" : "doc.on.doc"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button {
                            handleCopySetupScript()
                        } label: {
                            Label(
                                copiedScriptBriefly ? "已复制脚本" : "复制 Windows 配置脚本",
                                systemImage: copiedScriptBriefly ? "checkmark" : "doc.on.doc"
                            )
                        }
                        .buttonStyle(.bordered)
                    }

                    if let profile = selectedProfile {
                        Button {
                            handleTestSSH(for: profile)
                        } label: {
                            HStack(spacing: 6) {
                                if isTestingSelectedProfile {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                                Text(isTestingSelectedProfile ? "正在检测…" : "测试 SSH 连接")
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(isTestingSelectedProfile)
                    }

                    Spacer()
                }

                if let testBanner = currentSSHTestBanner {
                    inlineTestStatusBanner(message: testBanner.message, isSuccess: testBanner.isSuccess)
                }

                Text("每台 Windows 只需配置一次；如果暂不配置 SSH，也可跳过此步直接看第 3 步（无桌面连接时会自动回退无头 RDP）。")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder
    private var hostAndPortRow: some View {
        HStack(spacing: 10) {
            if !store.profiles.isEmpty {
                Picker("目标主机", selection: Binding(
                    get: { selectedProfile?.id ?? store.profiles.first?.id },
                    set: { selectedProfileID = $0 }
                )) {
                    ForEach(store.profiles) { profile in
                        Text("\(profile.displayName)（\(profile.effectiveSSHHost)）")
                            .tag(Optional(profile.id))
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 280, alignment: .leading)
            } else {
                Text("尚未添加 Windows 连接，可先按指定端口生成配置脚本。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Text("SSH 端口")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("22", text: $sshPortText)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 64)
            }
        }
    }

    private var currentSSHTestBanner: (message: String, isSuccess: Bool)? {
        guard let profile = selectedProfile else { return nil }
        switch aiManager.sshTestState {
        case .succeeded(let id, let message) where id == profile.id:
            return (message, true)
        case .failed(let id, let message) where id == profile.id:
            return (message, false)
        default:
            return nil
        }
    }

    private var step3PromptCard: some View {
        StepCard(
            stepNumber: 3,
            title: "第 3 步 · 复制提示词发给你的 AI",
            isCompleted: copiedPromptBriefly,
            statusBadge: promptSummaryBadgeText,
            statusColor: .secondary
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("点击复制提示词，粘贴发给 Claude Code、Codex、Cursor 等 AI Agent。之后你可以直接对它说：「帮我查看 \(exampleHostName) 的 CPU 和内存占用」。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    if step3IsPrimaryAction {
                        Button {
                            handleCopyPrompt()
                        } label: {
                            Label(
                                copiedPromptBriefly ? "已复制 AI 提示词" : "复制 AI 提示词",
                                systemImage: copiedPromptBriefly ? "checkmark" : "doc.on.doc"
                            )
                        }
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button {
                            handleCopyPrompt()
                        } label: {
                            Label(
                                copiedPromptBriefly ? "已复制 AI 提示词" : "复制 AI 提示词",
                                systemImage: copiedPromptBriefly ? "checkmark" : "doc.on.doc"
                            )
                        }
                        .buttonStyle(.bordered)
                    }

                    Button(showPromptPreview ? "收起预览" : "查看提示词内容") {
                        showPromptPreview.toggle()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Spacer()
                }

                if showPromptPreview {
                    ScrollView {
                        Text(promptPreviewText)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                    }
                    .frame(height: 136)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                    )
                }
            }
        }
    }

    private var advancedSection: some View {
        DisclosureGroup("高级设置与维护", isExpanded: $showAdvanced) {
            VStack(alignment: .leading, spacing: 10) {
                Toggle("允许 AI 控制当前已连接的会话（仅限本机用户）", isOn: $aiManager.ipcEnabled)
                    .font(.caption)

                Divider()

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("命令行入口路径")
                            .font(.caption.weight(.medium))
                        Text(cliAdvancedPathText)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button("重新安装") {
                        _ = aiManager.installCLI()
                    }
                    .controlSize(.small)
                    if aiManager.cliStatus.isInstalled {
                        Button("卸载", role: .destructive) {
                            _ = aiManager.uninstallCLI()
                        }
                        .controlSize(.small)
                    }
                }

                Divider()

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("本机 SSH 密钥（仅公钥/证书认证，禁用密码）")
                            .font(.caption.weight(.medium))
                        Text(aiManager.localSSHKey?.privateKeyPath ?? "尚未生成 ~/.ssh/wininmac_ed25519")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button(aiManager.localSSHKey == nil ? "生成密钥" : "检查/生成") {
                        _ = aiManager.generateSSHKeyPair()
                    }
                    .controlSize(.small)
                    if aiManager.localSSHKey != nil {
                        Button("复制公钥") {
                            aiManager.copySSHPublicKey()
                        }
                        .controlSize(.small)
                    }
                }

                Divider()

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("本机 IPC 与审计日志")
                            .font(.caption.weight(.medium))
                        Text(LocalIPCSocketPath.defaultPath())
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button("在访达中查看审计日志") {
                        aiManager.revealAuditLog()
                    }
                    .controlSize(.small)
                }
            }
            .padding(.top, 8)
            .padding(.horizontal, 4)
        }
        .font(.subheadline.weight(.medium))
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var cliAdvancedPathText: String {
        switch aiManager.cliStatus {
        case .notInstalled(let defaultPath):
            return "未安装（默认位置：\(defaultPath)）"
        case .installedValid(let wrapperPath, _, _):
            return wrapperPath
        case .installedStale(let wrapperPath, _, _, _):
            return "\(wrapperPath)（待更新）"
        }
    }

    private func inlineTestStatusBanner(message: String, isSuccess: Bool) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(isSuccess ? .green : .orange)
                .padding(.top, 1)
            Text(message)
                .font(.caption)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background((isSuccess ? Color.green : Color.orange).opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func feedbackBanner(message: String, isError: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? .red : .green)
            Text(message)
                .font(.caption)
                .foregroundStyle(isError ? .red : .primary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background((isError ? Color.red : Color.green).opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func syncSelectionOnAppearOrProfilesChange() {
        if let selectedProfileID, store.profiles.contains(where: { $0.id == selectedProfileID }) {
            syncPortFromSelectedProfile()
        } else {
            selectedProfileID = store.profiles.first?.id
            syncPortFromSelectedProfile()
        }
    }

    private func syncPortFromSelectedProfile() {
        if let profile = selectedProfile {
            let validPort = (1...65535).contains(profile.sshPort) ? profile.sshPort : 22
            let targetText = "\(validPort)"
            if sshPortText != targetText {
                sshPortText = targetText
            }
        } else if sshPortText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sshPortText = "22"
        }
    }

    @discardableResult
    private func persistValidPortChangeIfNeeded() -> Int? {
        guard let port = parsedSSHPort else { return nil }
        if var profile = selectedProfile, profile.sshPort != port {
            profile.sshPort = port
            store.update(profile)
            aiManager.resetSSHTestState()
        }
        return port
    }

    private func handleCopySetupScript() {
        guard let port = parsedSSHPort else {
            aiManager.lastFeedbackIsError = true
            aiManager.lastFeedbackMessage = "SSH 端口需在 1 到 65535 之间。"
            return
        }
        persistValidPortChangeIfNeeded()
        let profile = selectedProfile
        aiManager.copySSHSetupScript(
            port: port,
            preferredPrivateKeyPath: profile?.effectiveSSHIdentityFile,
            hostDisplayName: profile?.displayName
        )
        copiedScriptBriefly = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            copiedScriptBriefly = false
        }
    }

    private func handleTestSSH(for profile: ConnectionProfile) {
        guard let port = parsedSSHPort else {
            aiManager.lastFeedbackIsError = true
            aiManager.lastFeedbackMessage = "SSH 端口需在 1 到 65535 之间。"
            return
        }
        var effectiveProfile = profile
        if effectiveProfile.sshPort != port {
            effectiveProfile.sshPort = port
            store.update(effectiveProfile)
        }
        aiManager.testSSHConnection(for: effectiveProfile)
    }

    private func handleCopyPrompt() {
        aiManager.copyAgentPrompt(profiles: store.profiles)
        copiedPromptBriefly = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            copiedPromptBriefly = false
        }
    }
}

private struct StepCard<Content: View>: View {
    let stepNumber: Int
    let title: String
    let isCompleted: Bool
    let statusBadge: String?
    let statusColor: Color
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                stepBadge

                Text(title)
                    .font(.subheadline.weight(.semibold))

                Spacer(minLength: 8)

                if let statusBadge, !statusBadge.isEmpty {
                    Text(statusBadge)
                        .font(.caption)
                        .foregroundStyle(statusColor)
                }
            }

            content()
                .padding(.leading, 28)
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var stepBadge: some View {
        ZStack {
            Circle()
                .fill(isCompleted ? Color.green.opacity(0.16) : Color.accentColor.opacity(0.14))
                .frame(width: 20, height: 20)
            if isCompleted {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.green)
            } else {
                Text("\(stepNumber)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.accentColor)
            }
        }
    }
}
