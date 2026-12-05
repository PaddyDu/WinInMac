import XCTest
@testable import WinInMac

private final class MockKeychainStore: KeychainStoring, @unchecked Sendable {
    var storage: [UUID: String] = [:]

    func savePassword(_ password: String, for profileID: UUID) throws {
        storage[profileID] = password
    }

    func loadPassword(for profileID: UUID) throws -> String? {
        storage[profileID]
    }

    func deletePassword(for profileID: UUID) throws {
        storage.removeValue(forKey: profileID)
    }
}

@MainActor
final class ConnectionStoreTests: XCTestCase {
    func testAddUpdateDeleteAndKeychainCleanup() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-conn-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let keychain = MockKeychainStore()
        let store = ConnectionStore(fileURL: tempURL)
        let profile = ConnectionProfile(name: "Work PC", host: "10.0.0.12", username: "dev", savePassword: true)
        try keychain.savePassword("secret123", for: profile.id)

        store.add(profile)
        XCTAssertEqual(store.profiles.count, 1)

        // Ensure JSON never contains password string
        let raw = try String(contentsOf: tempURL, encoding: .utf8)
        XCTAssertFalse(raw.contains("secret123"))

        var updated = profile
        updated.clipboardEnabled = false
        store.update(updated)
        XCTAssertEqual(store.profiles.first?.clipboardEnabled, false)

        store.delete(updated, deleteSavedPassword: true, keychain: keychain)
        XCTAssertTrue(store.profiles.isEmpty)
        XCTAssertNil(try keychain.loadPassword(for: profile.id))
    }

    func testHostDisplayBracketsIPv6ForCustomPort() {
        let defaultPort = ConnectionProfile(name: "IPv6 Default", host: "fe80::1", port: 3389, username: "dev")
        XCTAssertEqual(defaultPort.hostDisplay, "fe80::1")

        let customPort = ConnectionProfile(name: "IPv6 Custom", host: "fe80::1", port: 3390, username: "dev")
        XCTAssertEqual(customPort.hostDisplay, "[fe80::1]:3390")
    }

    func testProfileValidationRejectsEmptyUserAfterDomainSlash() {
        let bad = ConnectionProfile(name: "Bad", host: "10.0.0.1", username: "CORP\\")
        XCTAssertFalse(bad.isValid)

        let good = ConnectionProfile(name: "Good", host: "10.0.0.1", username: "CORP\\alice")
        XCTAssertTrue(good.isValid)
    }

    func testBackwardCompatibleDecodeAndRoundTripNewFields() throws {
        let id = UUID()
        let legacyJSON = """
        {
          "id": "\(id.uuidString)",
          "name": "Legacy",
          "host": "10.0.0.5",
          "port": 3389,
          "username": "Administrator",
          "savePassword": true,
          "clipboardEnabled": true,
          "shortcutMappingEnabled": true,
          "retinaEnabled": true
        }
        """
        let decodedLegacy = try JSONDecoder().decode(ConnectionProfile.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decodedLegacy.audioEnabled, true)
        XCTAssertNil(decodedLegacy.sharedFolderPath)
        XCTAssertNil(decodedLegacy.savedWindowFrame)
        XCTAssertTrue(decodedLegacy.savedRemoteApps.isEmpty)

        var updated = decodedLegacy
        updated.audioEnabled = false
        updated.sharedFolderPath = "/Users/test/Downloads"
        updated.savedWindowFrame = WindowFrameRect(x: 120, y: 80, width: 1440, height: 900)
        let encoded = try JSONEncoder().encode(updated)
        let roundTripped = try JSONDecoder().decode(ConnectionProfile.self, from: encoded)
        XCTAssertEqual(roundTripped.audioEnabled, false)
        XCTAssertEqual(roundTripped.sharedFolderPath, "/Users/test/Downloads")
        XCTAssertEqual(roundTripped.sharedFolderDisplayName, "Downloads")
        XCTAssertEqual(roundTripped.savedWindowFrame, WindowFrameRect(x: 120, y: 80, width: 1440, height: 900))
    }
}
