import Foundation

public enum RemoteAppCommandResolver {
    public struct BuiltInCommand: Sendable {
        public let shorthands: [String]
        public let name: String
        public let program: String
        public let symbolName: String
    }

    public static let builtInCommands: [BuiltInCommand] = [
        BuiltInCommand(
            shorthands: ["cmd", "command", "命令行", "命令提示符"],
            name: "命令提示符",
            program: #"C:\Windows\System32\cmd.exe"#,
            symbolName: "terminal"
        ),
        BuiltInCommand(
            shorthands: ["notepad", "记事本"],
            name: "记事本",
            program: #"C:\Windows\System32\notepad.exe"#,
            symbolName: "doc.text"
        ),
        BuiltInCommand(
            shorthands: ["calc", "calculator", "win32calc", "计算器"],
            name: "计算器",
            program: #"C:\Windows\System32\calc.exe"#,
            symbolName: "plus.forwardslash.minus"
        ),
        BuiltInCommand(
            shorthands: ["explorer", "files", "资源管理器", "文件管理器"],
            name: "资源管理器",
            program: #"C:\Windows\explorer.exe"#,
            symbolName: "folder"
        ),
        BuiltInCommand(
            shorthands: ["powershell", "ps", "pwsh"],
            name: "PowerShell",
            program: #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#,
            symbolName: "chevron.left.forwardslash.chevron.right"
        ),
        BuiltInCommand(
            shorthands: ["mspaint", "paint", "画图"],
            name: "画图",
            program: #"C:\Windows\System32\mspaint.exe"#,
            symbolName: "paintbrush"
        ),
        BuiltInCommand(
            shorthands: ["taskmgr", "taskmanager", "任务管理器"],
            name: "任务管理器",
            program: #"C:\Windows\System32\taskmgr.exe"#,
            symbolName: "gauge.with.dots.needle.33percent"
        ),
        BuiltInCommand(
            shorthands: ["regedit", "注册表"],
            name: "注册表编辑器",
            program: #"C:\Windows\regedit.exe"#,
            symbolName: "list.bullet.indent"
        ),
        BuiltInCommand(
            shorthands: ["control", "控制面板"],
            name: "控制面板",
            program: #"C:\Windows\System32\control.exe"#,
            symbolName: "slider.horizontal.3"
        ),
        BuiltInCommand(
            shorthands: ["mstsc"],
            name: "远程桌面连接",
            program: #"C:\Windows\System32\mstsc.exe"#,
            symbolName: "display"
        ),
        BuiltInCommand(
            shorthands: ["msedge", "edge"],
            name: "Microsoft Edge",
            program: "msedge.exe",
            symbolName: "globe"
        ),
        BuiltInCommand(
            shorthands: ["chrome"],
            name: "Google Chrome",
            program: "chrome.exe",
            symbolName: "globe"
        ),
        BuiltInCommand(
            shorthands: ["winword", "word"],
            name: "Word",
            program: "winword.exe",
            symbolName: "doc.richtext"
        ),
        BuiltInCommand(
            shorthands: ["excel"],
            name: "Excel",
            program: "excel.exe",
            symbolName: "tablecells"
        ),
        BuiltInCommand(
            shorthands: ["powerpnt", "ppt", "powerpoint"],
            name: "PowerPoint",
            program: "powerpnt.exe",
            symbolName: "rectangle.on.rectangle"
        ),
        BuiltInCommand(
            shorthands: ["code", "vscode"],
            name: "VS Code",
            program: "code.exe",
            symbolName: "curlybraces"
        ),
        BuiltInCommand(
            shorthands: ["wt", "terminal", "终端"],
            name: "Windows 终端",
            program: "wt.exe",
            symbolName: "terminal"
        )
    ]

    public static func parseCommandLine(_ rawInput: String) -> (executable: String, arguments: String)? {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("\"") {
            let afterOpen = trimmed.index(after: trimmed.startIndex)
            if let closeQuote = trimmed[afterOpen...].firstIndex(of: "\"") {
                let exe = String(trimmed[afterOpen..<closeQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
                let afterClose = trimmed.index(after: closeQuote)
                let args = String(trimmed[afterClose...]).trimmingCharacters(in: .whitespacesAndNewlines)
                return exe.isEmpty ? nil : (exe, args)
            }
            let unclosed = String(trimmed[afterOpen...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return unclosed.isEmpty ? nil : (unclosed, "")
        }

        // Handle unquoted full Windows paths containing spaces (e.g. C:\Program Files\Foo\bar.exe /arg)
        if trimmed.range(of: #"^[A-Za-z]:\\"#, options: .regularExpression) != nil,
           let exeRange = trimmed.range(of: #"\.exe(?=\s|$)"#, options: [.regularExpression, .caseInsensitive]) {
            let exe = String(trimmed[..<exeRange.upperBound])
            let args = String(trimmed[exeRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (exe, args)
        }

        if let firstSpace = trimmed.firstIndex(where: { $0.isWhitespace }) {
            let exe = String(trimmed[..<firstSpace])
            let args = String(trimmed[firstSpace...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return exe.isEmpty ? nil : (exe, args)
        }
        return (trimmed, "")
    }

    public static func resolve(
        _ rawInput: String,
        savedApps: [RemoteAppDefinition] = []
    ) -> RemoteAppDefinition? {
        guard let parsed = parseCommandLine(rawInput) else { return nil }
        let exe = parsed.executable
        let args = parsed.arguments
        let lowerExe = exe.lowercased()
        let stem = lowerExe.hasSuffix(".exe") ? String(lowerExe.dropLast(4)) : lowerExe

        // 1. Saved / recent user apps take priority.
        let savedMatches: [(candidate: RemoteAppDefinition, exactNameMatch: Bool)] = savedApps.compactMap { candidate in
            let normalized = candidate.normalizedForExecution()
            let candKey = normalized.stableAppKey
            let candStem = candKey.hasSuffix(".exe") ? String(candKey.dropLast(4)) : candKey
            let isSavedAUMID = RemoteAppDefinition.extractAUMIDFromShellArgs(normalized.arguments) != nil

            let nameMatched = normalized.name.caseInsensitiveCompare(exe) == .orderedSame
            let keyMatched = candKey == lowerExe || candStem == stem
            let programMatched = !isSavedAUMID && (
                normalized.program.caseInsensitiveCompare(exe) == .orderedSame
                    || candidate.program.caseInsensitiveCompare(exe) == .orderedSame
            )
            guard nameMatched || keyMatched || programMatched else { return nil }
            return (normalized, nameMatched)
        }

        if let bestSaved = savedMatches.first(where: { entry in
            !args.isEmpty
                || entry.exactNameMatch
                || RemoteAppDefinition.extractAUMIDFromShellArgs(entry.candidate.arguments) != nil
                || entry.candidate.arguments.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) ?? savedMatches.first {
            let normalizedSaved = bestSaved.candidate
            let isSavedAUMID = RemoteAppDefinition.extractAUMIDFromShellArgs(normalizedSaved.arguments) != nil
            let resolvedArgs: String
            if args.isEmpty {
                if bestSaved.exactNameMatch || isSavedAUMID {
                    resolvedArgs = normalizedSaved.arguments
                } else {
                    resolvedArgs = ""
                }
            } else if let aumid = RemoteAppDefinition.extractAUMIDFromShellArgs(normalizedSaved.arguments) {
                resolvedArgs = "shell:AppsFolder\\\(aumid) \(args)"
            } else {
                resolvedArgs = args
            }
            return RemoteAppDefinition(
                id: resolvedArgs == normalizedSaved.arguments ? normalizedSaved.id : UUID(),
                name: normalizedSaved.name,
                program: normalizedSaved.program,
                arguments: resolvedArgs,
                workingDirectory: normalizedSaved.workingDirectory,
                symbolName: normalizedSaved.symbolName
            ).normalizedForExecution()
        }

        // 2. Built-in Windows shorthand table (`cmd`, `calc`, `notepad`, `powershell`, etc.).
        if let builtIn = builtInCommands.first(where: { entry in
            entry.shorthands.contains { $0 == lowerExe || $0 == stem }
        }) {
            return RemoteAppDefinition(
                name: builtIn.name,
                program: builtIn.program,
                arguments: args,
                symbolName: builtIn.symbolName
            )
        }

        // 3. Direct executable name, full Windows path, `||alias`, or UWP/MSIX AUMID.
        let derivedName = RemoteAppDefinition.derivedDisplayName(fromTitle: "", fallbackProgram: exe)
        return RemoteAppDefinition(
            name: derivedName.isEmpty ? exe : derivedName,
            program: exe,
            arguments: args,
            symbolName: inferredSymbol(for: exe)
        ).normalizedForExecution()
    }

    private static func inferredSymbol(for program: String) -> String {
        let key = RemoteAppDefinition.normalizeAppKey(program: program)
        switch key {
        case "cmd.exe", "wt.exe": return "terminal"
        case "powershell.exe", "pwsh.exe": return "chevron.left.forwardslash.chevron.right"
        case "notepad.exe": return "doc.text"
        case "calc.exe": return "plus.forwardslash.minus"
        case "explorer.exe": return "folder"
        case "mspaint.exe": return "paintbrush"
        case "taskmgr.exe": return "gauge.with.dots.needle.33percent"
        case "msedge.exe", "chrome.exe", "firefox.exe": return "globe"
        default: return "macwindow"
        }
    }
}
