import Foundation
import XCTest
@testable import RFBTransport
@testable import rootshellVNC

/// Opt in with VNC_TEST_MEDIA_PAUSE=1 and the usual VNC_TEST_HOST,
/// VNC_TEST_USERNAME and VNC_TEST_PASSWORD. Uses the existing display.
final class LiveMediaPauseTests: XCTestCase {
    @MainActor
    func testHighPerformancePauseAndResumeOnSameConnection() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["VNC_TEST_MEDIA_PAUSE"] == "1",
              let host = env["VNC_TEST_HOST"], !host.isEmpty,
              let password = env["VNC_TEST_PASSWORD"], !password.isEmpty else {
            throw XCTSkip("Set VNC_TEST_MEDIA_PAUSE=1 and live VNC credentials")
        }
        var configuration = VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .remoteDisplay,
            enableRemoteAudio: false, promptForLoginPasswordAtLoginWindow: false)
        configuration.pausesHighPerformanceMedia = true
        let viewer = VNCSession(configuration: configuration)
        defer { viewer.disconnect() }
        try await viewer.connect(credentials: VNCCredentials(
            host: host, port: UInt16(env["VNC_TEST_PORT"] ?? "5900") ?? 5900,
            password: password, username: env["VNC_TEST_USERNAME"]))
        let transport = try XCTUnwrap(viewer.activeTransport)
        let renderer = viewer.videoBandRenderer

        func waitFor(_ description: String, until ready: () async -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(20)
            while ContinuousClock.now < deadline {
                guard viewer.activeTransport === transport else {
                    XCTFail("Connection replaced while waiting for \(description)")
                    throw CancellationError()
                }
                if await ready() { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTFail("Timed out waiting for \(description)")
            throw CancellationError()
        }

        try await waitFor("High Performance picture") {
            viewer.isHighPerformanceMode && renderer.frameCommitCount > 0
        }
        for cycle in 1...3 {
            try await waitFor("a healthy stream to pause") {
                await viewer.setPictureUpdatesPaused(true)
            }
            try await waitFor("the stop reply") {
                await transport.appleMediaRequests.pending.isEmpty
            }
            let ignored = await transport.appleMediaIgnoredStop
            XCTAssertFalse(ignored)
            // Let packets and decoder callbacks already in flight drain.
            try await Task.sleep(for: .milliseconds(500))
            let stopped = await transport.statisticsSnapshot()
            XCTAssertGreaterThan(stopped.mediaPacketsReceived, 0)
            let commits = renderer.frameCommitCount
            try await Task.sleep(for: .seconds(2))
            let paused = await transport.statisticsSnapshot()
            XCTAssertEqual(paused.mediaPacketsReceived, stopped.mediaPacketsReceived)
            XCTAssertEqual(renderer.frameCommitCount, commits)

            let start = ContinuousClock.now
            let first = Task { await viewer.setPictureUpdatesPaused(false) }
            if cycle == 2 {
                let duplicate = await viewer.setPictureUpdatesPaused(false)
                XCTAssertTrue(duplicate)
            }
            let resumed = await first.value
            XCTAssertTrue(resumed)
            try await waitFor("a resumed picture") {
                await transport.appleMediaPause == .off && renderer.frameCommitCount > commits
            }
            let fresh = await transport.statisticsSnapshot()
            XCTAssertGreaterThan(fresh.mediaPacketsReceived, 0)
            XCTAssertFalse(viewer.hasGivenUpPausingMedia)
            print("Pause cycle \(cycle) stable at \(paused.mediaPacketsReceived) packets, "
                + "new frame on same connection in \(start.duration(to: .now))")
        }
    }
}
