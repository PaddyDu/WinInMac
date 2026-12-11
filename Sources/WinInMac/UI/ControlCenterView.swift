import SwiftUI

public struct ControlCenterView: View {
    @ObservedObject var store: ConnectionStore
    @ObservedObject var windowManager: SessionWindowManager
    @ObservedObject private var dockBridge = DockProxyHostBridge.shared
    @ObservedObject private var updateManager = AppUpdateManager.shared
    @ObservedObject private var aiManager = AIToolsManager.shared

    @State private var searchText: String = ""
    @State private var activeSheet: ActiveSheet?
    @State private var pendingSheet: ActiveSheet?
    @State private var deleteCandidate: ConnectionProfile?
    @State private var alertMessage: String?
    @State private var pendingAlertMessage: String?
    @State private var lastPresentedSheet: ActiveSheet?
    @State private var resolvedPasswordPromptIDs: Set<String> = []
    @State private var isHoveringUpdateBadge: Bool = false

    private enum PasswordPromptTarget: Identifiable {
        case desktop(ConnectionProfile)
        case remoteApp(ConnectionProfile, RemoteAppDefinition, Bool, pid_t?)

        var id: String {
            switch self {
            case .desktop(let p): return "desktop-\(p.id.uuidString)"
            case .remoteApp(let p, let app, _, _): return "rail-\(p.id.uuidString)-\(app.stableAppKey)"
            }
        }

        var profile: ConnectionProfile {
            switch self {
            case .desktop(let p), .remoteApp(let p, _, _, _): return p
            }
        }
    }

    private enum ActiveSheet: Identifiable {
        case newConnection
        case editConnection(ConnectionProfile)
        case remoteAppLauncher(ConnectionProfile)
        case passwordPrompt(PasswordPromptTarget)
        case appUpdate
        case aiTools

        var id: String {
            switch self {
            case .newConnection:
                return "new"
            case .editConnection(let p):
                return "edit-\(p.id.uuidString)"
            case .remoteAppLauncher(let p):
                return "launcher-\(p.id.uuidString)"
            case .passwordPrompt(let target):
                return "pwd-\(target.id)"
            case .appUpdate:
                return "app-update"
            case .aiTools:
                return "ai-tools"
            }
        }
    }

    public init(store: ConnectionStore, windowManager: SessionWindowManager) {
        self.store = store
        self.windowManager = windowManager
    }

    private var filteredProfiles: [ConnectionProfile] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return store.profiles }
        return store.profiles.filter {
            $0.name.localizedCaseInsensitiveContains(query) ||
            $0.host.localizedCaseInsensitiveContains(query) ||
            $0.username.localizedCaseInsensitiveContains(query)
        }
    }

    private var activeCount: Int {
        store.profiles.filter { windowManager.status(for: $0.id)?.isConnected == true }.count
    }

    public var body: some View {
        Group {
            if store.profiles.isEmpty {
                emptyState
            } else {
                machineWorkspace
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .background(ControlCenterWindowAccessor(windowManager: windowManager))
        .frame(minWidth: 560, minHeight: 420)
        .toolbar {
            navigationTitleToolbarItem
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    aiManager.openSheet()
                } label: {
                    Label("AI 接入", systemImage: "terminal")
                }
                .help("AI 接入与命令行设置")

                Button {
                    presentSheet(.newConnection)
                } label: {
                    Label("新增连接", systemImage: "plus")
                }
                .keyboardShortcut("n", modifiers: .command)
                .help("新增 Windows 连接 (⌘N)")
            }
        }
        .sheet(item: $activeSheet, onDismiss: handleSheetDismissed) { sheet in
            sheetContent(for: sheet)
        }
        .alert("删除连接「\(deleteCandidate?.displayName ?? "")」？", isPresented: Binding(
            get: { deleteCandidate != nil },
            set: { if !$0 { deleteCandidate = nil } }
        )) {
            if deleteCandidate?.savePassword == true {
                Button("删除连接与保存密码", role: .destructive) {
                    let target = deleteCandidate
                    deleteCandidate = nil
                    if let target {
                        windowManager.closeWindow(for: target.id, captureThumbnail: false)
                        store.delete(target, deleteSavedPassword: true)
                    }
                }
                Button("仅删除连接") {
                    let target = deleteCandidate
                    deleteCandidate = nil
                    if let target {
                        windowManager.closeWindow(for: target.id, captureThumbnail: false)
                        store.delete(target, deleteSavedPassword: false)
                    }
                }
            } else {
                Button("删除", role: .destructive) {
                    let target = deleteCandidate
                    deleteCandidate = nil
                    if let target {
                        windowManager.closeWindow(for: target.id, captureThumbnail: false)
                        store.delete(target, deleteSavedPassword: true)
                    }
                }
            }
            Button("取消", role: .cancel) {
                deleteCandidate = nil
            }
        } message: {
            Text(deleteCandidate?.savePassword == true
                 ? "此连接在 macOS 钥匙串中保存了密码，可一并清除。"
                 : "删除后需要重新填写主机与账号信息。")
        }
        .alert("提示", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("确定", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
        .onChange(of: alertMessage) { _, next in
            if next == nil {
                DispatchQueue.main.async {
                    drainPendingModals()
                }
            }
        }
        .onChange(of: deleteCandidate) { _, next in
            if next == nil {
                DispatchQueue.main.async {
                    drainPendingModals()
                }
            }
        }
        .onChange(of: store.lastError, initial: true) { _, newError in
            guard let newError, !newError.isEmpty else { return }
            presentAlert(newError)
            store.lastError = nil
        }
        .onAppear {
            DockProxyHostBridge.shared.configure(store: store, windowManager: windowManager)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                updateManager.checkForUpdatesInBackgroundIfNeeded()
            }
        }
        .onChange(of: updateManager.presentUpdateSheetToken, initial: true) { _, token in
            guard token != nil else { return }
            updateManager.presentUpdateSheetToken = nil
            presentSheet(.appUpdate)
        }
        .onChange(of: aiManager.presentSheetToken, initial: true) { _, token in
            guard token != nil else { return }
            aiManager.presentSheetToken = nil
            presentSheet(.aiTools)
        }
        .onChange(of: dockBridge.pendingPasswordLaunch, initial: true) { _, request in
            guard let request else { return }
            presentSheet(.passwordPrompt(.remoteApp(request.profile, request.app, true, request.proxyPID)))
            dockBridge.pendingPasswordLaunch = nil
        }
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            Image(systemName: "macwindow.and.cursorarrow")
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                Text("添加第一台 Windows 电脑")
                    .font(.title3.weight(.semibold))
                Text("通过局域网或 VPN 直连 Windows 10/11 专业版，无需在远端安装额外服务端。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }

            Button {
                presentSheet(.newConnection)
            } label: {
                Label("新增 Windows 连接", systemImage: "plus")
                    .padding(.horizontal, 10)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var machineWorkspace: some View {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if store.profiles.count == 1 && trimmedQuery.isEmpty, let singleProfile = filteredProfiles.first {
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                MachineCardView(
                    profile: singleProfile,
                    activeMode: windowManager.activeMode(for: singleProfile.id),
                    sessionState: windowManager.status(for: singleProfile.id),
                    thumbnailRevision: windowManager.thumbnailRevision,
                    isHero: true,
                    onPrimaryAction: { handlePrimaryCardAction(for: singleProfile) },
                    onPreviewTap: { handlePreviewTap(for: singleProfile) },
                    onLaunchRemoteApp: { presentSheet(.remoteAppLauncher(singleProfile)) },
                    onDisconnect: { windowManager.disconnect(for: singleProfile.id) },
                    onEdit: { presentSheet(.editConnection(singleProfile)) },
                    onDelete: { deleteCandidate = singleProfile }
                )
                .frame(maxWidth: 540)
                Spacer(minLength: 0)
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 12) {
                        Text("\(store.profiles.count) 台电脑")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)

                        if activeCount > 0 {
                            Text("·")
                                .foregroundStyle(.tertiary)
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 7, height: 7)
                                Text("已连接 \(activeCount) 台")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        Spacer()

                        if store.profiles.count > 4 || !searchText.isEmpty {
                            HStack(spacing: 6) {
                                Image(systemName: "magnifyingglass")
                                    .foregroundStyle(.secondary)
                                    .font(.caption)
                                TextField("搜索名称或主机", text: $searchText)
                                    .textFieldStyle(.plain)
                                    .frame(width: 170)
                                if !searchText.isEmpty {
                                    Button {
                                        searchText = ""
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("清空搜索")
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
                            )
                        }
                    }

                    if filteredProfiles.isEmpty {
                        VStack(spacing: 12) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 28, weight: .light))
                                .foregroundStyle(.secondary)
                            Text("未找到匹配的连接")
                                .font(.headline)
                            Button("清除搜索") {
                                searchText = ""
                            }
                            .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 270, maximum: 350), spacing: 18)],
                            alignment: .leading,
                            spacing: 18
                        ) {
                            ForEach(filteredProfiles) { profile in
                                MachineCardView(
                                    profile: profile,
                                    activeMode: windowManager.activeMode(for: profile.id),
                                    sessionState: windowManager.status(for: profile.id),
                                    thumbnailRevision: windowManager.thumbnailRevision,
                                    isHero: false,
                                    onPrimaryAction: { handlePrimaryCardAction(for: profile) },
                                    onPreviewTap: { handlePreviewTap(for: profile) },
                                    onLaunchRemoteApp: { presentSheet(.remoteAppLauncher(profile)) },
                                    onDisconnect: { windowManager.disconnect(for: profile.id) },
                                    onEdit: { presentSheet(.editConnection(profile)) },
                                    onDelete: { deleteCandidate = profile }
                                )
                            }
                        }
                    }
                }
                .padding(22)
            }
        }
    }

    private func handlePrimaryCardAction(for profile: ConnectionProfile) {
        switch windowManager.activeMode(for: profile.id) {
        case .none:
            startConnect(profile: profile)
        case .desktop:
            _ = windowManager.focusDesktop(for: profile.id)
        case .remoteApp:
            switchToDesktop(profile: profile)
        }
    }

    private func handlePreviewTap(for profile: ConnectionProfile) {
        switch windowManager.activeMode(for: profile.id) {
        case .none:
            startConnect(profile: profile)
        case .desktop:
            _ = windowManager.focusDesktop(for: profile.id)
        case .remoteApp:
            if !windowManager.focusRemoteApp(for: profile.id) {
                presentSheet(.remoteAppLauncher(profile))
            }
        }
    }

    private func switchToDesktop(profile: ConnectionProfile) {
        if let activePass = windowManager.activeSessionPassword(for: profile.id), !activePass.isEmpty {
            openSession(profile: profile, password: activePass)
            return
        }
        startConnect(profile: profile)
    }

    private func startConnect(profile: ConnectionProfile) {
        if windowManager.focusDesktop(for: profile.id) {
            return
        }

        if let activePass = windowManager.activeSessionPassword(for: profile.id), !activePass.isEmpty {
            openSession(profile: profile, password: activePass)
            return
        }

        if profile.savePassword {
            do {
                if let saved = try KeychainStore.shared.loadPassword(for: profile.id), !saved.isEmpty {
                    openSession(profile: profile, password: saved)
                    return
                }
            } catch {
                AppLogger.security.error("Failed to load password from keychain: \(error.localizedDescription, privacy: .public)")
            }
        }
        presentSheet(.passwordPrompt(.desktop(profile)))
    }

    private func startRemoteApp(profile: ConnectionProfile, app: RemoteAppDefinition, rememberInHistory: Bool) {
        if windowManager.activeRailCoordinators[profile.id] != nil {
            windowManager.openRemoteApp(profile: profile, password: "", app: app, rememberInHistory: rememberInHistory) { updated in
                store.update(updated)
            }
            return
        }

        if let activePass = windowManager.activeSessionPassword(for: profile.id), !activePass.isEmpty {
            openRemoteAppSession(profile: profile, password: activePass, app: app, rememberInHistory: rememberInHistory)
            return
        }

        if profile.savePassword {
            do {
                if let saved = try KeychainStore.shared.loadPassword(for: profile.id), !saved.isEmpty {
                    openRemoteAppSession(profile: profile, password: saved, app: app, rememberInHistory: rememberInHistory)
                    return
                }
            } catch {
                AppLogger.security.error("Failed to load password from keychain: \(error.localizedDescription, privacy: .public)")
            }
        }
        presentSheet(.passwordPrompt(.remoteApp(profile, app, rememberInHistory, nil)))
    }

    @ViewBuilder
    private func sheetContent(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .newConnection:
            ConnectionEditorSheet(existingProfile: nil) { savedProfile, newPassword in
                let finalProfile = persistPasswordIfRequested(
                    profile: savedProfile,
                    password: newPassword,
                    previousSavePassword: false
                )
                store.add(finalProfile)
            }

        case .editConnection(let profile):
            ConnectionEditorSheet(existingProfile: profile) { savedProfile, newPassword in
                let latest = store.profiles.first(where: { $0.id == savedProfile.id })
                var merged = savedProfile
                if let latest {
                    merged.savedWindowFrame = latest.savedWindowFrame
                    merged.lastConnectedAt = latest.lastConnectedAt
                    merged.savedRemoteApps = latest.savedRemoteApps
                }
                let finalProfile = persistPasswordIfRequested(
                    profile: merged,
                    password: newPassword,
                    previousSavePassword: latest?.savePassword ?? profile.savePassword
                )
                store.update(finalProfile)
                windowManager.syncUpdatedProfile(finalProfile, updatedPassword: newPassword)
            }

        case .remoteAppLauncher(let profile):
            RemoteAppLauncherSheet(
                profile: profile,
                onLaunch: { updatedProfile, app, rememberInHistory in
                    let latest = store.profiles.first(where: { $0.id == updatedProfile.id }) ?? updatedProfile
                    if updatedProfile.savedRemoteApps != latest.savedRemoteApps {
                        var merged = latest
                        merged.savedRemoteApps = updatedProfile.savedRemoteApps
                        store.update(merged)
                        windowManager.syncUpdatedProfile(merged)
                        startRemoteApp(profile: merged, app: app, rememberInHistory: rememberInHistory)
                    } else {
                        startRemoteApp(profile: latest, app: app, rememberInHistory: rememberInHistory)
                    }
                },
                onProfileChanged: { updatedProfile in
                    var merged = store.profiles.first(where: { $0.id == updatedProfile.id }) ?? updatedProfile
                    merged.savedRemoteApps = updatedProfile.savedRemoteApps
                    store.update(merged)
                    windowManager.syncUpdatedProfile(merged)
                }
            )

        case .passwordPrompt(let target):
            PasswordPromptSheet(
                profile: target.profile,
                onSubmit: { enteredPassword, shouldSave in
                    resolvedPasswordPromptIDs.insert(target.id)
                    var activeProfile = store.profiles.first(where: { $0.id == target.profile.id }) ?? target.profile
                    if shouldSave {
                        do {
                            try KeychainStore.shared.savePassword(enteredPassword, for: activeProfile.id)
                            activeProfile.savePassword = true
                            store.update(activeProfile)
                        } catch {
                            presentAlert(error.localizedDescription)
                        }
                    }
                    switch target {
                    case .desktop:
                        openSession(profile: activeProfile, password: enteredPassword)
                    case .remoteApp(_, let app, let rememberInHistory, let proxyPID):
                        if let proxyPID {
                            DockProxyManager.shared.attachColdLaunchedProxy(
                                profile: activeProfile,
                                app: app,
                                pid: proxyPID
                            )
                        }
                        openRemoteAppSession(
                            profile: activeProfile,
                            password: enteredPassword,
                            app: app,
                            rememberInHistory: rememberInHistory
                        )
                    }
                },
                onCancel: {
                    resolvedPasswordPromptIDs.insert(target.id)
                    if case .remoteApp(let profile, let app, _, let proxyPID) = target, let proxyPID {
                        DockProxyManager.shared.terminateWaitingColdLaunchProxy(
                            profileID: profile.id,
                            appKey: app.stableAppKey,
                            pid: proxyPID
                        )
                    }
                }
            )
        case .appUpdate:
            AppUpdateSheet(updateManager: updateManager)
        case .aiTools:
            AIToolsSheet(store: store, aiManager: aiManager)
        }
    }

    @ToolbarContentBuilder
    private var navigationTitleToolbarItem: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .navigation) {
                titleAndUpdateBadge
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .navigation) {
                titleAndUpdateBadge
            }
        }
    }

    private var titleAndUpdateBadge: some View {
        HStack(spacing: 8) {
            Text("WinInMac")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary)

            if let release = updateManager.availableUpdate {
                Button {
                    updateManager.prepareToPresentAvailableUpdate()
                    presentSheet(.appUpdate)
                } label: {
                    Text("new")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(
                            Capsule(style: .continuous)
                                .fill(Color.accentColor.opacity(isHoveringUpdateBadge ? 0.85 : 1.0))
                        )
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    isHoveringUpdateBadge = hovering
                }
                .help("发现新版本 \(release.displayVersion)，点击查看并更新")
                .accessibilityLabel("发现新版本 \(release.displayVersion)，点击更新")
            }
        }
        .fixedSize()
    }

    private func handleSheetDismissed() {
        if let dismissed = lastPresentedSheet {
            lastPresentedSheet = nil
            if case .passwordPrompt(let target) = dismissed,
               resolvedPasswordPromptIDs.remove(target.id) == nil,
               case .remoteApp(let profile, let app, _, let proxyPID) = target,
               let proxyPID {
                DockProxyManager.shared.terminateWaitingColdLaunchProxy(
                    profileID: profile.id,
                    appKey: app.stableAppKey,
                    pid: proxyPID
                )
            }
        }
        DispatchQueue.main.async {
            drainPendingModals()
        }
    }

    private func presentSheet(_ sheet: ActiveSheet) {
        if activeSheet?.id == sheet.id {
            if case .passwordPrompt(.remoteApp(let p, let app, _, let newPID)) = sheet,
               let newPID,
               case .passwordPrompt(.remoteApp(_, _, _, let oldPID)) = activeSheet,
               oldPID != newPID {
                DockProxyManager.shared.terminateDuplicateWaitingProxy(
                    profileID: p.id,
                    appKey: app.stableAppKey,
                    pid: newPID
                )
            }
            return
        }
        if pendingSheet?.id == sheet.id {
            if case .passwordPrompt(.remoteApp(let p, let app, _, let newPID)) = sheet,
               let newPID,
               case .passwordPrompt(.remoteApp(_, _, _, let oldPID)) = pendingSheet,
               oldPID != newPID {
                DockProxyManager.shared.terminateDuplicateWaitingProxy(
                    profileID: p.id,
                    appKey: app.stableAppKey,
                    pid: newPID
                )
            }
            return
        }
        if activeSheet == nil && alertMessage == nil && deleteCandidate == nil {
            lastPresentedSheet = sheet
            activeSheet = sheet
        } else {
            if case .passwordPrompt(.remoteApp(let p, let app, _, let oldPID)) = pendingSheet,
               let oldPID {
                DockProxyManager.shared.terminateWaitingColdLaunchProxy(
                    profileID: p.id,
                    appKey: app.stableAppKey,
                    pid: oldPID
                )
            }
            pendingSheet = sheet
        }
    }

    private func presentAlert(_ message: String) {
        if activeSheet == nil && alertMessage == nil && deleteCandidate == nil {
            alertMessage = message
        } else {
            pendingAlertMessage = message
        }
    }

    private func drainPendingModals() {
        guard activeSheet == nil, alertMessage == nil, deleteCandidate == nil else { return }
        if let nextAlert = pendingAlertMessage {
            pendingAlertMessage = nil
            alertMessage = nextAlert
            return
        }
        if let nextSheet = pendingSheet {
            pendingSheet = nil
            lastPresentedSheet = nextSheet
            activeSheet = nextSheet
        }
    }

    private func openSession(profile: ConnectionProfile, password: String) {
        windowManager.openOrFocus(profile: profile, password: password) { updated in
            store.update(updated)
        }
    }

    private func openRemoteAppSession(
        profile: ConnectionProfile,
        password: String,
        app: RemoteAppDefinition,
        rememberInHistory: Bool
    ) {
        windowManager.openRemoteApp(
            profile: profile,
            password: password,
            app: app,
            rememberInHistory: rememberInHistory
        ) { updated in
            store.update(updated)
        }
    }

    private func persistPasswordIfRequested(
        profile: ConnectionProfile,
        password: String?,
        previousSavePassword: Bool
    ) -> ConnectionProfile {
        var result = profile
        if profile.savePassword {
            if let password, !password.isEmpty {
                do {
                    try KeychainStore.shared.savePassword(password, for: profile.id)
                } catch {
                    result.savePassword = previousSavePassword
                    presentAlert(error.localizedDescription)
                }
            }
        } else {
            do {
                try KeychainStore.shared.deletePassword(for: profile.id)
            } catch {
                AppLogger.security.error("Failed to delete password from keychain: \(error.localizedDescription, privacy: .public)")
                presentAlert(error.localizedDescription)
            }
        }
        return result
    }
}

private struct MachineCardView: View {
    let profile: ConnectionProfile
    let activeMode: ActiveSessionMode
    let sessionState: SessionState?
    let thumbnailRevision: Int
    let isHero: Bool
    let onPrimaryAction: () -> Void
    let onPreviewTap: () -> Void
    let onLaunchRemoteApp: () -> Void
    let onDisconnect: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false
    @State private var isStageHovered = false
    @State private var cachedThumbnail: NSImage?

    private var isActiveWindow: Bool {
        activeMode != .none || sessionState != nil
    }

    private var statusColor: Color {
        guard let sessionState else { return Color.secondary.opacity(0.55) }
        switch sessionState {
        case .connected: return .green
        case .connecting, .reconnecting: return .orange
        case .cannotRecover, .failed: return .red
        case .disconnected: return Color.secondary.opacity(0.55)
        }
    }

    private var baseStatusText: String {
        guard let sessionState else { return "未连接" }
        switch sessionState {
        case .connected: return "已连接"
        case .connecting: return "连接中"
        case .reconnecting(let attempt, let max, _): return "重连中 \(attempt)/\(max)"
        case .cannotRecover: return "需重连"
        case .failed: return "连接失败"
        case .disconnected: return "已断开"
        }
    }

    private var statusText: String {
        switch activeMode {
        case .none:
            return baseStatusText
        case .desktop:
            return "桌面 · \(baseStatusText)"
        case .remoteApp:
            return "独立窗口 · \(baseStatusText)"
        }
    }

    private var primaryButtonTitle: String {
        switch activeMode {
        case .none:
            return "连接"
        case .desktop:
            return "显示桌面"
        case .remoteApp:
            return "切到桌面"
        }
    }

    private var primaryButtonHelp: String {
        switch activeMode {
        case .none:
            return "连接完整 Windows 桌面"
        case .desktop:
            return "将运行中的 Windows 桌面窗口切到最前"
        case .remoteApp:
            return "关闭所有独立应用窗口并切换到完整 Windows 桌面"
        }
    }

    private var remoteAppButtonHelp: String {
        switch activeMode {
        case .desktop:
            return "关闭桌面窗口并切换到独立应用窗口 (RemoteApp)"
        case .remoteApp:
            return "启动更多 Windows 应用 (RemoteApp)"
        case .none:
            return "以独立 Mac 窗口运行 Windows 应用 (RemoteApp)"
        }
    }

    private var previewCenterSymbol: String {
        switch activeMode {
        case .none:
            return "play.fill"
        case .desktop:
            return "macwindow"
        case .remoteApp:
            return "macwindow.on.rectangle"
        }
    }

    private var thumbnailTaskKey: String {
        "\(profile.id.uuidString)-\(thumbnailRevision)"
    }

    var body: some View {
        let outerRadius: CGFloat = isHero ? 16 : 12
        VStack(alignment: .leading, spacing: 0) {
            previewStage
                .padding(.top, isHero ? 10 : 8)
                .padding(.horizontal, isHero ? 10 : 8)

            infoFooter
        }
        .background(
            Color(nsColor: .controlBackgroundColor),
            in: RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
        )
        .clipShape(RoundedRectangle(cornerRadius: outerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(isHovered ? 0.18 : 0.09), lineWidth: 1)
        )
        .shadow(
            color: .black.opacity(isHovered ? 0.24 : 0.14),
            radius: isHovered ? 16 : 10,
            y: isHovered ? 6 : 3
        )
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) {
                isHovered = hovering
            }
        }
        .task(id: thumbnailTaskKey) {
            cachedThumbnail = ThumbnailStore.shared.loadThumbnail(for: profile.id)
        }
        .contextMenu {
            switch activeMode {
            case .none:
                Button("连接完整桌面", action: onPrimaryAction)
                Button("以独立窗口启动应用…", action: onLaunchRemoteApp)
            case .desktop:
                Button("显示桌面窗口", action: onPreviewTap)
                Button("切换到独立应用窗口…", action: onLaunchRemoteApp)
                Button("断开连接（保持远端会话）", action: onDisconnect)
            case .remoteApp:
                Button("显示运行中的应用窗口", action: onPreviewTap)
                Button("启动更多 Windows 应用…", action: onLaunchRemoteApp)
                Button("切换到完整桌面", action: onPrimaryAction)
                Button("断开 RemoteApp 会话", action: onDisconnect)
            }
            Divider()
            Button("编辑设置") {
                onEdit()
            }
            Divider()
            Button("删除连接", role: .destructive) {
                onDelete()
            }
        }
    }

    private var previewStage: some View {
        let bezelRadius: CGFloat = isHero ? 10 : 8
        let bezelHeight: CGFloat = isHero ? 252 : 162

        return ZStack {
            Color(white: 0.08)

            if let thumbnail = cachedThumbnail {
                GeometryReader { proxy in
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                }
            } else {
                desktopPlaceholder
            }

            // Soft top gradient so status pill and menu stay legible over bright Windows wallpapers
            VStack(spacing: 0) {
                LinearGradient(
                    colors: [Color.black.opacity(0.42), Color.clear],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 54)
                Spacer(minLength: 0)
            }
            .allowsHitTesting(false)

            Color.black.opacity(isStageHovered ? 0.22 : 0.04)
                .allowsHitTesting(false)

            // Centered launch/focus trigger
            Button(action: onPreviewTap) {
                ZStack {
                    Circle()
                        .fill(.ultraThinMaterial)
                        .frame(width: isHero ? 52 : 44, height: isHero ? 52 : 44)
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.24), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.30), radius: 10, y: 4)

                    Image(systemName: previewCenterSymbol)
                        .font(.system(size: isActiveWindow ? 17 : 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .offset(x: isActiveWindow ? 0 : 1.5)
                }
                .scaleEffect(isStageHovered ? 1.05 : 1.0)
                .opacity(isStageHovered || cachedThumbnail == nil ? 1.0 : 0.0)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isActiveWindow ? "切换到远程窗口" : "连接")

            // Top overlay bar: Status pill + Menu
            VStack {
                HStack {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusColor)
                            .frame(width: 7, height: 7)
                        Text(statusText)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.56), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                    )

                    Spacer()

                    Menu {
                        switch activeMode {
                        case .none:
                            Button("连接完整桌面", action: onPrimaryAction)
                            Button("以独立窗口启动应用…", action: onLaunchRemoteApp)
                        case .desktop:
                            Button("显示桌面窗口", action: onPreviewTap)
                            Button("切换到独立应用窗口…", action: onLaunchRemoteApp)
                            Button("断开连接", action: onDisconnect)
                        case .remoteApp:
                            Button("显示运行中的应用窗口", action: onPreviewTap)
                            Button("启动更多 Windows 应用…", action: onLaunchRemoteApp)
                            Button("切换到完整桌面", action: onPrimaryAction)
                            Button("断开 RemoteApp 会话", action: onDisconnect)
                        }
                        Divider()
                        Button("编辑连接") {
                            onEdit()
                        }
                        Button("删除连接", role: .destructive) {
                            onDelete()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 26, height: 24)
                            .background(Color.black.opacity(0.54), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                            )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("更多操作")
                }
                Spacer()
            }
            .padding(10)
        }
        .frame(height: bezelHeight)
        .frame(maxWidth: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: bezelRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: bezelRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
        )
        .contentShape(RoundedRectangle(cornerRadius: bezelRadius, style: .continuous))
        .onTapGesture {
            onPreviewTap()
        }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.16)) {
                isStageHovered = hovering
            }
        }
    }

    private var desktopPlaceholder: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(
                colors: [
                    Color(red: 0.11, green: 0.15, blue: 0.22),
                    Color(red: 0.08, green: 0.11, blue: 0.17)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Subtle architectural screen silhouette (minimalist taskbar hint)
            Rectangle()
                .fill(Color.white.opacity(0.06))
                .frame(height: 18)
                .overlay(
                    HStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.white.opacity(0.18))
                            .frame(width: 10, height: 10)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.white.opacity(0.12))
                            .frame(width: 10, height: 10)
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.white.opacity(0.12))
                            .frame(width: 10, height: 10)
                    }
                )
        }
    }

    private var capabilitySummary: String {
        var parts: [String] = []
        if profile.retinaEnabled { parts.append("Retina") }
        parts.append(profile.clipboardEnabled ? "剪贴板" : "剪贴板关")
        if profile.audioEnabled { parts.append("声音") }
        if let shareName = profile.sharedFolderDisplayName {
            parts.append("共享:\(shareName)")
        }
        if profile.savePassword { parts.append("钥匙串") }
        return parts.joined(separator: " · ")
    }

    private var infoFooter: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.displayName)
                    .font(isHero ? .title3.weight(.semibold) : .headline)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text("\(profile.username)@\(profile.hostDisplay)")
                        .monospacedDigit()
                        .lineLimit(1)

                    if isHero {
                        Text("·")
                            .foregroundStyle(.quaternary)
                        Text(capabilitySummary)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                Button(action: onPrimaryAction) {
                    Text(primaryButtonTitle)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, isHero ? 8 : 4)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(isHero ? .large : .regular)
                .help(primaryButtonHelp)

                if isActiveWindow {
                    Button(action: onDisconnect) {
                        Text("断开")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(isHero ? .large : .regular)
                    .help(activeMode == .remoteApp ? "关闭所有独立应用窗口并断开 RemoteApp 会话" : "断开桌面连接（保持远端会话）")
                }

                Button(action: onLaunchRemoteApp) {
                    Image(systemName: "macwindow.on.rectangle")
                }
                .buttonStyle(.bordered)
                .controlSize(isHero ? .large : .regular)
                .help(remoteAppButtonHelp)
                .accessibilityLabel("启动 Windows 独立应用")

                Button(action: onEdit) {
                    Image(systemName: "slider.horizontal.3")
                }
                .buttonStyle(.bordered)
                .controlSize(isHero ? .large : .regular)
                .help("编辑连接设置")
                .accessibilityLabel("编辑连接设置")
            }
            .layoutPriority(1)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, isHero ? 16 : 14)
        .padding(.vertical, isHero ? 14 : 12)
    }
}

private struct ControlCenterWindowAccessor: NSViewRepresentable {
    let windowManager: SessionWindowManager

    func makeNSView(context: Context) -> ControlCenterWindowObserverView {
        ControlCenterWindowObserverView(windowManager: windowManager)
    }

    func updateNSView(_ nsView: ControlCenterWindowObserverView, context: Context) {
        nsView.windowManager = windowManager
        nsView.registerCurrentWindowIfNeeded()
    }
}

private final class ControlCenterWindowObserverView: NSView {
    var windowManager: SessionWindowManager
    private weak var lastRegisteredWindow: NSWindow?

    init(windowManager: SessionWindowManager) {
        self.windowManager = windowManager
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registerCurrentWindowIfNeeded()
    }

    func registerCurrentWindowIfNeeded() {
        guard let window, window !== lastRegisteredWindow else { return }
        lastRegisteredWindow = window
        windowManager.registerControlCenterWindow(window)
    }
}
