import CoreGraphics
import XCTest
@testable import rootshellVNC

/// Opt-in end-to-end coverage for `fixedVirtualDisplayPointSize` against a
/// real Mac: the fixed size is requested at connect with no viewport, a
/// change on the live session is applied, and 1x sizes the decoder cannot
/// carry at 2x are accepted.
///
///     VNC_TEST_FIXED_DISPLAY=1 VNC_TEST_HOST=... \
///       VNC_TEST_USERNAME=... VNC_TEST_PASSWORD=... \
///       swift test --filter LiveFixedVirtualDisplayTests
final class LiveFixedVirtualDisplayTests: XCTestCase {
    @MainActor
    func testFixedSizeWithoutViewportAndLiveChange() async throws {
        let credentials = try Self.credentials()
        for mode in Self.modes() {
            var configuration = VNCConfiguration(
                videoQualityMode: mode,
                displaySizingMode: .matchClient,
                displayCount: 1,
                enableRemoteAudio: false,
                reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0))
            configuration.fixedVirtualDisplayPointSize = CGSize(width: 1920, height: 1080)
            let session = VNCSession(configuration: configuration)
            // No updateRemoteDisplaySize: the host connects before presenting the view.
            try await session.connect(credentials: credentials)
            defer { session.disconnect() }

            try await Self.expect(session, mode: mode, width: 3840, height: 2160, step: "connect 1920x1080pt")

            session.configuration.fixedVirtualDisplayPointSize = CGSize(width: 1440, height: 900)
            try await Self.expect(session, mode: mode, width: 2880, height: 1800, step: "live 1440x900pt")
        }
    }

    @MainActor
    func testOneTimesSizesTooLargeForTwo() async throws {
        let credentials = try Self.credentials()
        for mode in Self.modes() {
            for size in [CGSize(width: 3200, height: 600), CGSize(width: 640, height: 2800)] {
                let expected = try XCTUnwrap(RemoteDisplaySize.fixed(pointSize: size))
                XCTAssertEqual(expected.pixelWidth, expected.pointWidth, "1x")
                var configuration = VNCConfiguration(
                    videoQualityMode: mode,
                    displaySizingMode: .matchClient,
                    displayCount: 1,
                    enableRemoteAudio: false,
                    reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0))
                configuration.fixedVirtualDisplayPointSize = size
                let session = VNCSession(configuration: configuration)
                try await session.connect(credentials: credentials)
                try await Self.expect(
                    session, mode: mode,
                    width: Int(expected.pixelWidth), height: Int(expected.pixelHeight),
                    step: "connect \(Int(size.width))x\(Int(size.height))pt 1x")
                session.disconnect()
                try await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Follow-up review cases: a change while suspended is sent on resume, a
    /// size withdrawn within the debounce is not sent, and a change during the
    /// handshake is applied once connected.
    @MainActor
    func testSuspendedWithdrawnAndHandshakeChanges() async throws {
        let credentials = try Self.credentials()
        for mode in Self.modes() {
            var configuration = VNCConfiguration(
                videoQualityMode: mode,
                displaySizingMode: .matchClient,
                displayCount: 1,
                enableRemoteAudio: false,
                reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0))
            configuration.fixedVirtualDisplayPointSize = CGSize(width: 1920, height: 1080)
            let session = VNCSession(configuration: configuration)

            // Change the size while connecting. Whether it lands before or after
            // the transport stages its request, the Mac must end at 1440x900.
            let connecting = Task { try await session.connect(credentials: credentials) }
            // The transport stages its request as soon as connecting starts;
            // ServerInit comes after the network handshake and login.
            let handshakeDeadline = Date().addingTimeInterval(10)
            while session.connectionState != .connecting, Date() < handshakeDeadline {
                try await Task.sleep(for: .milliseconds(2))
            }
            let delay = Int(ProcessInfo.processInfo.environment[
                "VNC_TEST_FIXED_DISPLAY_HANDSHAKE_DELAY_MS"] ?? "150") ?? 150
            try await Task.sleep(for: .milliseconds(delay))
            print(
                "FIXED DISPLAY PROBE mode=\(mode.rawValue) handshake change at "
                    + "state=\(session.connectionState) after \(delay)ms")
            session.configuration.fixedVirtualDisplayPointSize = CGSize(width: 1440, height: 900)
            try await connecting.value
            defer { session.disconnect() }
            try await Self.expect(session, mode: mode, width: 2880, height: 1800, step: "handshake change 1440x900pt")

            // Suspended: nothing is sent until resume.
            session.suspendsRemoteDisplaySizeUpdates = true
            session.configuration.fixedVirtualDisplayPointSize = CGSize(width: 1920, height: 1080)
            try await Task.sleep(for: .seconds(3))
            print("FIXED DISPLAY PROBE mode=\(mode.rawValue) suspended framebuffer=\(session.framebufferWidth)x\(session.framebufferHeight)")
            XCTAssertEqual(session.framebufferWidth, 2880, "no resize while suspended")
            session.suspendsRemoteDisplaySizeUpdates = false
            try await Self.expect(session, mode: mode, width: 3840, height: 2160, step: "resume 1920x1080pt")

            // Withdrawn inside the 120 ms debounce: the Mac keeps its size.
            session.configuration.fixedVirtualDisplayPointSize = CGSize(width: 1280, height: 720)
            session.configuration.fixedVirtualDisplayPointSize = nil
            try await Task.sleep(for: .seconds(4))
            print("FIXED DISPLAY PROBE mode=\(mode.rawValue) withdrawn framebuffer=\(session.framebufferWidth)x\(session.framebufferHeight)")
            XCTAssertEqual(session.framebufferWidth, 3840, "a withdrawn size is not sent")
            XCTAssertEqual(session.framebufferHeight, 2160)

            // The same size can be asked for again after it was withdrawn.
            session.configuration.fixedVirtualDisplayPointSize = CGSize(width: 1280, height: 720)
            try await Self.expect(session, mode: mode, width: 2560, height: 1440, step: "re-ask 1280x720pt")
        }
    }

    // MARK: - Support

    private static func credentials() throws -> VNCCredentials {
        let environment = ProcessInfo.processInfo.environment
        guard environment["VNC_TEST_FIXED_DISPLAY"] == "1" else {
            throw XCTSkip("Set VNC_TEST_FIXED_DISPLAY=1 to run the fixed virtual display probe")
        }
        guard let host = environment["VNC_TEST_HOST"], !host.isEmpty,
              let password = environment["VNC_TEST_PASSWORD"], !password.isEmpty else {
            throw XCTSkip("Set VNC_TEST_HOST and VNC_TEST_PASSWORD")
        }
        return VNCCredentials(
            host: host,
            port: UInt16(environment["VNC_TEST_PORT"] ?? "5900") ?? 5900,
            password: password,
            username: environment["VNC_TEST_USERNAME"])
    }

    /// VNC_TEST_FIXED_DISPLAY_MODES=adaptive,standard (default both).
    private static func modes() -> [VNCConfiguration.VideoQualityMode] {
        let raw = ProcessInfo.processInfo.environment["VNC_TEST_FIXED_DISPLAY_MODES"]
            ?? "adaptive,standard"
        return raw.split(separator: ",").compactMap {
            VNCConfiguration.VideoQualityMode(rawValue: String($0))
        }
    }

    /// Wait until the framebuffer takes the requested size and a frame of it
    /// is drawn.
    @MainActor
    private static func expect(
        _ session: VNCSession,
        mode: VNCConfiguration.VideoQualityMode,
        width: Int,
        height: Int,
        step: String
    ) async throws {
        let timeout = TimeInterval(
            ProcessInfo.processInfo.environment["VNC_TEST_FIXED_DISPLAY_TIMEOUT"] ?? "25") ?? 25
        let started = Date()
        let commitsBefore = session.videoBandRenderer.frameCommitCount
        var reached = false
        while Date().timeIntervalSince(started) < timeout {
            let sized = session.framebufferWidth == width && session.framebufferHeight == height
            let drawn = mode == .adaptive
                ? session.videoBandRenderer.frameCommitCount > commitsBefore
                : session.currentImage != nil
            if sized, drawn {
                reached = true
                break
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        print(
            "FIXED DISPLAY PROBE mode=\(mode.rawValue) step=\(step) "
                + "expected=\(width)x\(height) "
                + "framebuffer=\(session.framebufferWidth)x\(session.framebufferHeight) "
                + "regions=\(session.remoteDisplayRegions) "
                + "state=\(session.connectionState) "
                + "elapsed=\(String(format: "%.2f", Date().timeIntervalSince(started)))s")
        XCTAssertTrue(reached, "\(mode.rawValue) \(step): framebuffer did not reach \(width)x\(height)")
    }
}
