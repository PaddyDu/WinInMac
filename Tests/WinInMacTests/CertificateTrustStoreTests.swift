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
}
