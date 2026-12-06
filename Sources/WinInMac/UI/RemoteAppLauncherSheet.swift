import AppKit
import SwiftUI

public struct RemoteAppLauncherSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var editableProfile: ConnectionProfile
    let onLaunch: (ConnectionProfile, RemoteAppDefinition, Bool) -> Void
    let onProfileChanged: ((ConnectionProfile) -> Void)?
    let onCancel: (() -> Void)?

    @State private var runCommand: String = ""
    @State private var rememberCommand: Bool = true
    @State private var hoveredAppId: UUID?
    @State private var iconCache: [UUID: NSImage] = [:]
    @State private var hasAppsDirectory: Bool = false
    @State private var hasLaunched: Bool = false
    @FocusState private var isRunFieldFocused: Bool

    private let quickCommandChips: [String] = ["cmd", "calc", "powershell", "mspaint", "taskmgr"]

    public init(
        profile: ConnectionProfile,
        onLaunch: @escaping (ConnectionProfile, RemoteAppDefinition, Bool) -> Void,
        onProfileChanged: ((ConnectionProfile) -> Void)? = nil,
        onCancel: (() -> Void)? = nil
    ) {
        _editableProfile = State(initialValue: profile)
        self.onLaunch = onLaunch
        self.onProfileChanged = onProfileChanged
        self.onCancel = onCancel
    }

    private var quickApps: [RemoteAppDefinition] {
        editableProfile.quickLaunchRemoteApps
    }

    private var displayedApps: [RemoteAppDefinition] {
        let query = runCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return Array(quickApps.prefix(8))
        }
        let filtered = quickApps.filter { app in
            app.name.localizedCaseInsensitiveContains(query)
                || app.shortDisplayHint.localizedCaseInsensitiveContains(query)
                || app.program.localizedCaseInsensitiveContains(query)
        }
        return filtered.isEmpty ? Array(quickApps.prefix(8)) : Array(filtered.prefix(8))
    }

    private var resolvedPreview: RemoteAppDefinition? {
        RemoteAppCommandResolver.resolve(runCommand, savedApps: editableProfile.savedRemoteApps)
    }

    private var hasRecentHistory: Bool {
        !editableProfile.savedRemoteApps.isEmpty
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                Text("启动 Windows 应用")
                    .font(.headline)
                Text("\(editableProfile.displayName) · \(editableProfile.hostDisplay)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(hasRecentHistory ? "最近使用" : "常用应用")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("点击立即启动")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }

                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(), spacing: 10),
                                GridItem(.flexible(), spacing: 10)
                            ],
                            spacing: 10
                        ) {
                            ForEach(Array(displayedApps.enumerated()), id: \.element.id) { index, app in
                                appTile(app: app, quickIndex: index < 6 ? index + 1 : nil)
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("运行命令")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("输入命令后回车")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }

                        HStack(spacing: 8) {
                            Image(systemName: "terminal")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)

                            TextField(#"如 cmd、calc、notepad、||excel 或完整路径…"#, text: $runCommand)
                                .textFieldStyle(.plain)
                                .font(.callout)
                                .focused($isRunFieldFocused)
                                .onSubmit {
                                    launchFromRunBox()
                                }

                            if !runCommand.isEmpty {
                                Button {
                                    runCommand = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("清空")
                                .accessibilityLabel("清空命令")
                            }

                            Button("运行") {
                                launchFromRunBox()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(resolvedPreview == nil)
                            .keyboardShortcut(.defaultAction)
                        }
                        .padding(.horizontal, 11)
                        .padding(.vertical, 8)
                        .background(
                            Color(nsColor: .controlBackgroundColor),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(
                                    isRunFieldFocused
                                        ? Color.accentColor.opacity(0.65)
                                        : Color.primary.opacity(0.12),
                                    lineWidth: isRunFieldFocused ? 1.5 : 1
                                )
                        )

                        if let preview = resolvedPreview {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.turn.down.right")
                                    .font(.caption2)
                                    .foregroundStyle(Color.accentColor)
                                Text("将启动：\(preview.name)（\(preview.shortDisplayHint)）")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Toggle("记住", isOn: $rememberCommand)
                                    .toggleStyle(.checkbox)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.top, 2)
                        } else {
                            HStack(spacing: 6) {
                                Text("快捷输入：")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                                ForEach(quickCommandChips, id: \.self) { cmd in
                                    Button(cmd) {
                                        if let resolved = RemoteAppCommandResolver.resolve(cmd, savedApps: editableProfile.savedRemoteApps) {
                                            launchApp(resolved, recordInHistory: rememberCommand)
                                        }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                    .help("直接运行 \(cmd)")
                                }
                                Spacer()
                            }
                            .padding(.top, 2)
                        }
                    }
                }
                .padding(20)
            }

            Divider()

            HStack {
                if hasAppsDirectory {
                    Button("在访达中查看 Mac 应用") {
                        NSWorkspace.shared.activateFileViewerSelecting([DockProxyManager.appsDirectoryURL])
                    }
                    .buttonStyle(.borderless)
                    .font(.callout)
                } else {
                    Text("启动后的应用会自动驻留 macOS 程序坞，右键可永久保留。")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer()
                Button("取消") {
                    guard !hasLaunched else { return }
                    onCancel?()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(14)
        }
        .frame(width: 500, height: 468)
        .task(id: displayedApps.map(\.id)) {
            let appsSnapshot = displayedApps
            let displayName = editableProfile.displayName
            let dir = DockProxyManager.appsDirectoryURL
            let (dirExists, loaded) = await Task.detached(priority: .utility) { () -> (Bool, [UUID: NSImage]) in
                let exists = FileManager.default.fileExists(atPath: dir.path)
                var result: [UUID: NSImage] = [:]
                let suffixedName = DockProxyManager.sanitizeFileNameComponent(displayName)
                for app in appsSnapshot {
                    let base = DockProxyManager.sanitizeFileNameComponent(app.name, fallback: app.stableAppKey)
                    let primary = dir.appendingPathComponent("\(base).app/Contents/Resources/AppIcon.png")
                    if let img = NSImage(contentsOf: primary) {
                        result[app.id] = img
                    } else {
                        let alt = dir.appendingPathComponent("\(base) - \(suffixedName).app/Contents/Resources/AppIcon.png")
                        if let img = NSImage(contentsOf: alt) {
                            result[app.id] = img
                        }
                    }
                }
                return (exists, result)
            }.value
            hasAppsDirectory = dirExists
            for (id, image) in loaded {
                iconCache[id] = image
            }
        }
        .onAppear {
            DispatchQueue.main.async {
                isRunFieldFocused = true
            }
        }
    }

    private func isSavedRecent(_ app: RemoteAppDefinition) -> Bool {
        editableProfile.savedRemoteApps.contains { $0.id == app.id }
    }

    @ViewBuilder
    private func appTile(app: RemoteAppDefinition, quickIndex: Int?) -> some View {
        let isSaved = isSavedRecent(app)
        let baseButton = Button {
            launchApp(app, recordInHistory: true)
        } label: {
            HStack(spacing: 10) {
                appIconThumbnail(for: app)

                VStack(alignment: .leading, spacing: 1) {
                    Text(app.name)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(app.shortDisplayHint)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 8)

                if let quickIndex, !(isSaved && hoveredAppId == app.id) {
                    Text("⌘\(quickIndex)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                } else if app.lastLaunchedAt != nil && !(isSaved && hoveredAppId == app.id) {
                    Circle()
                        .fill(Color.accentColor.opacity(0.45))
                        .frame(width: 5, height: 5)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.primary.opacity(hoveredAppId == app.id ? 0.24 : 0.10), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)

        Group {
            if let quickIndex, (1...9).contains(quickIndex) {
                baseButton.keyboardShortcut(KeyEquivalent(Character("\(quickIndex)")), modifiers: .command)
            } else {
                baseButton
            }
        }
        .overlay(alignment: .trailing) {
            if isSaved && hoveredAppId == app.id {
                Button {
                    editableProfile.savedRemoteApps.removeAll { $0.id == app.id }
                    onProfileChanged?(editableProfile)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .padding(6)
                }
                .buttonStyle(.plain)
                .help("从最近使用移除")
                .accessibilityLabel("从最近使用移除")
                .padding(.trailing, 4)
            }
        }
        .onHover { hovering in
            hoveredAppId = hovering ? app.id : (hoveredAppId == app.id ? nil : hoveredAppId)
        }
    }

    @ViewBuilder
    private func appIconThumbnail(for app: RemoteAppDefinition) -> some View {
        if let nsImage = iconCache[app.id] {
            Image(nsImage: nsImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 28, height: 28)
        } else {
            Image(systemName: app.symbolName)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 28, height: 28)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
    }

    private func launchFromRunBox() {
        guard let resolved = resolvedPreview else { return }
        launchApp(resolved, recordInHistory: rememberCommand)
    }

    private func launchApp(_ app: RemoteAppDefinition, recordInHistory: Bool) {
        guard !hasLaunched else { return }
        hasLaunched = true
        onLaunch(editableProfile, app.normalizedForExecution(), recordInHistory)
        dismiss()
    }
}
