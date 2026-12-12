import XCTest
import RFBTransport
@testable import rootshellVNC

/// Opt in with VNC_TEST_STREAM_RESOLUTION=original|half|automatic and the
/// usual VNC_TEST_HOST, VNC_TEST_USERNAME and VNC_TEST_PASSWORD. Use a Mac
/// with one physical Retina display and specify VNC_TEST_NATIVE_WIDTH in
/// pixels. Only this connection is rate limited (1.5 Mbps and 80 ms RTT).
/// VNC_TEST_MOVE_POINTER=1 also moves the pointer without clicking.
final class LiveStreamResolutionTests: XCTestCase {
    @MainActor
    func testStreamResolution() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env["VNC_TEST_STREAM_RESOLUTION"],
              let resolution = AppleStreamResolution(rawValue: raw),
              let width = Int(env["VNC_TEST_NATIVE_WIDTH"] ?? ""), width > 0,
              let host = env["VNC_TEST_HOST"], let password = env["VNC_TEST_PASSWORD"] else {
            throw XCTSkip("Set the test resolution, native width and VNC credentials")
        }
        let proxy = try LiveNetworkConditioningProxy(
            remoteHost: host, remotePort: UInt16(env["VNC_TEST_PORT"] ?? "") ?? 5900,
            conditions: LiveNetworkConditions(
                downstreamBytesPerSecond: Int(env["VNC_TEST_BYTES_PER_SECOND"] ?? "") ?? 187_500,
                upstreamBytesPerSecond: nil,
                oneWayDelayMilliseconds: 40, jitterMilliseconds: 0,
                lossPercent: 0, lossRecoveryMilliseconds: 0, seed: 42))
        defer { proxy.stop() }
        var config = VNCConfiguration(
            videoQualityMode: env["VNC_TEST_LOSSLESS"] == "1" ? .fullQuality : .standard,
            streamResolution: resolution,
            displaySizingMode: .remoteDisplay, enableRemoteAudio: false,
            reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0))
        if env["VNC_TEST_SERVER_CURSOR"] == "1" { config.cursorRendering = .server }
        let session = VNCSession(configuration: config)
        defer { session.disconnect() }
        let start = Date()
        try await session.connect(credentials: VNCCredentials(
            host: "127.0.0.1", port: proxy.localPort, password: password,
            username: env["VNC_TEST_USERNAME"]))
        let targetWidth = resolution == .original ? width : width / 2
        var lastWidth = 0
        while Date().timeIntervalSince(start) < 45 {
            try await Task.sleep(for: .milliseconds(50))
            guard let image = session.currentImage,
                  image.width != lastWidth,
                  LiveDisplaySelectionTests.containsNonBlackPixel(image) else { continue }
            lastWidth = image.width
            let bytes = await session.currentStatistics()?.transport.framebufferBytesReceived ?? 0
            print("STREAM \(raw) \(image.width)x\(image.height) bytes=\(bytes) "
                + "elapsed=\(Date().timeIntervalSince(start))")
            guard lastWidth == targetWidth else { continue }
            if env["VNC_TEST_MOVE_POINTER"] == "1" {
                for x in [image.width / 3, image.width / 2, image.width * 2 / 3] {
                    session.sendPointerEvent(
                        buttonMask: 0, x: UInt16(x), y: UInt16(image.height / 2))
                    try await Task.sleep(for: .milliseconds(600))
                }
            }
            XCTAssertEqual(image.height, session.framebufferHeight)
            break
        }
        XCTAssertEqual(lastWidth, targetWidth)
        XCTAssertEqual(lastWidth, session.framebufferWidth)
        XCTAssertEqual(session.presentedFramebufferSize.width, CGFloat(lastWidth))
    }
}
