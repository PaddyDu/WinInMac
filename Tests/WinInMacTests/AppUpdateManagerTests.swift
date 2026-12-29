import XCTest
@testable import WinInMac

final class AppUpdateManagerTests: XCTestCase {
    func testSemanticVersionParsingAndComparison() {
        let v013 = SemanticVersion("0.1.3")
        let v014 = SemanticVersion("v0.1.4")
        let v014NoV = SemanticVersion("0.1.4")
        let v020 = SemanticVersion("V0.2.0")
        let v100 = SemanticVersion("1.0")
        let v014Beta = SemanticVersion("v0.1.4-beta.1")

        XCTAssertNotNil(v013)
        XCTAssertNotNil(v014)
        XCTAssertEqual(v014, v014NoV)
        XCTAssertNotNil(v020)
        XCTAssertEqual(v100?.description, "1.0.0")
        XCTAssertNotNil(v014Beta)

        XCTAssertTrue(GitHubReleaseParser.isNewer(remote: v014!, than: v013!))
        XCTAssertFalse(GitHubReleaseParser.isNewer(remote: v013!, than: v014!))
        XCTAssertFalse(GitHubReleaseParser.isNewer(remote: v014!, than: v014NoV!))
        XCTAssertTrue(GitHubReleaseParser.isNewer(remote: v020!, than: v014!))
        XCTAssertTrue(GitHubReleaseParser.isNewer(remote: v100!, than: v020!))
        XCTAssertTrue(GitHubReleaseParser.isNewer(remote: v014!, than: v014Beta!))

        XCTAssertNil(SemanticVersion(""))
        XCTAssertNil(SemanticVersion("v"))
        XCTAssertNil(SemanticVersion("0.1.4-"))
        XCTAssertNil(SemanticVersion("0.1.a"))
        XCTAssertNil(SemanticVersion("1.2.3.4"))
    }

    func testParseGitHubLatestReleaseJSONAndSHA256() throws {
        let sha = "b95aa1ba16b6c13cd87c91f7f554c0ac206c7acae4ef1bea1ace1718d197f6cf"
        let json = """
        {
          "tag_name": "v0.1.4",
          "name": "WinInMac v0.1.4",
          "body": "## WinInMac v0.1.4\\n\\n更新内容\\n\\n- **SHA-256 (`WinInMac-arm64.dmg`)**: `\(sha.uppercased())`",
          "html_url": "https://github.com/PaddyDu/WinInMac/releases/tag/v0.1.4",
          "draft": false,
          "prerelease": false,
          "published_at": "2026-12-06T04:00:00Z",
          "assets": [
            {
              "name": "checksums.txt",
              "size": 128,
              "browser_download_url": "https://github.com/PaddyDu/WinInMac/releases/download/v0.1.4/checksums.txt"
            },
            {
              "name": "WinInMac-universal.dmg",
              "size": 9000000,
              "browser_download_url": "https://github.com/PaddyDu/WinInMac/releases/download/v0.1.4/WinInMac-universal.dmg"
            },
            {
              "name": "WinInMac-arm64.dmg",
              "size": 6501234,
              "browser_download_url": "https://objects.githubusercontent.com/github-production-release-asset/WinInMac-arm64.dmg"
            }
          ]
        }
        """.data(using: .utf8)!

        let release = try GitHubReleaseParser.parseRelease(from: json)
        XCTAssertNotNil(release)
        XCTAssertEqual(release?.tagName, "v0.1.4")
        XCTAssertEqual(release?.displayVersion, "v0.1.4")
        XCTAssertEqual(release?.dmgAssetName, "WinInMac-arm64.dmg")
        XCTAssertEqual(release?.dmgSizeBytes, 6_501_234)
        XCTAssertEqual(
            release?.dmgDownloadURL?.absoluteString,
            "https://objects.githubusercontent.com/github-production-release-asset/WinInMac-arm64.dmg"
        )
        XCTAssertEqual(release?.expectedSHA256, sha)
        XCTAssertNotNil(release?.publishedAt)
    }

    func testParseReleaseSkipsDraftsPrereleasesAndUntrustedHosts() throws {
        let draftJSON = """
        {
          "tag_name": "v0.1.5",
          "name": "Draft",
          "body": "",
          "html_url": "https://github.com/PaddyDu/WinInMac/releases/tag/v0.1.5",
          "draft": true,
          "prerelease": false,
          "assets": []
        }
        """.data(using: .utf8)!
        XCTAssertNil(try GitHubReleaseParser.parseRelease(from: draftJSON))

        let prereleaseJSON = """
        {
          "tag_name": "v0.1.5-rc1",
          "name": "RC",
          "body": "",
          "html_url": "https://github.com/PaddyDu/WinInMac/releases/tag/v0.1.5-rc1",
          "draft": false,
          "prerelease": true,
          "assets": []
        }
        """.data(using: .utf8)!
        XCTAssertNil(try GitHubReleaseParser.parseRelease(from: prereleaseJSON))

        let untrustedAssetJSON = """
        {
          "tag_name": "v0.1.5",
          "name": "Untrusted",
          "body": "",
          "html_url": "https://github.com/PaddyDu/WinInMac/releases/tag/v0.1.5",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "WinInMac-arm64.dmg",
              "size": 1234,
              "browser_download_url": "https://evil.example.com/WinInMac-arm64.dmg"
            }
          ]
        }
        """.data(using: .utf8)!
        let parsed = try GitHubReleaseParser.parseRelease(from: untrustedAssetJSON)
        XCTAssertNotNil(parsed)
        XCTAssertNil(parsed?.dmgDownloadURL)
    }

    func testExtractExpectedSHA256EdgeCases() {
        XCTAssertNil(GitHubReleaseParser.extractExpectedSHA256(from: ""))
        XCTAssertNil(GitHubReleaseParser.extractExpectedSHA256(from: "SHA-256: not-a-valid-hash"))
        let valid = "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        XCTAssertEqual(
            GitHubReleaseParser.extractExpectedSHA256(from: "SHA256: `\(valid)`"),
            valid
        )
    }

    func testExtractExpectedSHA256PrefersMatchingAssetLine() throws {
        let x86Hash = "1111111111111111111111111111111111111111111111111111111111111111"
        let armHash = "2222222222222222222222222222222222222222222222222222222222222222"
        let body = """
        - **SHA-256 (`WinInMac-x86_64.dmg`)**: `\(x86Hash)`
        - **SHA-256 (`WinInMac-arm64.dmg`)**: `\(armHash)`
        """

        XCTAssertEqual(
            GitHubReleaseParser.extractExpectedSHA256(from: body, preferredAssetName: "WinInMac-arm64.dmg"),
            armHash
        )
        XCTAssertEqual(
            GitHubReleaseParser.extractExpectedSHA256(from: body, preferredAssetName: "WinInMac-other.dmg"),
            x86Hash
        )

        let json = """
        {
          "tag_name": "v0.1.5",
          "name": "WinInMac v0.1.5",
          "body": \(String(data: try JSONEncoder().encode(body), encoding: .utf8)!),
          "html_url": "https://github.com/PaddyDu/WinInMac/releases/tag/v0.1.5",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "WinInMac-arm64.dmg",
              "size": 6700000,
              "browser_download_url": "https://github.com/PaddyDu/WinInMac/releases/download/v0.1.5/WinInMac-arm64.dmg"
            }
          ]
        }
        """.data(using: .utf8)!
        let parsed = try GitHubReleaseParser.parseRelease(from: json)
        XCTAssertEqual(parsed?.expectedSHA256, armHash)
    }

    @MainActor
    func testPerformUpdateTerminationDismissesSheetsAndSchedulesOffMainFallbackExit() {
        final class LockedEvents: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ item: String) {
                lock.lock()
                items.append(item)
                lock.unlock()
            }
            func snapshot() -> [String] {
                lock.lock()
                let copy = items
                lock.unlock()
                return copy
            }
        }

        let events = LockedEvents()
        let fallbackSemaphore = DispatchSemaphore(value: 0)

        AppUpdateManager.performUpdateTermination(
            stopIPC: { events.append("stopIPC") },
            dismissAttachedSheets: { events.append("dismissSheets") },
            requestGracefulTerminate: { events.append("terminate") },
            forceExit: {
                XCTAssertFalse(Thread.isMainThread)
                events.append("forceExit")
                fallbackSemaphore.signal()
            },
            fallbackDelay: 0.05
        )

        XCTAssertEqual(events.snapshot(), ["stopIPC", "dismissSheets", "terminate"])
        // Block the main thread synchronously to prove fallback exit fires even if the main run loop is stalled.
        XCTAssertEqual(fallbackSemaphore.wait(timeout: .now() + 1.0), .success)
        XCTAssertEqual(events.snapshot(), ["stopIPC", "dismissSheets", "terminate", "forceExit"])
    }
}
