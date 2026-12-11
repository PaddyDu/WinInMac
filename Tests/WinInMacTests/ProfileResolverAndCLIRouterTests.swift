import XCTest
@testable import WinInMac

final class ProfileResolverAndCLIRouterTests: XCTestCase {
    func testProfileResolverPriorityAndAmbiguity() throws {
        let p1 = ConnectionProfile(name: "Office Desktop", host: "10.0.0.10", username: "admin")
        let p2 = ConnectionProfile(name: "Office Laptop", host: "10.0.0.20", port: 3390, username: "dev")
        let profiles = [p1, p2]

        XCTAssertEqual(try ProfileResolver.resolve(target: p1.id.uuidString, in: profiles).id, p1.id)
        XCTAssertEqual(try ProfileResolver.resolve(target: "office desktop", in: profiles).id, p1.id)
        XCTAssertEqual(try ProfileResolver.resolve(target: "10.0.0.20", in: profiles).id, p2.id)
        XCTAssertEqual(try ProfileResolver.resolve(target: "10.0.0.20:3390", in: profiles).id, p2.id)

        XCTAssertThrowsError(try ProfileResolver.resolve(target: "Office", in: profiles)) { err in
            guard case .ambiguous = err as? ProfileResolutionError else {
                XCTFail("Expected ambiguous error, got \(err)")
                return
            }
        }
        XCTAssertThrowsError(try ProfileResolver.resolve(target: "missing", in: profiles)) { err in
            XCTAssertEqual(err as? ProfileResolutionError, .notFound("missing"))
        }
    }

    func testCLIRouterDetection() {
        XCTAssertFalse(CLICommandRouter.shouldRunCLI(arguments: ["/Applications/WinInMac.app/Contents/MacOS/WinInMac"], environment: [:]))
        XCTAssertFalse(CLICommandRouter.shouldRunCLI(arguments: ["/Applications/WinInMac.app/Contents/MacOS/WinInMac", "-psn_0_1234"], environment: [:]))
        XCTAssertFalse(CLICommandRouter.shouldRunCLI(arguments: ["WinInMac", "ls"], environment: ["XCTestConfigurationFilePath": "/tmp/test.xctestconfiguration"]))

        XCTAssertTrue(CLICommandRouter.shouldRunCLI(arguments: ["wininmac", "ls", "--json"], environment: [:]))
        XCTAssertTrue(CLICommandRouter.shouldRunCLI(arguments: ["wininmac", "exec", "Office", "hostname"], environment: [:]))
        XCTAssertTrue(CLICommandRouter.shouldRunCLI(arguments: ["wininmac", "screenshot", "Office"], environment: [:]))
        XCTAssertTrue(CLICommandRouter.shouldRunCLI(arguments: ["wininmac", "--help"], environment: [:]))
    }

    func testConnectionProfileSSHFieldsBackwardCompatAndRoundTrip() throws {
        let id = UUID()
        let legacyJSON = """
        {
          "id": "\(id.uuidString)",
          "name": "Legacy",
          "host": "10.0.0.5",
          "port": 3389,
          "username": "CORP\\\\Administrator",
          "savePassword": true,
          "clipboardEnabled": true,
          "shortcutMappingEnabled": true,
          "retinaEnabled": true
        }
        """
        let decoded = try JSONDecoder().decode(ConnectionProfile.self, from: Data(legacyJSON.utf8))
        XCTAssertTrue(decoded.sshEnabled)
        XCTAssertEqual(decoded.sshPort, 22)
        XCTAssertEqual(decoded.effectiveSSHHost, "10.0.0.5")
        XCTAssertEqual(decoded.effectiveSSHUsername, "Administrator")
        XCTAssertTrue(decoded.allowHeadlessRDPFallback)

        var updated = decoded
        updated.sshEnabled = false
        updated.sshHost = "10.0.0.99"
        updated.sshPort = 2222
        updated.sshUsername = "ops"
        updated.sshIdentityFile = "~/.ssh/id_ed25519"
        updated.sshCertificateFile = "~/.ssh/id_ed25519-cert.pub"
        updated.allowHeadlessRDPFallback = false

        let encoded = try JSONEncoder().encode(updated)
        let roundTripped = try JSONDecoder().decode(ConnectionProfile.self, from: encoded)
        XCTAssertFalse(roundTripped.sshEnabled)
        XCTAssertEqual(roundTripped.effectiveSSHHost, "10.0.0.99")
        XCTAssertEqual(roundTripped.sshPort, 2222)
        XCTAssertEqual(roundTripped.effectiveSSHUsername, "ops")
        XCTAssertEqual(roundTripped.sshIdentityFile, "~/.ssh/id_ed25519")
        XCTAssertEqual(roundTripped.sshCertificateFile, "~/.ssh/id_ed25519-cert.pub")
        XCTAssertFalse(roundTripped.allowHeadlessRDPFallback)
    }
}
