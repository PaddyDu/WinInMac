import Foundation

public enum ClipboardTextCodec {
    public static let maxClipboardByteLength = 4 * 1024 * 1024

    /// Encodes a Swift String into NUL-terminated UTF-16LE with CRLF line endings for Windows CF_UNICODETEXT.
    public static func encodeForWindows(_ text: String) -> Data {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")

        var data = normalized.data(using: .utf16LittleEndian) ?? Data()
        data.append(contentsOf: [0x00, 0x00])
        return data
    }

    /// Encodes text for Windows CF_UNICODETEXT only if the encoded payload fits within maxClipboardByteLength.
    public static func encodeForWindowsIfWithinLimit(_ text: String) -> Data? {
        guard text.utf16.count <= (maxClipboardByteLength - 2) / 2 else { return nil }
        let encoded = encodeForWindows(text)
        guard encoded.count <= maxClipboardByteLength else { return nil }
        return encoded
    }

    /// Decodes NUL-terminated UTF-16LE data from Windows CF_UNICODETEXT and normalizes CRLF to LF.
    public static func decodeFromWindows(_ data: Data) -> String? {
        guard data.count <= maxClipboardByteLength else { return nil }
        guard !data.isEmpty else { return "" }
        let usableCount = data.count - (data.count % 2)
        guard usableCount > 0 else { return "" }

        let slice = data.prefix(usableCount)
        guard var decoded = String(data: slice, encoding: .utf16LittleEndian) else {
            return nil
        }
        if let nulIndex = decoded.firstIndex(of: "\0") {
            decoded = String(decoded[..<nulIndex])
        }
        return decoded.replacingOccurrences(of: "\r\n", with: "\n")
    }
}
