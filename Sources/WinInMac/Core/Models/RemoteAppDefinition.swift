import CoreGraphics
import Foundation

public struct RemoteAppDefinition: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var program: String
    public var arguments: String
    public var workingDirectory: String
    public var symbolName: String
    public var lastLaunchedAt: Date?

    public var stableAppKey: String {
        if let aumid = Self.extractAUMIDFromShellArgs(arguments) {
            return Self.normalizeAppKey(program: aumid)
        }
        return Self.normalizeAppKey(program: program)
    }

    public var shortDisplayHint: String {
        if let aumid = Self.extractAUMIDFromShellArgs(arguments) {
            return aumid
        }
        let trimmedProgram = program.trimmingCharacters(in: .whitespacesAndNewlines)
        let base: String
        if trimmedProgram.hasPrefix("||") {
            base = trimmedProgram
        } else {
            let posix = trimmedProgram.replacingOccurrences(of: "\\", with: "/")
            let last = URL(fileURLWithPath: posix).lastPathComponent
            base = last.isEmpty ? trimmedProgram : last
        }
        let trimmedArgs = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedArgs.isEmpty ? base : "\(base) \(trimmedArgs)"
    }

    public static func isPackagedAUMID(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("||") else { return false }
        guard !trimmed.contains("\\"), !trimmed.contains("/"), !trimmed.contains(":"),
              !trimmed.contains(where: \.isWhitespace) else {
            return false
        }
        let parts = trimmed.split(separator: "!", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            return false
        }
        let familyParts = parts[0].split(separator: "_", omittingEmptySubsequences: false)
        return familyParts.count >= 2 && !familyParts[0].isEmpty && !familyParts.last!.isEmpty
    }

    public static func extractAUMIDFromShellArgs(_ arguments: String) -> String? {
        let trimmed = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "shell:appsfolder\\"
        guard trimmed.lowercased().hasPrefix(prefix) else { return nil }
        let remainder = String(trimmed.dropFirst(prefix.count))
        let candidate: String
        if let spaceIdx = remainder.firstIndex(where: \.isWhitespace) {
            candidate = String(remainder[..<spaceIdx])
        } else {
            candidate = remainder
        }
        return isPackagedAUMID(candidate) ? candidate : nil
    }

    public func normalizedForExecution() -> RemoteAppDefinition {
        let trimmedProgram = program.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isPackagedAUMID(trimmedProgram) else {
            return self
        }
        let shellArg = "shell:AppsFolder\\\(trimmedProgram)"
        let trimmedArgs = arguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalArgs: String
        if !trimmedArgs.isEmpty && !trimmedArgs.lowercased().hasPrefix("shell:appsfolder\\") {
            finalArgs = "\(shellArg) \(trimmedArgs)"
        } else {
            finalArgs = shellArg
        }
        return RemoteAppDefinition(
            id: id,
            name: name,
            program: #"C:\Windows\explorer.exe"#,
            arguments: finalArgs,
            workingDirectory: workingDirectory,
            symbolName: symbolName,
            lastLaunchedAt: lastLaunchedAt
        )
    }

    public static func normalizeAppKey(program: String) -> String {
        let trimmed = program.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "remoteapp" }
        if trimmed.hasPrefix("||") {
            let alias = String(trimmed.dropFirst(2))
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            return alias.isEmpty ? "remoteapp" : "alias-\(alias)"
        }
        let posix = trimmed.replacingOccurrences(of: "\\", with: "/")
        let basename = URL(fileURLWithPath: posix).lastPathComponent.lowercased()
        if !basename.isEmpty {
            return basename
        }
        return trimmed.lowercased()
    }

    public static func derivedDisplayName(fromTitle title: String, fallbackProgram: String) -> String {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            let parts = trimmedTitle.components(separatedBy: " - ")
            if let last = parts.last?.trimmingCharacters(in: .whitespacesAndNewlines),
               parts.count > 1,
               !last.isEmpty {
                return last
            }
            return trimmedTitle
        }
        let aumidSource: String? = isPackagedAUMID(fallbackProgram)
            ? fallbackProgram.trimmingCharacters(in: .whitespacesAndNewlines)
            : extractAUMIDFromShellArgs(fallbackProgram)
        if let aumid = aumidSource, let underscoreIdx = aumid.firstIndex(of: "_") {
            let pkgPrefix = String(aumid[..<underscoreIdx])
            if let lastComponent = pkgPrefix.split(separator: ".").last, !lastComponent.isEmpty {
                return String(lastComponent)
            }
            if !pkgPrefix.isEmpty {
                return pkgPrefix
            }
        }
        let key = normalizeAppKey(program: fallbackProgram)
        if key.hasPrefix("alias-") {
            return String(key.dropFirst("alias-".count))
        }
        let stem = (key as NSString).deletingPathExtension
        return stem.isEmpty ? key : stem
    }

    public init(
        id: UUID = UUID(),
        name: String,
        program: String,
        arguments: String = "",
        workingDirectory: String = "",
        symbolName: String = "macwindow",
        lastLaunchedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.program = program
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.symbolName = symbolName
        self.lastLaunchedAt = lastLaunchedAt
    }

    public static let builtInPresets: [RemoteAppDefinition] = [
        RemoteAppDefinition(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000101")!,
            name: "记事本",
            program: #"C:\Windows\System32\notepad.exe"#,
            symbolName: "doc.text"
        ),
        RemoteAppDefinition(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000102")!,
            name: "资源管理器",
            program: #"C:\Windows\explorer.exe"#,
            symbolName: "folder"
        ),
        RemoteAppDefinition(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000103")!,
            name: "命令提示符",
            program: #"C:\Windows\System32\cmd.exe"#,
            symbolName: "terminal"
        ),
        RemoteAppDefinition(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000104")!,
            name: "计算器",
            program: #"C:\Windows\System32\calc.exe"#,
            symbolName: "plus.forwardslash.minus"
        )
    ]
}

public enum SessionLaunchMode: Equatable, Sendable {
    case desktop
    case remoteApp(RemoteAppDefinition)

    public var isRemoteApp: Bool {
        if case .remoteApp = self { return true }
        return false
    }

    public var remoteApp: RemoteAppDefinition? {
        if case .remoteApp(let app) = self { return app }
        return nil
    }
}

public enum RailWindowFieldFlags {
    public static let stateNew: UInt32 = 0x1000_0000
    public static let stateDeleted: UInt32 = 0x2000_0000

    public static let owner: UInt32 = 0x0000_0002
    public static let title: UInt32 = 0x0000_0004
    public static let style: UInt32 = 0x0000_0008
    public static let show: UInt32 = 0x0000_0010
    public static let wndSize: UInt32 = 0x0000_0400
    public static let wndOffset: UInt32 = 0x0000_0800
    public static let visOffset: UInt32 = 0x0000_1000
    public static let clientOffset: UInt32 = 0x0000_4000
    public static let clientSize: UInt32 = 0x0001_0000

    public static let showHide: UInt32 = 0x00
    public static let showMinimized: UInt32 = 0x02
    public static let showMaximized: UInt32 = 0x03
    public static let showNormal: UInt32 = 0x05

    public static let wsMinimize: UInt32 = 0x2000_0000
    public static let wsVisible: UInt32 = 0x1000_0000
    public static let wsChild: UInt32 = 0x4000_0000
    public static let wsPopup: UInt32 = 0x8000_0000
    public static let wsCaption: UInt32 = 0x00C0_0000

    public static let wsExToolWindow: UInt32 = 0x0000_0080
    public static let wsExTopMost: UInt32 = 0x0000_0008
    public static let wsExAppWindow: UInt32 = 0x0004_0000
    public static let wsExNoActivate: UInt32 = 0x0800_0000

    public static let scMinimize: UInt16 = 0xF020
    public static let scMaximize: UInt16 = 0xF030
    public static let scClose: UInt16 = 0xF060
    public static let scRestore: UInt16 = 0xF120
}

public struct RailWindowUpdatePayload: Sendable {
    public let windowId: UInt32
    public let ownerWindowId: UInt32
    public let fieldFlags: UInt32
    public let style: UInt32
    public let extendedStyle: UInt32
    public let showState: UInt32
    public let title: String
    public let windowOffsetX: Int32
    public let windowOffsetY: Int32
    public let windowWidth: UInt32
    public let windowHeight: UInt32
    public let visibleOffsetX: Int32
    public let visibleOffsetY: Int32
    public let clientOffsetX: Int32
    public let clientOffsetY: Int32
    public let clientAreaWidth: UInt32
    public let clientAreaHeight: UInt32
    public let isNew: Bool

    public init(
        windowId: UInt32,
        ownerWindowId: UInt32 = 0,
        fieldFlags: UInt32,
        style: UInt32 = 0,
        extendedStyle: UInt32 = 0,
        showState: UInt32 = RailWindowFieldFlags.showNormal,
        title: String = "",
        windowOffsetX: Int32 = 0,
        windowOffsetY: Int32 = 0,
        windowWidth: UInt32 = 0,
        windowHeight: UInt32 = 0,
        visibleOffsetX: Int32 = 0,
        visibleOffsetY: Int32 = 0,
        clientOffsetX: Int32 = 0,
        clientOffsetY: Int32 = 0,
        clientAreaWidth: UInt32 = 0,
        clientAreaHeight: UInt32 = 0,
        isNew: Bool = false
    ) {
        self.windowId = windowId
        self.ownerWindowId = ownerWindowId
        self.fieldFlags = fieldFlags
        self.style = style
        self.extendedStyle = extendedStyle
        self.showState = showState
        self.title = title
        self.windowOffsetX = windowOffsetX
        self.windowOffsetY = windowOffsetY
        self.windowWidth = windowWidth
        self.windowHeight = windowHeight
        self.visibleOffsetX = visibleOffsetX
        self.visibleOffsetY = visibleOffsetY
        self.clientOffsetX = clientOffsetX
        self.clientOffsetY = clientOffsetY
        self.clientAreaWidth = clientAreaWidth
        self.clientAreaHeight = clientAreaHeight
        self.isNew = isNew
    }
}

public struct RailWindowModel: Identifiable, Equatable, Sendable {
    public let windowId: UInt32
    public var ownerWindowId: UInt32 = 0
    public var style: UInt32 = 0
    public var extendedStyle: UInt32 = 0
    public var hasStyle: Bool = false
    public var hasShowState: Bool = false
    public var showState: UInt32 = RailWindowFieldFlags.showNormal
    public var title: String = ""
    public var windowOffsetX: Int32 = 0
    public var windowOffsetY: Int32 = 0
    public var windowWidth: UInt32 = 0
    public var windowHeight: UInt32 = 0
    public var visibleOffsetX: Int32 = 0
    public var visibleOffsetY: Int32 = 0
    public var clientOffsetX: Int32 = 0
    public var clientOffsetY: Int32 = 0
    public var clientAreaWidth: UInt32 = 0
    public var clientAreaHeight: UInt32 = 0

    public var id: UInt32 { windowId }

    public init(windowId: UInt32) {
        self.windowId = windowId
    }

    public mutating func apply(_ update: RailWindowUpdatePayload) {
        let flags = update.fieldFlags

        if (flags & RailWindowFieldFlags.owner) != 0 {
            ownerWindowId = update.ownerWindowId
        }
        if (flags & RailWindowFieldFlags.style) != 0 {
            style = update.style
            extendedStyle = update.extendedStyle
            hasStyle = true
        }
        if (flags & RailWindowFieldFlags.show) != 0 {
            showState = update.showState
            hasShowState = true
        }
        if (flags & RailWindowFieldFlags.title) != 0 {
            title = update.title
        }
        if (flags & RailWindowFieldFlags.wndOffset) != 0 {
            windowOffsetX = update.windowOffsetX
            windowOffsetY = update.windowOffsetY
        }
        if (flags & RailWindowFieldFlags.wndSize) != 0 {
            windowWidth = update.windowWidth
            windowHeight = update.windowHeight
        }
        if (flags & RailWindowFieldFlags.visOffset) != 0 {
            visibleOffsetX = update.visibleOffsetX
            visibleOffsetY = update.visibleOffsetY
        }
        if (flags & RailWindowFieldFlags.clientOffset) != 0 {
            clientOffsetX = update.clientOffsetX
            clientOffsetY = update.clientOffsetY
        }
        if (flags & RailWindowFieldFlags.clientSize) != 0 {
            clientAreaWidth = update.clientAreaWidth
            clientAreaHeight = update.clientAreaHeight
        }
    }

    public var remoteRect: CGRect {
        CGRect(
            x: CGFloat(windowOffsetX),
            y: CGFloat(windowOffsetY),
            width: CGFloat(windowWidth),
            height: CGFloat(windowHeight)
        )
    }

    public var isMinimized: Bool {
        showState == RailWindowFieldFlags.showMinimized || (style & RailWindowFieldFlags.wsMinimize) != 0
    }

    public var isVisibleOnMac: Bool {
        guard windowWidth > 0, windowHeight > 0 else { return false }
        guard showState != RailWindowFieldFlags.showHide, !isMinimized else { return false }
        guard (style & RailWindowFieldFlags.wsChild) == 0 else { return false }
        guard windowOffsetX > -30_000, windowOffsetY > -30_000 else { return false }
        if hasStyle && (style & RailWindowFieldFlags.wsVisible) == 0 {
            let explicitShow = hasShowState && (showState == RailWindowFieldFlags.showNormal || showState == RailWindowFieldFlags.showMaximized)
            return explicitShow
        }
        return true
    }

    public var isPopupOrToolWindow: Bool {
        (style & RailWindowFieldFlags.wsPopup) != 0
            || (extendedStyle & RailWindowFieldFlags.wsExToolWindow) != 0
            || ownerWindowId != 0
    }

    public var isNonActivating: Bool {
        (extendedStyle & RailWindowFieldFlags.wsExNoActivate) != 0
            || ((extendedStyle & RailWindowFieldFlags.wsExToolWindow) != 0 && (style & RailWindowFieldFlags.wsCaption) == 0)
    }

    public var isTopMost: Bool {
        (extendedStyle & RailWindowFieldFlags.wsExTopMost) != 0
    }

    public var isDockEligibleAppWindow: Bool {
        guard !isPopupOrToolWindow, !isNonActivating else {
            return false
        }
        if !isMinimized {
            guard isVisibleOnMac, windowWidth >= 80, windowHeight >= 60 else {
                return false
            }
        } else {
            guard showState != RailWindowFieldFlags.showHide,
                  (style & RailWindowFieldFlags.wsChild) == 0 else {
                return false
            }
            if hasStyle && (style & RailWindowFieldFlags.wsVisible) == 0 && !hasShowState {
                return false
            }
        }

        let normalizedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ignoredTitles = [
            "windows 输入体验",
            "windows input experience",
            "rdptray",
            "cicerouiwndframe",
            "msctfime ui",
            "default ime",
            "program manager"
        ]
        if ignoredTitles.contains(where: { normalizedTitle == $0 || normalizedTitle.hasPrefix($0) }) {
            return false
        }
        if normalizedTitle.isEmpty && (style & RailWindowFieldFlags.wsCaption) == 0 {
            return false
        }
        return true
    }
}

public struct RailWindowIconPayload: Sendable {
    public let windowId: UInt32
    public let cacheId: UInt32
    public let cacheEntry: UInt32
    public let bpp: UInt32
    public let width: UInt32
    public let height: UInt32
    public let isBig: Bool
    public let bitsColor: Data
    public let bitsMask: Data
    public let colorTable: Data

    public init(
        windowId: UInt32,
        cacheId: UInt32,
        cacheEntry: UInt32,
        bpp: UInt32,
        width: UInt32,
        height: UInt32,
        isBig: Bool,
        bitsColor: Data,
        bitsMask: Data,
        colorTable: Data
    ) {
        self.windowId = windowId
        self.cacheId = cacheId
        self.cacheEntry = cacheEntry
        self.bpp = bpp
        self.width = width
        self.height = height
        self.isBig = isBig
        self.bitsColor = bitsColor
        self.bitsMask = bitsMask
        self.colorTable = colorTable
    }
}

public struct RailExecError: Equatable, Identifiable, Sendable {
    public let id = UUID()
    public let execResult: UInt16
    public let rawResult: UInt32
    public let exeOrFile: String
    public let message: String
    public let powershellFixCommand: String?

    public init(execResult: UInt16, rawResult: UInt32, exeOrFile: String) {
        self.execResult = execResult
        self.rawResult = rawResult
        self.exeOrFile = exeOrFile

        switch execResult {
        case 0x0001:
            self.message = "远端未能加载 RemoteApp Hook（可能需要注销后重连或改用完整桌面）。"
            self.powershellFixCommand = nil
        case 0x0003:
            self.message = "远端 Windows 未放行 RemoteApp（TSAppAllowList 拦截）。可在 Windows 管理员 PowerShell 中运行命令允许。"
            self.powershellFixCommand = #"Start-Process reg -Verb RunAs -ArgumentList 'add "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Terminal Server\TSAppAllowList" /v fDisabledAllowList /t REG_DWORD /d 1 /f'"#
        case 0x0005:
            self.message = exeOrFile.isEmpty
                ? "在远端 Windows 中找不到指定应用程序路径。"
                : "在远端找不到应用程序：\(exeOrFile)"
            self.powershellFixCommand = nil
        case 0x0007:
            self.message = "远端 Windows 会话当前处于锁屏状态，请先解锁或改用完整桌面登录。"
            self.powershellFixCommand = nil
        default:
            self.message = "启动远端应用失败（错误码: \(execResult) / 0x\(String(rawResult, radix: 16))）。"
            self.powershellFixCommand = nil
        }
    }
}
