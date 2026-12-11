import Foundation
import OSLog

/// Centralized logger. Never pass passwords, credentials, or clipboard text into any log call.
public enum AppLogger {
    private static let subsystem = "io.github.wininmac"

    public static let session = Logger(subsystem: subsystem, category: "session")
    public static let rdp = Logger(subsystem: subsystem, category: "rdp")
    public static let input = Logger(subsystem: subsystem, category: "input")
    public static let clipboard = Logger(subsystem: subsystem, category: "clipboard")
    public static let security = Logger(subsystem: subsystem, category: "security")
    public static let ui = Logger(subsystem: subsystem, category: "ui")
    public static let cli = Logger(subsystem: subsystem, category: "cli")
}
