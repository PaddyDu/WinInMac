import AppKit
import CryptoKit
import Foundation

public struct DockAppSnapshot {
    public let profileID: UUID
    public let app: RemoteAppDefinition
    public let windows: [(id: UInt32, title: String)]
    public let icon: CGImage?
    public let iconRevision: Int

    public init(
        profileID: UUID,
        app: RemoteAppDefinition,
        windows: [(id: UInt32, title: String)],
        icon: CGImage?,
        iconRevision: Int
    ) {
        self.profileID = profileID
        self.app = app
        self.windows = windows
        self.icon = icon
        self.iconRevision = iconRevision
    }
}

private struct DockWindowPayloadItem: Codable {
    let id: UInt32
    let title: String
}

private struct ProxyKey: Hashable {
    let profileID: UUID
    let appKey: String
}

@MainActor
public final class DockProxyManager {
    public static let shared = DockProxyManager()
    nonisolated public static let proxyBundleIdentifierPrefix = "io.github.wininmac.dockapp."
    nonisolated public static let terminateAllNotificationName = Notification.Name("io.github.wininmac.host.terminateAll")
    nonisolated private static let iconThemeVersion = "2"

    private struct ManagedProxy {
        let bundleID: String
        let bundleURL: URL
        var runningApp: NSRunningApplication?
        var lastIconRevision: Int = -1
        var lastIconPath: String = ""
        var lastWindowsSignature: String = ""
        var pendingIcon: (image: CGImage, revision: Int)?
        var coldLaunchGraceUntil: Date?
    }

    private var managedProxies: [ProxyKey: ManagedProxy] = [:]
    private var launchingTokens: [ProxyKey: UInt64] = [:]
    private var nextLaunchToken: UInt64 = 1
    private var pendingTerminations: [ProxyKey: DispatchWorkItem] = [:]
    private var teardownGeneration: UInt64 = 0
    private var profileTeardownGenerations: [UUID: UInt64] = [:]
    private var terminatingPIDs: Set<pid_t> = []
    private var reservedBundleURLs: [String: String] = [:]
    private let bundleWriteQueue = DispatchQueue(label: "io.github.wininmac.dockproxy.io", qos: .utility)

    private init() {}

    public func isProxyTerminating(pid: pid_t) -> Bool {
        terminatingPIDs.contains(pid)
    }

    internal func markProxyTerminating(pid: pid_t) {
        guard pid > 0 else { return }
        terminatingPIDs.insert(pid)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) { [weak self] in
            Task { @MainActor [weak self] in
                self?.terminatingPIDs.remove(pid)
            }
        }
    }

    nonisolated public static var appsDirectoryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
            .appendingPathComponent("WinInMac Apps", isDirectory: true)
    }

    nonisolated public static func bundleIdentifier(profileID: UUID, appKey: String) -> String {
        let raw = "\(profileID.uuidString.lowercased())::\(appKey.lowercased())"
        let digest = SHA256.hash(data: Data(raw.utf8))
        let hex = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        return "\(proxyBundleIdentifierPrefix)\(hex)"
    }

    nonisolated public static func sanitizeFileNameComponent(_ value: String, fallback: String = "WindowsApp") -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = trimmed.components(separatedBy: invalid).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return cleaned.isEmpty ? fallback : cleaned
    }

    public static func findProxyExecutableURL() -> URL? {
        let fm = FileManager.default
        let inHelpers = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
            .appendingPathComponent("WinInMacAppProxy")
        if fm.isExecutableFile(atPath: inHelpers.path) {
            return inHelpers
        }

        let sibling = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("WinInMacAppProxy")
        if fm.isExecutableFile(atPath: sibling.path) {
            return sibling
        }
        return nil
    }

    public func syncRunningApps(for profile: ConnectionProfile, apps: [DockAppSnapshot]) {
        guard Self.findProxyExecutableURL() != nil else { return }

        var activeKeys: Set<ProxyKey> = []
        for snapshot in apps where !snapshot.windows.isEmpty {
            let appKey = snapshot.app.stableAppKey
            let key = ProxyKey(profileID: profile.id, appKey: appKey)
            activeKeys.insert(key)

            if let pending = pendingTerminations.removeValue(forKey: key) {
                pending.cancel()
            }

            syncSingleApp(profile: profile, snapshot: snapshot, key: key)
        }

        // Schedule delayed teardown for tracked proxies that currently have 0 visible windows,
        // respecting any active cold-launch grace deadline so slower apps finish starting.
        let profileKeys = managedProxies.keys.filter { $0.profileID == profile.id && !activeKeys.contains($0) }
        for key in profileKeys where pendingTerminations[key] == nil {
            let remainingGrace = managedProxies[key]?.coldLaunchGraceUntil?.timeIntervalSinceNow ?? 0
            let delay = max(1.5, remainingGrace + 0.5)
            let item = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.pendingTerminations.removeValue(forKey: key)
                    if var state = self.managedProxies[key] {
                        state.coldLaunchGraceUntil = nil
                        self.managedProxies[key] = state
                    }
                    self.terminateProxy(for: key)
                }
            }
            pendingTerminations[key] = item
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }

    public func attachColdLaunchedProxy(profile: ConnectionProfile, app: RemoteAppDefinition, pid: pid_t?) {
        let appKey = app.stableAppKey
        let key = ProxyKey(profileID: profile.id, appKey: appKey)
        let bundleID = Self.bundleIdentifier(profileID: profile.id, appKey: appKey)
        let bundleURL = resolveBundleURL(profile: profile, app: app, bundleID: bundleID)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
            ?? pid.flatMap { pidVal -> NSRunningApplication? in
                guard let app = NSRunningApplication(processIdentifier: pidVal),
                      app.bundleIdentifier?.hasPrefix(Self.proxyBundleIdentifierPrefix) == true else {
                    return nil
                }
                return app
            }
        var state = managedProxies[key] ?? ManagedProxy(bundleID: bundleID, bundleURL: bundleURL)
        state.runningApp = running
        let newDeadline = Date().addingTimeInterval(15.0)
        if let existing = state.coldLaunchGraceUntil {
            state.coldLaunchGraceUntil = max(existing, newDeadline)
        } else {
            state.coldLaunchGraceUntil = newDeadline
        }
        if let pending = pendingTerminations.removeValue(forKey: key) {
            pending.cancel()
        }
        managedProxies[key] = state
        postHostEvent(action: "attachHost", profileID: profile.id, appKey: appKey, iconPath: state.lastIconPath)
    }

    public func replayStateForReadyProxy(profileID: UUID, appKey: String) {
        let key = ProxyKey(profileID: profileID, appKey: appKey)
        guard let state = managedProxies[key] else { return }
        postHostEvent(action: "attachHost", profileID: profileID, appKey: appKey, iconPath: state.lastIconPath)
        if !state.lastWindowsSignature.isEmpty {
            postHostEvent(
                action: "stateUpdated",
                profileID: profileID,
                appKey: appKey,
                windowsJson: state.lastWindowsSignature
            )
        }
    }

    public func terminateWaitingColdLaunchProxy(profileID: UUID, appKey: String, pid: pid_t?) {
        let key = ProxyKey(profileID: profileID, appKey: appKey)
        managedProxies.removeValue(forKey: key)
        postHostEvent(action: "terminate", profileID: profileID, appKey: appKey)
        if let pid, pid > 0,
           let running = NSRunningApplication(processIdentifier: pid),
           !running.isTerminated,
           running.bundleIdentifier?.hasPrefix(Self.proxyBundleIdentifierPrefix) == true {
            terminateRunningProxyApp(running, profileID: profileID, appKey: appKey, immediately: true)
        }
    }

    public func terminateDuplicateWaitingProxy(profileID: UUID, appKey: String, pid: pid_t) {
        guard pid > 0 else { return }
        postHostEvent(action: "terminate", profileID: profileID, appKey: appKey, targetPID: pid)
        if let running = NSRunningApplication(processIdentifier: pid),
           !running.isTerminated,
           running.bundleIdentifier?.hasPrefix(Self.proxyBundleIdentifierPrefix) == true {
            terminateRunningProxyApp(
                running,
                profileID: profileID,
                appKey: appKey,
                immediately: true,
                targetPID: pid
            )
        }
    }

    public func terminateAllProxies(for profileID: UUID) {
        profileTeardownGenerations[profileID, default: 0] &+= 1

        let keysToCancel = pendingTerminations.keys.filter { $0.profileID == profileID }
        for key in keysToCancel {
            pendingTerminations.removeValue(forKey: key)?.cancel()
        }

        let launchKeysToRemove = launchingTokens.keys.filter { $0.profileID == profileID }
        for key in launchKeysToRemove {
            launchingTokens.removeValue(forKey: key)
        }

        let keysToStop = managedProxies.keys.filter { $0.profileID == profileID }
        for key in keysToStop {
            terminateProxy(for: key, immediately: false)
        }

        postTerminateAllEvent(profileID: profileID)

        for entry in runningProxyApps(matchingProfileID: profileID) {
            terminateRunningProxyApp(
                entry.app,
                profileID: entry.profileID ?? profileID,
                appKey: entry.appKey,
                immediately: false
            )
        }
    }

    public func terminateAllProxies(immediately: Bool) {
        teardownGeneration &+= 1

        for (_, item) in pendingTerminations {
            item.cancel()
        }
        pendingTerminations.removeAll()

        let allKeys = Array(managedProxies.keys)
        for key in allKeys {
            terminateProxy(for: key, immediately: immediately)
        }
        launchingTokens.removeAll()

        postTerminateAllEvent(profileID: nil)

        for entry in runningProxyApps(matchingProfileID: nil) {
            terminateRunningProxyApp(
                entry.app,
                profileID: entry.profileID,
                appKey: entry.appKey,
                immediately: immediately
            )
        }
    }

    public func terminateAllProxiesImmediately() {
        teardownGeneration &+= 1

        for (_, item) in pendingTerminations {
            item.cancel()
        }
        pendingTerminations.removeAll()

        postTerminateAllEvent(profileID: nil)

        for (key, proxy) in managedProxies {
            postHostEvent(action: "terminate", profileID: key.profileID, appKey: key.appKey)
            if let running = proxy.runningApp, !running.isTerminated {
                terminateRunningProxyApp(
                    running,
                    profileID: key.profileID,
                    appKey: key.appKey,
                    immediately: true,
                    synchronousOnly: true
                )
            }
            for running in NSRunningApplication.runningApplications(withBundleIdentifier: proxy.bundleID) where !running.isTerminated {
                terminateRunningProxyApp(
                    running,
                    profileID: key.profileID,
                    appKey: key.appKey,
                    immediately: true,
                    synchronousOnly: true
                )
            }
        }
        for entry in runningProxyApps(matchingProfileID: nil) {
            terminateRunningProxyApp(
                entry.app,
                profileID: entry.profileID,
                appKey: entry.appKey,
                immediately: true,
                synchronousOnly: true
            )
        }
        managedProxies.removeAll()
        launchingTokens.removeAll()
    }

    public func terminateOrphanedProxy(profileID: UUID, appKey: String, pid: pid_t?) {
        postHostEvent(action: "terminate", profileID: profileID, appKey: appKey)
        if let pid, pid > 0,
           let running = NSRunningApplication(processIdentifier: pid),
           !running.isTerminated,
           running.bundleIdentifier?.hasPrefix(Self.proxyBundleIdentifierPrefix) == true {
            markProxyTerminating(pid: pid)
            terminateRunningProxyApp(running, profileID: profileID, appKey: appKey, immediately: true)
        }
    }

    public func refreshExistingProxyBundlesIfNeeded() {
        let hostAppPath = Bundle.main.bundlePath
        var preRenderedSymbols: [String: CGImage] = [:]
        let commonSymbols = Set(["macwindow"] + RemoteAppCommandResolver.builtInCommands.map(\.symbolName))
        for symbolName in commonSymbols {
            if let cg = DockIconComposer.preRenderFallbackSymbol(named: symbolName) {
                preRenderedSymbols[symbolName] = cg
            }
        }
        bundleWriteQueue.async {
            let fm = FileManager.default
            let dir = Self.appsDirectoryURL
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                return
            }

            for bundleURL in items where bundleURL.pathExtension == "app" {
                let plistURL = bundleURL.appendingPathComponent("Contents/Info.plist")
                guard let plistData = try? Data(contentsOf: plistURL),
                      let plistObj = try? PropertyListSerialization.propertyList(from: plistData, format: nil),
                      var plist = plistObj as? [String: Any] else {
                    continue
                }
                let needsIconRefresh = (plist["WIMIconThemeVersion"] as? String) != Self.iconThemeVersion
                let rawProgram = (plist["WIMAppProgram"] as? String) ?? ""
                let needsAUMIDMigration = RemoteAppDefinition.isPackagedAUMID(rawProgram)
                let needsHostPathUpdate = !hostAppPath.isEmpty && (plist["WIMHostAppPath"] as? String) != hostAppPath
                if !needsIconRefresh && !needsAUMIDMigration && !needsHostPathUpdate {
                    continue
                }

                if needsAUMIDMigration {
                    let trimmedAUMID = rawProgram.trimmingCharacters(in: .whitespacesAndNewlines)
                    plist["WIMAppProgram"] = #"C:\Windows\explorer.exe"#
                    plist["WIMAppArguments"] = "shell:AppsFolder\\\(trimmedAUMID)"
                }

                if needsIconRefresh {
                    let appKey = (plist["WIMAppKey"] as? String) ?? ""
                    let symbol = (plist["WIMSymbolName"] as? String) ?? "macwindow"
                    let resourcesURL = bundleURL.appendingPathComponent("Contents/Resources", isDirectory: true)
                    let pngURL = resourcesURL.appendingPathComponent("AppIcon.png")
                    let icnsURL = resourcesURL.appendingPathComponent("AppIcon.icns")

                    if let composed = DockIconComposer.composeAppIconCGImage(
                        windowsIcon: nil,
                        appKey: appKey,
                        fallbackSymbolName: symbol,
                        preRenderedFallbackSymbol: preRenderedSymbols[symbol] ?? preRenderedSymbols["macwindow"],
                        size: 512
                    ) {
                        if let pngData = DockIconComposer.encodePNG(from: composed) {
                            try? pngData.write(to: pngURL, options: .atomic)
                        }
                        if let icnsData = DockIconComposer.encodeICNS(from: composed) {
                            try? icnsData.write(to: icnsURL, options: .atomic)
                        }
                    }

                    plist["WIMIconThemeVersion"] = Self.iconThemeVersion
                }
                if !hostAppPath.isEmpty {
                    plist["WIMHostAppPath"] = hostAppPath
                }
                if let updatedData = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                    try? updatedData.write(to: plistURL, options: .atomic)
                }

                _ = Self.runCodesign(at: bundleURL)
                try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: bundleURL.path)

                DispatchQueue.main.async {
                    NSWorkspace.shared.noteFileSystemChanged(bundleURL.path)
                }
            }
        }
    }

    private func syncSingleApp(profile: ConnectionProfile, snapshot: DockAppSnapshot, key: ProxyKey) {
        let appKey = snapshot.app.stableAppKey
        let bundleID = Self.bundleIdentifier(profileID: profile.id, appKey: appKey)
        let bundleURL = resolveBundleURL(profile: profile, app: snapshot.app, bundleID: bundleID)

        var state = managedProxies[key] ?? ManagedProxy(bundleID: bundleID, bundleURL: bundleURL)
        state.coldLaunchGraceUntil = nil
        let needsIconUpdate = state.lastIconRevision != snapshot.iconRevision
        let existingRunning = state.runningApp?.isTerminated == false
            ? state.runningApp
            : NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first

        let windowsPayload = snapshot.windows.map {
            DockWindowPayloadItem(id: $0.id, title: $0.title)
        }
        let windowsJson = (try? String(data: JSONEncoder().encode(windowsPayload), encoding: .utf8)) ?? "[]"

        if let existingRunning {
            let wasUnattached = (state.runningApp == nil)
            state.runningApp = existingRunning
            if state.lastIconPath.isEmpty {
                state.lastIconPath = bundleURL.appendingPathComponent("Contents/Resources/AppIcon.png").path
            }
            if wasUnattached {
                postHostEvent(
                    action: "attachHost",
                    profileID: profile.id,
                    appKey: appKey,
                    iconPath: state.lastIconPath
                )
            }
            if state.lastWindowsSignature != windowsJson {
                state.lastWindowsSignature = windowsJson
                postHostEvent(
                    action: "stateUpdated",
                    profileID: profile.id,
                    appKey: appKey,
                    windowsJson: windowsJson
                )
            }
            if needsIconUpdate, let cgIcon = snapshot.icon {
                let targetRev = snapshot.iconRevision
                let iconPNGURL = bundleURL.appendingPathComponent("Contents/Resources/AppIcon.png")
                state.lastIconRevision = targetRev
                state.lastIconPath = iconPNGURL.path
                state.pendingIcon = nil
                managedProxies[key] = state

                let symbol = snapshot.app.symbolName
                let preRenderedSymbol = DockIconComposer.preRenderFallbackSymbol(named: symbol)
                let hostPath = Bundle.main.bundlePath
                let capturedApp = snapshot.app
                bundleWriteQueue.async { [weak self] in
                    let wrote = Self.writeBundle(
                        at: bundleURL,
                        bundleID: bundleID,
                        profile: profile,
                        app: capturedApp,
                        hostAppPath: hostPath,
                        windowsIcon: cgIcon,
                        fallbackSymbol: symbol,
                        preRenderedFallbackSymbol: preRenderedSymbol,
                        forceRewriteExecutableAndPlist: false
                    )
                    if wrote {
                        DispatchQueue.main.async { [weak self] in
                            self?.postHostEvent(
                                action: "iconUpdated",
                                profileID: profile.id,
                                appKey: appKey,
                                iconPath: iconPNGURL.path
                            )
                        }
                    }
                }
            } else {
                managedProxies[key] = state
            }
            return
        }

        if launchingTokens[key] != nil {
            state.lastWindowsSignature = windowsJson
            if let cgIcon = snapshot.icon, snapshot.iconRevision > state.lastIconRevision {
                if state.pendingIcon == nil || snapshot.iconRevision > state.pendingIcon!.revision {
                    state.pendingIcon = (image: cgIcon, revision: snapshot.iconRevision)
                }
            }
            managedProxies[key] = state
            return
        }

        state.lastWindowsSignature = windowsJson
        state.lastIconRevision = snapshot.iconRevision
        state.lastIconPath = bundleURL.appendingPathComponent("Contents/Resources/AppIcon.png").path
        state.pendingIcon = nil
        managedProxies[key] = state

        let token = nextLaunchToken
        nextLaunchToken &+= 1
        launchingTokens[key] = token

        let capturedIcon = snapshot.icon
        let capturedApp = snapshot.app
        let preRenderedSymbol = DockIconComposer.preRenderFallbackSymbol(named: capturedApp.symbolName)
        let hostPath = Bundle.main.bundlePath
        let hostPID = getpid()
        let expectedGlobalGen = self.teardownGeneration
        let expectedProfileGen = self.profileTeardownGenerations[profile.id] ?? 0

        bundleWriteQueue.async { [weak self] in
            let ready = Self.writeBundle(
                at: bundleURL,
                bundleID: bundleID,
                profile: profile,
                app: capturedApp,
                hostAppPath: hostPath,
                windowsIcon: capturedIcon,
                fallbackSymbol: capturedApp.symbolName,
                preRenderedFallbackSymbol: preRenderedSymbol,
                forceRewriteExecutableAndPlist: true
            )

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard ready else {
                    if self.launchingTokens[key] == token {
                        self.launchingTokens.removeValue(forKey: key)
                    }
                    return
                }
                guard self.launchingTokens[key] == token,
                      self.teardownGeneration == expectedGlobalGen,
                      (self.profileTeardownGenerations[profile.id] ?? 0) == expectedProfileGen,
                      self.managedProxies[key] != nil,
                      self.pendingTerminations[key] == nil else {
                    if self.launchingTokens[key] == token {
                        self.launchingTokens.removeValue(forKey: key)
                    }
                    return
                }

                let config = NSWorkspace.OpenConfiguration()
                config.activates = false
                config.hides = false
                config.addsToRecentItems = false
                config.arguments = ["--hosted-by-pid", "\(hostPID)"]

                NSWorkspace.shared.openApplication(at: bundleURL, configuration: config) { [weak self] app, error in
                    DispatchQueue.main.async {
                        guard let self else { return }
                        if self.launchingTokens[key] == token {
                            self.launchingTokens.removeValue(forKey: key)
                        }
                        if let error {
                            AppLogger.rdp.error("Failed to open Dock proxy \(bundleURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
                            return
                        }
                        guard self.teardownGeneration == expectedGlobalGen,
                              (self.profileTeardownGenerations[profile.id] ?? 0) == expectedProfileGen,
                              var latest = self.managedProxies[key] else {
                            if let app {
                                self.terminateRunningProxyApp(
                                    app,
                                    profileID: profile.id,
                                    appKey: appKey,
                                    immediately: true
                                )
                            }
                            return
                        }
                        latest.runningApp = app
                        let pending = latest.pendingIcon
                        latest.pendingIcon = nil
                        if let pending, pending.revision > latest.lastIconRevision {
                            latest.lastIconRevision = pending.revision
                        }
                        self.managedProxies[key] = latest
                        self.postHostEvent(
                            action: "attachHost",
                            profileID: profile.id,
                            appKey: appKey,
                            iconPath: latest.lastIconPath
                        )
                        self.postHostEvent(
                            action: "stateUpdated",
                            profileID: profile.id,
                            appKey: appKey,
                            windowsJson: latest.lastWindowsSignature
                        )
                        if let pending, pending.revision > snapshot.iconRevision {
                            let iconPNGPath = latest.lastIconPath
                            let preRenderedPending = DockIconComposer.preRenderFallbackSymbol(named: capturedApp.symbolName)
                            self.bundleWriteQueue.async { [weak self] in
                                let wrote = Self.writeBundle(
                                    at: bundleURL,
                                    bundleID: bundleID,
                                    profile: profile,
                                    app: capturedApp,
                                    hostAppPath: hostPath,
                                    windowsIcon: pending.image,
                                    fallbackSymbol: capturedApp.symbolName,
                                    preRenderedFallbackSymbol: preRenderedPending,
                                    forceRewriteExecutableAndPlist: false
                                )
                                if wrote {
                                    DispatchQueue.main.async { [weak self] in
                                        self?.postHostEvent(
                                            action: "iconUpdated",
                                            profileID: profile.id,
                                            appKey: appKey,
                                            iconPath: iconPNGPath
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func terminateProxy(for key: ProxyKey, immediately: Bool = false) {
        guard let proxy = managedProxies.removeValue(forKey: key) else { return }
        postHostEvent(action: "terminate", profileID: key.profileID, appKey: key.appKey)

        var seenPIDs = Set<pid_t>()
        var candidates: [NSRunningApplication] = []
        if let running = proxy.runningApp, !running.isTerminated {
            seenPIDs.insert(running.processIdentifier)
            candidates.append(running)
        }
        for running in NSRunningApplication.runningApplications(withBundleIdentifier: proxy.bundleID) where !running.isTerminated {
            if seenPIDs.insert(running.processIdentifier).inserted {
                candidates.append(running)
            }
        }
        for targetApp in candidates {
            terminateRunningProxyApp(
                targetApp,
                profileID: key.profileID,
                appKey: key.appKey,
                immediately: immediately
            )
        }
    }

    private func runningProxyApps(
        matchingProfileID profileID: UUID?
    ) -> [(app: NSRunningApplication, profileID: UUID?, appKey: String?)] {
        var results: [(app: NSRunningApplication, profileID: UUID?, appKey: String?)] = []
        for app in NSWorkspace.shared.runningApplications {
            guard !app.isTerminated,
                  let bundleID = app.bundleIdentifier,
                  bundleID.hasPrefix(Self.proxyBundleIdentifierPrefix) else {
                continue
            }
            var appProfileID: UUID?
            var appKey: String?
            if let plistURL = app.bundleURL?.appendingPathComponent("Contents/Info.plist"),
               let dict = NSDictionary(contentsOf: plistURL) as? [String: Any] {
                if let rawProfileID = dict["WIMProfileID"] as? String {
                    appProfileID = UUID(uuidString: rawProfileID)
                }
                appKey = dict["WIMAppKey"] as? String
            }
            if let profileID {
                guard appProfileID == profileID else { continue }
            }
            results.append((app: app, profileID: appProfileID, appKey: appKey))
        }
        return results
    }

    private func terminateRunningProxyApp(
        _ app: NSRunningApplication,
        profileID: UUID?,
        appKey: String?,
        immediately: Bool,
        synchronousOnly: Bool = false,
        targetPID: pid_t? = nil
    ) {
        guard !app.isTerminated else { return }
        markProxyTerminating(pid: app.processIdentifier)
        if let profileID, let appKey, !appKey.isEmpty {
            postHostEvent(action: "terminate", profileID: profileID, appKey: appKey, targetPID: targetPID)
        }
        if synchronousOnly {
            app.terminate()
            return
        }
        if immediately {
            app.terminate()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                if !app.isTerminated {
                    app.forceTerminate()
                }
            }
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                if !app.isTerminated {
                    app.terminate()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
                if !app.isTerminated {
                    app.forceTerminate()
                }
            }
        }
    }

    private func postTerminateAllEvent(profileID: UUID? = nil) {
        var userInfo: [AnyHashable: Any] = [
            "hostPID": String(getpid())
        ]
        if let profileID {
            userInfo["profileID"] = profileID.uuidString
        }
        DistributedNotificationCenter.default().postNotificationName(
            Self.terminateAllNotificationName,
            object: nil,
            userInfo: userInfo,
            deliverImmediately: true
        )
    }

    private func postHostEvent(
        action: String,
        profileID: UUID,
        appKey: String,
        iconPath: String? = nil,
        windowsJson: String? = nil,
        targetPID: pid_t? = nil
    ) {
        var userInfo: [AnyHashable: Any] = [
            "action": action,
            "hostPID": String(getpid())
        ]
        if let targetPID, targetPID > 0 {
            userInfo["targetPID"] = Int(targetPID)
        }
        if let iconPath, !iconPath.isEmpty {
            userInfo["iconPath"] = iconPath
        }
        if let windowsJson {
            userInfo["windowsJson"] = windowsJson
        }
        let name = Notification.Name("io.github.wininmac.host.event.\(profileID.uuidString).\(appKey)")
        DistributedNotificationCenter.default().postNotificationName(
            name,
            object: nil,
            userInfo: userInfo,
            deliverImmediately: true
        )
    }

    private func resolveBundleURL(
        profile: ConnectionProfile,
        app: RemoteAppDefinition,
        bundleID: String
    ) -> URL {
        let dir = Self.appsDirectoryURL
        let baseName = Self.sanitizeFileNameComponent(app.name, fallback: Self.sanitizeFileNameComponent(app.stableAppKey))
        let primaryURL = dir.appendingPathComponent("\(baseName).app", isDirectory: true)
        if !isBundleURLConflicting(primaryURL, expectedBundleID: bundleID) {
            reservedBundleURLs[primaryURL.path] = bundleID
            return primaryURL
        }
        let profileSuffix = Self.sanitizeFileNameComponent(profile.displayName, fallback: String(profile.id.uuidString.prefix(6)))
        let secondaryURL = dir.appendingPathComponent("\(baseName) - \(profileSuffix).app", isDirectory: true)
        if !isBundleURLConflicting(secondaryURL, expectedBundleID: bundleID) {
            reservedBundleURLs[secondaryURL.path] = bundleID
            return secondaryURL
        }
        let shortID = bundleID.replacingOccurrences(of: Self.proxyBundleIdentifierPrefix, with: "")
        let uniqueURL = dir.appendingPathComponent("\(baseName) - \(profileSuffix) (\(shortID)).app", isDirectory: true)
        reservedBundleURLs[uniqueURL.path] = bundleID
        return uniqueURL
    }

    private func isBundleURLConflicting(_ url: URL, expectedBundleID: String) -> Bool {
        if let reserved = reservedBundleURLs[url.path], reserved != expectedBundleID {
            return true
        }
        let plist = url.appendingPathComponent("Contents/Info.plist")
        if let dict = NSDictionary(contentsOf: plist) as? [String: Any],
           let existingID = dict["CFBundleIdentifier"] as? String,
           existingID != expectedBundleID {
            return true
        }
        return false
    }

    nonisolated private static func runCodesign(at bundleURL: URL) -> Bool {
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", bundleURL.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        do {
            try sign.run()
            sign.waitUntilExit()
            return sign.terminationStatus == 0
        } catch {
            AppLogger.rdp.error("Failed to invoke codesign for \(bundleURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    nonisolated private static func writeBundle(
        at bundleURL: URL,
        bundleID: String,
        profile: ConnectionProfile,
        app: RemoteAppDefinition,
        hostAppPath: String,
        windowsIcon: CGImage?,
        fallbackSymbol: String,
        preRenderedFallbackSymbol: CGImage?,
        forceRewriteExecutableAndPlist: Bool
    ) -> Bool {
        let fm = FileManager.default
        let contentsURL = bundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        let resourcesURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)
        let execDestURL = macOSURL.appendingPathComponent("WinInMacAppProxy")
        let plistURL = contentsURL.appendingPathComponent("Info.plist")
        let icnsURL = resourcesURL.appendingPathComponent("AppIcon.icns")
        let pngURL = resourcesURL.appendingPathComponent("AppIcon.png")

        do {
            try fm.createDirectory(at: macOSURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: resourcesURL, withIntermediateDirectories: true)
        } catch {
            return false
        }

        var didModifyBundle = false

        if forceRewriteExecutableAndPlist || !fm.isExecutableFile(atPath: execDestURL.path) {
            let inHelpers = URL(fileURLWithPath: hostAppPath)
                .appendingPathComponent("Contents/Helpers/WinInMacAppProxy")
            let sibling = URL(fileURLWithPath: hostAppPath)
                .deletingLastPathComponent()
                .appendingPathComponent("WinInMacAppProxy")
            let execSrc = fm.isExecutableFile(atPath: inHelpers.path)
                ? inHelpers
                : (fm.isExecutableFile(atPath: sibling.path) ? sibling : nil)
            guard let execSrc else { return false }

            let srcData = try? Data(contentsOf: execSrc)
            let dstData = try? Data(contentsOf: execDestURL)
            if srcData != dstData {
                do {
                    if fm.fileExists(atPath: execDestURL.path) {
                        try fm.removeItem(at: execDestURL)
                    }
                    try fm.copyItem(at: execSrc, to: execDestURL)
                    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execDestURL.path)
                    didModifyBundle = true
                } catch {
                    return false
                }
            }
        }

        if let composed = DockIconComposer.composeAppIconCGImage(
            windowsIcon: windowsIcon,
            appKey: app.stableAppKey,
            fallbackSymbolName: fallbackSymbol,
            preRenderedFallbackSymbol: preRenderedFallbackSymbol,
            size: 512
        ) {
            if let pngData = DockIconComposer.encodePNG(from: composed) {
                if (try? Data(contentsOf: pngURL)) != pngData {
                    try? pngData.write(to: pngURL, options: .atomic)
                    didModifyBundle = true
                }
            }
            if let icnsData = DockIconComposer.encodeICNS(from: composed) {
                if (try? Data(contentsOf: icnsURL)) != icnsData {
                    try? icnsData.write(to: icnsURL, options: .atomic)
                    didModifyBundle = true
                }
            }
        }

        if forceRewriteExecutableAndPlist || !fm.fileExists(atPath: plistURL.path) {
            let plist: [String: Any] = [
                "CFBundleDevelopmentRegion": "zh_CN",
                "CFBundleDisplayName": app.name,
                "CFBundleExecutable": "WinInMacAppProxy",
                "CFBundleIconFile": "AppIcon",
                "CFBundleIdentifier": bundleID,
                "CFBundleInfoDictionaryVersion": "6.0",
                "CFBundleName": app.name,
                "CFBundlePackageType": "APPL",
                "CFBundleShortVersionString": "1.0",
                "CFBundleVersion": "1",
                "LSMinimumSystemVersion": "14.0",
                "LSUIElement": false,
                "NSHighResolutionCapable": true,
                "WIMProfileID": profile.id.uuidString,
                "WIMAppKey": app.stableAppKey,
                "WIMAppName": app.name,
                "WIMAppProgram": app.program,
                "WIMAppArguments": app.arguments,
                "WIMAppWorkingDir": app.workingDirectory,
                "WIMSymbolName": app.symbolName,
                "WIMHostAppPath": hostAppPath,
                "WIMIconThemeVersion": Self.iconThemeVersion
            ]
            if let nextData = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
                if (try? Data(contentsOf: plistURL)) != nextData {
                    try? nextData.write(to: plistURL, options: .atomic)
                    didModifyBundle = true
                }
            }
        }

        if didModifyBundle {
            guard Self.runCodesign(at: bundleURL) else {
                return false
            }
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: bundleURL.path)
            DispatchQueue.main.async {
                NSWorkspace.shared.noteFileSystemChanged(bundleURL.path)
            }
        }

        return true
    }
}

public struct PendingDockLaunchRequest: Identifiable, Equatable {
    public let id = UUID()
    public let profile: ConnectionProfile
    public let app: RemoteAppDefinition
    public let proxyPID: pid_t?

    public init(profile: ConnectionProfile, app: RemoteAppDefinition, proxyPID: pid_t? = nil) {
        self.profile = profile
        self.app = app
        self.proxyPID = proxyPID
    }
}

@MainActor
public final class DockProxyHostBridge: ObservableObject {
    public static let shared = DockProxyHostBridge()

    @Published public var pendingPasswordLaunch: PendingDockLaunchRequest?

    private weak var store: ConnectionStore?
    private weak var windowManager: SessionWindowManager?
    private var proxyEventObserver: NSObjectProtocol?
    private var willTerminateObserver: NSObjectProtocol?
    private var isConfigured = false

    private init() {}

    public func configure(store: ConnectionStore, windowManager: SessionWindowManager) {
        self.store = store
        self.windowManager = windowManager
        guard !isConfigured else { return }
        isConfigured = true

        proxyEventObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("io.github.wininmac.proxy.event"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let userInfo = notification.userInfo
            let extracted = Self.extractEvent(from: userInfo)
            Task { @MainActor [weak self] in
                guard let self, let extracted else { return }
                self.handleProxyEvent(extracted)
            }
        }

        willTerminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                DockProxyManager.shared.terminateAllProxiesImmediately()
            }
        }

        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("io.github.wininmac.host.ready"),
            object: nil,
            userInfo: ["hostPID": String(getpid())],
            deliverImmediately: true
        )
        DockProxyManager.shared.refreshExistingProxyBundlesIfNeeded()
    }

    private struct ExtractedProxyEvent: Sendable {
        let action: String
        let profileID: UUID
        let appKey: String
        let appName: String
        let program: String
        let arguments: String
        let workingDirectory: String
        let symbolName: String
        let windowId: UInt32?
        let proxyPID: pid_t?
    }

    nonisolated private static func extractEvent(from userInfo: [AnyHashable: Any]?) -> ExtractedProxyEvent? {
        guard let userInfo,
              let action = userInfo["action"] as? String,
              let profileStr = userInfo["profileID"] as? String,
              let profileID = UUID(uuidString: profileStr),
              let appKey = userInfo["appKey"] as? String else {
            return nil
        }
        let appName = (userInfo["appName"] as? String) ?? appKey
        let program = (userInfo["program"] as? String) ?? ""
        let arguments = (userInfo["arguments"] as? String) ?? ""
        let workingDirectory = (userInfo["workingDirectory"] as? String) ?? ""
        let symbolName = (userInfo["symbolName"] as? String) ?? "macwindow"
        let windowId = (userInfo["windowId"] as? String).flatMap { UInt32($0) }
        let proxyPID = (userInfo["proxyPID"] as? Int).map { pid_t($0) }
        return ExtractedProxyEvent(
            action: action,
            profileID: profileID,
            appKey: appKey,
            appName: appName,
            program: program,
            arguments: arguments,
            workingDirectory: workingDirectory,
            symbolName: symbolName,
            windowId: windowId,
            proxyPID: proxyPID
        )
    }

    public enum ProxyEventDecision: Equatable {
        case openControlCenter
        case focusRailApp
        case focusOrLaunchInRail
        case launchOrPrompt
        case closeRailApp
        case terminateOrphanedProxy
        case ignore
    }

    nonisolated public static func decideProxyEvent(
        action: String,
        hasActiveRailForProfile: Bool,
        hasAnyActiveDesktop: Bool,
        hasMatchedProfileWithProgram: Bool,
        isTerminatingProxy: Bool
    ) -> ProxyEventDecision {
        if action == "openControlCenter" {
            return .openControlCenter
        }
        if isTerminatingProxy {
            return .terminateOrphanedProxy
        }
        switch action {
        case "activate", "focusWindow":
            if hasActiveRailForProfile {
                return .focusRailApp
            }
            if hasAnyActiveDesktop {
                return .terminateOrphanedProxy
            }
            if hasMatchedProfileWithProgram {
                return .launchOrPrompt
            }
            return .ignore

        case "launch", "newWindow":
            if hasActiveRailForProfile {
                return .focusOrLaunchInRail
            }
            if hasMatchedProfileWithProgram {
                return .launchOrPrompt
            }
            return .ignore

        case "quit":
            return hasActiveRailForProfile ? .closeRailApp : .terminateOrphanedProxy

        default:
            return .ignore
        }
    }

    private func handleProxyEvent(_ event: ExtractedProxyEvent) {
        if event.action == "proxyReady" {
            DockProxyManager.shared.replayStateForReadyProxy(profileID: event.profileID, appKey: event.appKey)
            return
        }
        guard let store, let windowManager else { return }

        let matchedProfile = store.profiles.first(where: { $0.id == event.profileID })
        let fallbackApp = RemoteAppDefinition(
            name: event.appName,
            program: event.program,
            arguments: event.arguments,
            workingDirectory: event.workingDirectory,
            symbolName: event.symbolName
        ).normalizedForExecution()

        let decision = Self.decideProxyEvent(
            action: event.action,
            hasActiveRailForProfile: windowManager.activeRailCoordinators[event.profileID] != nil,
            hasAnyActiveDesktop: !windowManager.activeControllers.isEmpty,
            hasMatchedProfileWithProgram: matchedProfile != nil && !event.program.isEmpty,
            isTerminatingProxy: event.proxyPID.map { DockProxyManager.shared.isProxyTerminating(pid: $0) } ?? false
        )

        switch decision {
        case .openControlCenter:
            activateControlCenterWindow()

        case .focusRailApp:
            guard let coordinator = windowManager.activeRailCoordinators[event.profileID] else { return }
            windowManager.suppressNextDesktopActivationRestore()
            NSApp.activate(ignoringOtherApps: true)
            coordinator.focusApp(appKey: event.appKey, specificWindowId: event.windowId)

        case .focusOrLaunchInRail:
            guard let coordinator = windowManager.activeRailCoordinators[event.profileID] else { return }
            windowManager.suppressNextDesktopActivationRestore()
            NSApp.activate(ignoringOtherApps: true)
            if event.action == "launch", coordinator.hasActiveOrPendingLaunch(forAppKey: event.appKey) {
                if coordinator.hasVisibleWindow(forAppKey: event.appKey) {
                    coordinator.focusApp(appKey: event.appKey, specificWindowId: nil)
                } else {
                    coordinator.focusMostRecentWindow()
                }
            } else {
                coordinator.launchAdditionalApp(fallbackApp, rememberInHistory: true)
            }
            DockProxyManager.shared.attachColdLaunchedProxy(
                profile: coordinator.sessionController.profile,
                app: fallbackApp,
                pid: event.proxyPID
            )

        case .launchOrPrompt:
            guard let profile = matchedProfile else { return }
            launchOrPrompt(profile: profile, app: fallbackApp, proxyPID: event.proxyPID)

        case .closeRailApp:
            windowManager.activeRailCoordinators[event.profileID]?.closeApp(appKey: event.appKey)

        case .terminateOrphanedProxy:
            DockProxyManager.shared.terminateOrphanedProxy(
                profileID: event.profileID,
                appKey: event.appKey,
                pid: event.proxyPID
            )

        case .ignore:
            break
        }
    }

    private func launchOrPrompt(profile: ConnectionProfile, app: RemoteAppDefinition, proxyPID: pid_t?) {
        guard let store, let windowManager else { return }
        let resolvedApp = app.normalizedForExecution()

        if profile.savePassword,
           let saved = try? KeychainStore.shared.loadPassword(for: profile.id),
           !saved.isEmpty {
            windowManager.suppressNextDesktopActivationRestore()
            NSApp.activate(ignoringOtherApps: true)
            windowManager.openRemoteApp(profile: profile, password: saved, app: resolvedApp, rememberInHistory: true) { updated in
                store.update(updated)
            }
            DockProxyManager.shared.attachColdLaunchedProxy(profile: profile, app: resolvedApp, pid: proxyPID)
        } else {
            activateControlCenterWindow()
            if let existing = pendingPasswordLaunch,
               existing.profile.id == profile.id,
               existing.app.stableAppKey == resolvedApp.stableAppKey {
                if let proxyPID, existing.proxyPID != proxyPID {
                    DockProxyManager.shared.terminateDuplicateWaitingProxy(
                        profileID: profile.id,
                        appKey: resolvedApp.stableAppKey,
                        pid: proxyPID
                    )
                }
                return
            }
            pendingPasswordLaunch = PendingDockLaunchRequest(profile: profile, app: resolvedApp, proxyPID: proxyPID)
        }
    }

    private func activateControlCenterWindow() {
        SessionWindowManager.shared.openControlCenter()
    }
}
