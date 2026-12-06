import XCTest
@testable import WinInMac

final class CertificateTrustStoreTests: XCTestCase {
    func testUnknownTrustAndMismatchLifecycle() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-cert-test-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = CertificateTrustStore(fileURL: tempURL)
        XCTAssertEqual(store.evaluate(host: "192.168.1.50", port: 3389, fingerprint: "AA:BB:CC"), .unknown)

        store.trust(
            host: "192.168.1.50",
            port: 3389,
            commonName: "WIN11-DEV",
            subject: "CN=WIN11-DEV",
            issuer: "CN=WIN11-DEV",
            fingerprint: "aa:bb:cc"
        )

        XCTAssertEqual(store.evaluate(host: "192.168.1.50", port: 3389, fingerprint: "AA:BB:CC"), .trusted)

        if case .mismatch(let stored) = store.evaluate(host: "192.168.1.50", port: 3389, fingerprint: "11:22:33") {
            XCTAssertEqual(stored.sha256Fingerprint, "AA:BB:CC")
        } else {
            XCTFail("Expected mismatch for changed fingerprint")
        }

        // Reload from disk to verify persistence
        let reloaded = CertificateTrustStore(fileURL: tempURL)
        XCTAssertEqual(reloaded.evaluate(host: "192.168.1.50", port: 3389, fingerprint: "AA:BB:CC"), .trusted)
    }

    func testEmptyFingerprintIsNeverTrustedOrPersisted() throws {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-cert-empty-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let store = CertificateTrustStore(fileURL: tempURL)
        XCTAssertEqual(store.evaluate(host: "192.168.1.60", port: 3389, fingerprint: ""), .unknown)
        XCTAssertEqual(store.evaluate(host: "192.168.1.60", port: 3389, fingerprint: "   "), .unknown)

        store.trust(
            host: "192.168.1.60",
            port: 3389,
            commonName: "BAD",
            subject: "CN=BAD",
            issuer: "CN=BAD",
            fingerprint: ""
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempURL.path))
        XCTAssertEqual(store.evaluate(host: "192.168.1.60", port: 3389, fingerprint: ""), .unknown)

        store.trust(
            host: "192.168.1.60",
            port: 3389,
            commonName: "GOOD",
            subject: "CN=GOOD",
            issuer: "CN=GOOD",
            fingerprint: "AA:BB:CC"
        )
        if case .mismatch = store.evaluate(host: "192.168.1.60", port: 3389, fingerprint: "") {
            // Expected mismatch when server presents empty fingerprint for trusted host
        } else {
            XCTFail("Expected mismatch when empty fingerprint is evaluated against trusted host")
        }
    }

    func testCorruptTrustStoreIsBackedUpInsteadOfSilentlyWiped() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-cert-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let storeURL = dir.appendingPathComponent("trusted_certs.json")
        try Data("{ invalid json".utf8).write(to: storeURL)

        let store = CertificateTrustStore(fileURL: storeURL)
        XCTAssertEqual(store.evaluate(host: "10.0.0.1", port: 3389, fingerprint: "AA:BB"), .unknown)

        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(files.contains { $0.hasPrefix("trusted_certs.json.corrupt-") })
    }

    func testTransientReadErrorRecoversOnEvaluateAndRemove() throws {
        guard geteuid() != 0 else { return }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wininmac-cert-io-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let storeURL = dir.appendingPathComponent("trusted_certs.json")
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storeURL.path)
            try? FileManager.default.removeItem(at: dir)
        }

        let initial = CertificateTrustStore(fileURL: storeURL)
        initial.trust(
            host: "192.168.1.99",
            port: 3389,
            commonName: "HOST-99",
            subject: "CN=HOST-99",
            issuer: "CN=HOST-99",
            fingerprint: "AA:11:22"
        )

        // Make file unreadable during init, then restore readability
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: storeURL.path)
        let recovering = CertificateTrustStore(fileURL: storeURL)
        XCTAssertEqual(recovering.evaluate(host: "192.168.1.99", port: 3389, fingerprint: "AA:11:22"), .unknown)

        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storeURL.path)
        XCTAssertEqual(recovering.evaluate(host: "192.168.1.99", port: 3389, fingerprint: "AA:11:22"), .trusted)

        // Removal after recovery must persist cleanly (must not resurrect removed entry)
        recovering.remove(host: "192.168.1.99", port: 3389)
        let finalCheck = CertificateTrustStore(fileURL: storeURL)
        XCTAssertEqual(finalCheck.evaluate(host: "192.168.1.99", port: 3389, fingerprint: "AA:11:22"), .unknown)
    }
}
