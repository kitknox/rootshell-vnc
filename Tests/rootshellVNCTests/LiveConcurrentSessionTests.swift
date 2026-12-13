import XCTest
import rootshellVNC

/// Opt in on a Mac with a free High Performance slot. The second viewer
/// requests a virtual display on retry. Neither viewer sends input.
@MainActor
final class LiveConcurrentSessionTests: XCTestCase {
    func testSecondViewerUsesStandard() async throws {
        let env = ProcessInfo.processInfo.environment
        guard env["VNC_TEST_CONCURRENT"] == "1",
              let host = env["VNC_TEST_HOST"], let password = env["VNC_TEST_PASSWORD"] else {
            throw XCTSkip("Set VNC_TEST_CONCURRENT=1 and VNC credentials")
        }
        let credentials = VNCCredentials(
            host: host, port: UInt16(env["VNC_TEST_PORT"] ?? "") ?? 5900,
            password: password, username: env["VNC_TEST_USERNAME"])
        var config = VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .remoteDisplay,
            enableRemoteAudio: false,
            reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0))
        let first = VNCSession(configuration: config)
        let second = VNCSession(configuration: config)
        defer {
            second.disconnect()
            first.disconnect()
        }

        try await first.connect(credentials: credentials)
        try await waitForPicture(first, mode: .adaptive)
        XCTAssertTrue(first.isHighPerformanceMode)

        try await second.connect(credentials: credentials)
        try await waitForPicture(second, mode: .standard)
        checkFallback()

        // Explicitly retry High Performance as the HUD does. An earlier
        // fallback should not prevent this attempt from using Standard again.
        config.highPerformanceBandwidth = .constrained
        config.displaySizingMode = .matchClient
        config.fixedVirtualDisplayPointSize = CGSize(width: 1280, height: 800)
        let previous = try XCTUnwrap(second.currentImage)
        XCTAssertTrue(second.reconnect(with: config))
        try await waitForPicture(second, mode: .standard, replacing: previous)
        checkFallback()
        XCTAssertEqual(second.configuration.fixedVirtualDisplayPointSize, config.fixedVirtualDisplayPointSize)

        func checkFallback() {
            XCTAssertTrue(first.isHighPerformanceMode)
            XCTAssertTrue(first.connectionState.isConnected)
            XCTAssertFalse(second.isHighPerformanceMode)
            XCTAssertEqual(second.highPerformanceFallbackReason, "High Performance is already in use on this Mac")
            XCTAssertEqual(second.configuration.highPerformanceBandwidth, config.highPerformanceBandwidth)
            XCTAssertEqual(second.configuration.displaySizingMode, config.displaySizingMode)
            XCTAssertEqual(second.configuration.videoQualityMode, .standard)
        }
    }

    private func waitForPicture(
        _ viewer: VNCSession, mode: VNCConfiguration.VideoQualityMode,
        replacing previous: CGImage? = nil
    ) async throws {
        // A reconnect can retain the previous frame until the next picture.
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(200))
            if viewer.connectionState.isConnected, viewer.configuration.videoQualityMode == mode,
               viewer.isPresentingPicture {
                // The Mac may keep the existing display while another viewer
                // owns it. Require new pixels even if the size is unchanged.
                if mode == .adaptive { return }
                if let image = viewer.currentImage, image !== previous { return }
            }
            if viewer.connectionState.canConnect { break }
        }
        XCTFail("No picture in state \(viewer.connectionState)")
    }
}
