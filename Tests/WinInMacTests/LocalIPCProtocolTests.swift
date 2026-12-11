import AppKit
import XCTest
@testable import WinInMac

final class LocalIPCProtocolTests: XCTestCase {
    func testLocalIPCSocketRoundTrip() throws {
        let socketDir = "/tmp/wim-ipc-test-\(getpid())-\(UUID().uuidString.prefix(6))"
        let socketPath = "\(socketDir)/ipc.sock"
        try FileManager.default.createDirectory(atPath: socketDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: socketDir) }

        let server = LocalIPCServer(socketPath: socketPath)
        server.start()
        defer { server.stop() }

        // Give the accept loop a moment to start listening
        Thread.sleep(forTimeInterval: 0.08)

        let exp = expectation(description: "IPC round-trip")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let pingResp = try LocalIPCClient.send(IPCRequest(action: .ping), socketPath: socketPath, timeoutSeconds: 3)
                XCTAssertTrue(pingResp.ok)
                XCTAssertEqual(pingResp.pid, getpid())

                let listResp = try LocalIPCClient.send(IPCRequest(action: .listSessions), socketPath: socketPath, timeoutSeconds: 3)
                XCTAssertTrue(listResp.ok)
                XCTAssertNotNil(listResp.sessions)

                let badDisconnect = try LocalIPCClient.send(
                    IPCRequest(action: .disconnect, profileID: "not-a-uuid"),
                    socketPath: socketPath,
                    timeoutSeconds: 3
                )
                XCTAssertFalse(badDisconnect.ok)
                XCTAssertEqual(badDisconnect.errorCode, "bad_request")
            } catch {
                XCTFail("IPC round-trip failed: \(error)")
            }
            exp.fulfill()
        }
        wait(for: [exp], timeout: 5.0)
    }

    func testFramebufferImageEncoderProducesPNGAndScales() throws {
        let width = 32
        let height = 16
        let bytesPerRow = width * 4
        var raw = Data(count: height * bytesPerRow)
        raw.withUnsafeMutableBytes { buf in
            let ptr = buf.bindMemory(to: UInt8.self)
            for i in stride(from: 0, to: ptr.count, by: 4) {
                ptr[i] = 0xFF     // B
                ptr[i + 1] = 0x80 // G
                ptr[i + 2] = 0x10 // R
                ptr[i + 3] = 0xFF // X
            }
        }

        let full = try XCTUnwrap(FramebufferImageEncoder.encodePNG(
            fromBGRXData: raw,
            width: width,
            height: height,
            stride: bytesPerRow
        ))
        XCTAssertEqual(full.width, 32)
        XCTAssertEqual(full.height, 16)
        XCTAssertEqual(Array(full.pngData.prefix(8)), [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])

        let scaled = try XCTUnwrap(FramebufferImageEncoder.encodePNG(
            fromBGRXData: raw,
            width: width,
            height: height,
            stride: bytesPerRow,
            maxWidth: 16
        ))
        XCTAssertEqual(scaled.width, 16)
        XCTAssertEqual(scaled.height, 8)
        XCTAssertEqual(scaled.originalWidth, 32)
        XCTAssertEqual(scaled.originalHeight, 16)
    }

    func testLocalIPCVerifySafeDirectoryRejectsSymlink() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("wim-safedir-\(UUID().uuidString)", isDirectory: true)
        let realDir = base.appendingPathComponent("real", isDirectory: true)
        let linkDir = base.appendingPathComponent("link", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        XCTAssertTrue(LocalIPCWire.verifySafeDirectory(realDir.path))
        try FileManager.default.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        XCTAssertFalse(LocalIPCWire.verifySafeDirectory(linkDir.path))
    }
}
