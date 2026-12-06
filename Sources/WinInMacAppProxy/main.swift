import AppKit
import Foundation

private struct DockWindowItem: Codable {
    let id: UInt32
    let title: String
}

private enum ProxyNotification {
    static let hostBundleIdentifier = "io.github.wininmac.app"
    static let proxyEventName = Notification.Name("io.github.wininmac.proxy.event")
    static let hostReadyName = Notification.Name("io.github.wininmac.host.ready")
    static let hostTerminateAllName = Notification.Name("io.github.wininmac.host.terminateAll")

    static func hostEventName(profileID: String, appKey: String) -> Notification.Name {
        Notification.Name("io.github.wininmac.host.event.\(profileID).\(appKey)")
    }
}

private final class AppProxyDelegate: NSObject, NSApplicationDelegate {
    private let profileID: String
    private let appKey: String
    private let appName: String
    private let appProgram: String
    private let appArguments: String
    private let appWorkingDir: String
    private let symbolName: String
    private let hostAppPath: String
    private let launchedAt = Date()

    private var hostedByPID: pid_t?
    private var hasAttachedHost = false
    private var didSendInitialLaunch = false
    private var allowTerminate = false
    private var openWindows: [DockWindowItem] = []
    private var hostExitSource: DispatchSourceProcess?
    private var coldLaunchTimeoutWorkItem: DispatchWorkItem?
    private var initialLaunchFallbackWorkItem: DispatchWorkItem?
    private var quitFallbackWorkItem: DispatchWorkItem?
    private var hostReadyObserver: NSObjectProtocol?
    private var hostEventObserver: NSObjectProtocol?
    private var hostTerminateAllObserver: NSObjectProtocol?
    private var lastActivateSentAt: Date = .distantPast

    override init() {
        let info = Bundle.main.infoDictionary ?? [:]
        self.profileID = (info["WIMProfileID"] as? String) ?? ""
        self.appKey = (info["WIMAppKey"] as? String) ?? ""
        self.appName = (info["WIMAppName"] as? String) ?? Bundle.main.bundleURL.deletingPathExtension().lastPathComponent
        self.appProgram = (info["WIMAppProgram"] as? String) ?? ""
        self.appArguments = (info["WIMAppArguments"] as? String) ?? ""
        self.appWorkingDir = (info["WIMAppWorkingDir"] as? String) ?? ""
        self.symbolName = (info["WIMSymbolName"] as? String) ?? "macwindow"
        self.hostAppPath = (info["WIMHostAppPath"] as? String) ?? ""

        var parsedPID: pid_t?
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--hosted-by-pid"), idx + 1 < args.count,
           let rawPid = Int32(args[idx + 1]), rawPid > 0 {
            parsedPID = rawPid
        }
        self.hostedByPID = parsedPID
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        applyIconFromBundle()
        observeHostEvents()

        guard !profileID.isEmpty, !appKey.isEmpty else {
            allowTerminate = true
            NSApp.terminate(nil)
            return
        }

        if let pid = hostedByPID {
            hasAttachedHost = true
            monitorHostProcess(pid: pid)
            postEventToHost(action: "proxyReady")
        } else {
            initiateColdLaunch()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        coldLaunchTimeoutWorkItem?.cancel()
        coldLaunchTimeoutWorkItem = nil
        initialLaunchFallbackWorkItem?.cancel()
        initialLaunchFallbackWorkItem = nil
        quitFallbackWorkItem?.cancel()
        quitFallbackWorkItem = nil
        if let obs = hostEventObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            hostEventObserver = nil
        }
        if let obs = hostReadyObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            hostReadyObserver = nil
        }
        if let obs = hostTerminateAllObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            hostTerminateAllObserver = nil
        }
        hostExitSource?.cancel()
        hostExitSource = nil
        coldLaunchTimeoutWorkItem?.cancel()
        quitFallbackWorkItem?.cancel()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if !hasAttachedHost && Date().timeIntervalSince(launchedAt) < 0.6 {
            return
        }
        sendDebouncedActivateOrLaunch()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        sendDebouncedActivateOrLaunch()
        return true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        if !openWindows.isEmpty {
            for win in openWindows {
                let title = win.title.trimmingCharacters(in: .whitespacesAndNewlines)
                let item = NSMenuItem(
                    title: title.isEmpty ? appName : title,
                    action: #selector(handleFocusWindowItem(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.tag = Int(bitPattern: UInt(win.id))
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        let newItem = NSMenuItem(
            title: "新建窗口",
            action: #selector(handleNewWindowItem),
            keyEquivalent: ""
        )
        newItem.target = self
        menu.addItem(newItem)

        let ccItem = NSMenuItem(
            title: "打开 WinInMac 控制中心",
            action: #selector(handleOpenControlCenterItem),
            keyEquivalent: ""
        )
        ccItem.target = self
        menu.addItem(ccItem)
        return menu
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if allowTerminate || !isHostRunning() {
            return .terminateNow
        }

        postEventToHost(action: "quit")
        quitFallbackWorkItem?.cancel()
        let fallback = DispatchWorkItem { [weak self] in
            self?.allowTerminate = true
            NSApp.terminate(nil)
        }
        quitFallbackWorkItem = fallback
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: fallback)
        return .terminateCancel
    }

    @objc private func handleFocusWindowItem(_ sender: NSMenuItem) {
        let windowId = UInt32(UInt(bitPattern: sender.tag) & 0xFFFF_FFFF)
        postEventToHost(action: "focusWindow", windowId: windowId)
    }

    @objc private func handleNewWindowItem() {
        postEventToHost(action: "newWindow")
    }

    @objc private func handleOpenControlCenterItem() {
        postEventToHost(action: "openControlCenter")
    }

    private func applyIconFromBundle() {
        if let pngURL = Bundle.main.url(forResource: "AppIcon", withExtension: "png"),
           let img = NSImage(contentsOf: pngURL) {
            NSApp.applicationIconImage = img
            return
        }
        if let icnsURL = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let img = NSImage(contentsOf: icnsURL) {
            NSApp.applicationIconImage = img
        }
    }

    private func observeHostEvents() {
        let name = ProxyNotification.hostEventName(profileID: profileID, appKey: appKey)
        hostEventObserver = DistributedNotificationCenter.default().addObserver(
            forName: name,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            self?.handleHostNotification(notification)
        }

        hostTerminateAllObserver = DistributedNotificationCenter.default().addObserver(
            forName: ProxyNotification.hostTerminateAllName,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            if let targetProfileID = notification.userInfo?["profileID"] as? String,
               !targetProfileID.isEmpty,
               targetProfileID.caseInsensitiveCompare(self.profileID) != .orderedSame {
                return
            }
            self.allowTerminate = true
            self.coldLaunchTimeoutWorkItem?.cancel()
            self.coldLaunchTimeoutWorkItem = nil
            self.quitFallbackWorkItem?.cancel()
            self.quitFallbackWorkItem = nil
            NSApp.terminate(nil)
        }
    }

    private func handleHostNotification(_ notification: Notification) {
        let info = notification.userInfo ?? [:]
        guard let action = info["action"] as? String else { return }

        switch action {
        case "attachHost":
            hasAttachedHost = true
            coldLaunchTimeoutWorkItem?.cancel()
            coldLaunchTimeoutWorkItem = nil
            if let pidValue = info["hostPID"] as? Int32, pidValue > 0 {
                hostedByPID = pidValue
                monitorHostProcess(pid: pidValue)
            } else if let pidString = info["hostPID"] as? String, let pidValue = Int32(pidString), pidValue > 0 {
                hostedByPID = pidValue
                monitorHostProcess(pid: pidValue)
            }
            if let iconPath = info["iconPath"] as? String, !iconPath.isEmpty,
               let img = NSImage(contentsOfFile: iconPath) {
                NSApp.applicationIconImage = img
            }

        case "iconUpdated":
            if let iconPath = info["iconPath"] as? String, !iconPath.isEmpty,
               let img = NSImage(contentsOfFile: iconPath) {
                NSApp.applicationIconImage = img
            }

        case "stateUpdated":
            if let json = info["windowsJson"] as? String,
               let data = json.data(using: .utf8),
               let parsed = try? JSONDecoder().decode([DockWindowItem].self, from: data) {
                openWindows = parsed
            }

        case "terminate":
            let requestedPID: Int32? = {
                if let intVal = info["targetPID"] as? Int {
                    return Int32(intVal)
                }
                if let pidVal = info["targetPID"] as? Int32 {
                    return pidVal
                }
                if let strVal = info["targetPID"] as? String {
                    return Int32(strVal)
                }
                return nil
            }()
            if let requestedPID, requestedPID > 0, requestedPID != getpid() {
                return
            }
            allowTerminate = true
            quitFallbackWorkItem?.cancel()
            NSApp.terminate(nil)

        default:
            break
        }
    }

    private func sendInitialLaunchOnce() {
        guard !didSendInitialLaunch else { return }
        didSendInitialLaunch = true
        initialLaunchFallbackWorkItem?.cancel()
        initialLaunchFallbackWorkItem = nil
        postEventToHost(action: "launch")
    }

    private func initiateColdLaunch() {
        armColdLaunchTimeout()
        didSendInitialLaunch = false

        if let runningHost = currentRunningHostApp() {
            hostedByPID = runningHost.processIdentifier
            monitorHostProcess(pid: runningHost.processIdentifier)
            sendInitialLaunchOnce()
            return
        }

        guard let hostURL = resolveHostAppURL() else {
            NSApp.terminate(nil)
            return
        }

        hostReadyObserver = DistributedNotificationCenter.default().addObserver(
            forName: ProxyNotification.hostReadyName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if let obs = self.hostReadyObserver {
                DistributedNotificationCenter.default().removeObserver(obs)
                self.hostReadyObserver = nil
            }
            if let running = self.currentRunningHostApp() {
                self.hostedByPID = running.processIdentifier
                self.monitorHostProcess(pid: running.processIdentifier)
            }
            self.sendInitialLaunchOnce()
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = false
        NSWorkspace.shared.openApplication(at: hostURL, configuration: config) { [weak self] app, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error {
                    NSLog("WinInMacAppProxy failed to launch host: %@", error.localizedDescription)
                    self.allowTerminate = true
                    NSApp.terminate(nil)
                    return
                }
                if let app {
                    self.hostedByPID = app.processIdentifier
                    self.monitorHostProcess(pid: app.processIdentifier)
                }
                // Fallback trigger in case host finished launching before observer attached.
                self.initialLaunchFallbackWorkItem?.cancel()
                let fallback = DispatchWorkItem { [weak self] in
                    guard let self, !self.hasAttachedHost else { return }
                    self.sendInitialLaunchOnce()
                }
                self.initialLaunchFallbackWorkItem = fallback
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: fallback)
            }
        }
    }

    private func armColdLaunchTimeout() {
        coldLaunchTimeoutWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.hasAttachedHost else { return }
            self.allowTerminate = true
            NSApp.terminate(nil)
        }
        coldLaunchTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 30.0, execute: item)
    }

    private func sendDebouncedActivateOrLaunch() {
        let now = Date()
        if now.timeIntervalSince(lastActivateSentAt) < 0.15 {
            return
        }
        lastActivateSentAt = now
        if hasAttachedHost {
            postEventToHost(action: "activate")
        } else if isHostRunning() {
            postEventToHost(action: "launch")
        }
    }

    private func postEventToHost(action: String, windowId: UInt32? = nil) {
        var userInfo: [AnyHashable: Any] = [
            "action": action,
            "profileID": profileID,
            "appKey": appKey,
            "appName": appName,
            "program": appProgram,
            "arguments": appArguments,
            "workingDirectory": appWorkingDir,
            "symbolName": symbolName,
            "proxyPID": Int(ProcessInfo.processInfo.processIdentifier)
        ]
        if let windowId {
            userInfo["windowId"] = String(windowId)
        }
        DistributedNotificationCenter.default().postNotificationName(
            ProxyNotification.proxyEventName,
            object: nil,
            userInfo: userInfo,
            deliverImmediately: true
        )
    }

    private func monitorHostProcess(pid: pid_t) {
        hostExitSource?.cancel()
        hostExitSource = nil
        guard pid > 0 else { return }

        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            self?.allowTerminate = true
            NSApp.terminate(nil)
        }
        source.resume()
        hostExitSource = source

        if kill(pid, 0) != 0 && errno == ESRCH {
            allowTerminate = true
            NSApp.terminate(nil)
        }
    }

    private func currentRunningHostApp() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: ProxyNotification.hostBundleIdentifier).first
    }

    private func isHostRunning() -> Bool {
        if currentRunningHostApp() != nil {
            return true
        }
        if let pid = hostedByPID {
            return kill(pid, 0) == 0
        }
        return false
    }

    private func resolveHostAppURL() -> URL? {
        if !hostAppPath.isEmpty {
            let url = URL(fileURLWithPath: hostAppPath)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: ProxyNotification.hostBundleIdentifier)
    }
}

autoreleasepool {
    let app = NSApplication.shared
    let delegate = AppProxyDelegate()
    app.delegate = delegate
    app.run()
}
