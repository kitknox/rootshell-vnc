import CoreGraphics
import CoreImage
import CoreVideo
import RFBProtocol
import RFBRendering
import RFBTransport
import XCTest
@testable import rootshellVNC

/// Opt-in end-to-end probe for HDR on a client-sized virtual display.
///
///     VNC_TEST_VIRTUAL_DISPLAY_HDR=1 VNC_TEST_HOST=localhost \
///       VNC_TEST_USERNAME=... VNC_TEST_PASSWORD=... \
///       swift test --filter LiveVirtualDisplayHDRTests
///
/// `VNC_TEST_VIEW_SIZE=1512x982` picks the viewport in points (2× pixels).
/// `ROOTSHELL_VNC_TILES_PER_FRAME=4` makes the Mac send four tiles, which go
/// through the band compositor. `VNC_TEST_DISPLAY_COUNT=2` asks for two
/// virtual displays, which must refuse HDR like the low-bandwidth profile:
/// both show a first picture and stay SDR. `VNC_TEST_BANDWIDTH=constrained`
/// picks the low-bandwidth profile, which must refuse HDR.
final class LiveVirtualDisplayHDRTests: XCTestCase {
    @MainActor
    func testTogglingHDRChangesThePresentedFormat() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["VNC_TEST_VIRTUAL_DISPLAY_HDR"] == "1" else {
            throw XCTSkip("Set VNC_TEST_VIRTUAL_DISPLAY_HDR=1 to run the live HDR probe")
        }
        guard let host = environment["VNC_TEST_HOST"], !host.isEmpty,
              let password = environment["VNC_TEST_PASSWORD"], !password.isEmpty else {
            throw XCTSkip("Set VNC_TEST_HOST and VNC_TEST_PASSWORD")
        }
        let interesting = [
            "type-1 offered", "Decoded video format", "Generated Apple media screen",
            "virtual display", "Virtual display",
        ]
        VNCLogRelay.install(minimumLevel: .debug) { level, category, message in
            if environment["VNC_TEST_LOGS"] == "1"
                || interesting.contains(where: message.contains) {
                print("[\(level.name)] [\(category)] \(message)")
            }
        }
        defer { VNCLogRelay.install(sink: nil) }

        let viewSize: CGSize = {
            let parts = (environment["VNC_TEST_VIEW_SIZE"] ?? "1512x982")
                .split(separator: "x").compactMap { Double($0) }
            return parts.count == 2
                ? CGSize(width: parts[0], height: parts[1])
                : CGSize(width: 1512, height: 982)
        }()
        let displayCount = min(2, max(1, Int(environment["VNC_TEST_DISPLAY_COUNT"] ?? "1") ?? 1))
        let lowBandwidth = environment["VNC_TEST_BANDWIDTH"] == "constrained"
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive,
            highPerformanceBandwidth: lowBandwidth ? .constrained : .full,
            displaySizingMode: .matchClient,
            displayMode: displayCount == 2 ? .twoVirtualDisplays : .oneDisplay,
            enableRemoteAudio: false,
            reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0)))
        session.updateRemoteDisplaySize(viewSize: viewSize, displayScale: 2)

        var latestFrame: CVPixelBuffer?
        // What each display layer was last given, and from how many bands.
        var presented = Array(repeating: "none", count: displayCount)
        let renderers = [session.videoBandRenderer, session.secondaryVideoBandRenderer]
        for (index, renderer) in renderers.prefix(displayCount).enumerated() {
            renderer.onFrameCommitted = { [weak renderer] frame, _ in
                let text = DecodedFormatProbe.describe(frame)
                    + " bands=\(renderer?.lastCommitBandCount ?? 0)"
                if index == 0 { latestFrame = frame }
                guard text != presented[index] else { return }
                presented[index] = text
                print("HDR PROBE display \(index + 1) presented \(text)")
            }
        }

        try await session.connect(credentials: VNCCredentials(
            host: host,
            port: UInt16(environment["VNC_TEST_PORT"] ?? "5900") ?? 5900,
            password: password,
            username: environment["VNC_TEST_USERNAME"]))
        defer { session.disconnect() }

        func isHDR(_ text: String) -> Bool {
            text.contains("SMPTE_ST_2084_PQ") || text.contains("HLG")
        }
        func waitUntilEveryDisplay(
            _ label: String, timeout: TimeInterval = 25, _ matches: (String) -> Bool
        ) async throws -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if presented.allSatisfy(matches) { return true }
                try await Task.sleep(for: .milliseconds(100))
            }
            print("HDR PROBE timed out waiting for \(label); presented=\(presented)")
            return false
        }

        let firstPicture = try await waitUntilEveryDisplay("a first picture") { $0 != "none" }
        XCTAssertTrue(firstPicture)
        // The client-sized display replaces the first picture a moment later.
        try await Task.sleep(for: .seconds(6))
        print("HDR PROBE canRequest=\(session.canRequestVirtualDisplayHDR) presented=\(presented)")
        XCTAssertFalse(presented.contains(where: isHDR))
        if lowBandwidth || displayCount == 2 {
            // The Mac never answers a low-bandwidth HDR offer, and two virtual
            // displays are asked for once, in SDR.
            XCTAssertFalse(session.canRequestVirtualDisplayHDR)
            session.setVirtualDisplayHDR(true)
            XCTAssertFalse(session.isVirtualDisplayHDREnabled)
            let commits = session.videoBandRenderer.frameCommitCount
            try await Task.sleep(for: .seconds(4))
            XCTAssertFalse(presented.contains(where: isHDR))
            print("HDR PROBE stayed SDR (low bandwidth or two displays); frames since="
                + "\(session.videoBandRenderer.frameCommitCount - commits)")
            return
        }
        XCTAssertTrue(session.canRequestVirtualDisplayHDR)

        if let latestFrame { Self.printLightLevels("SDR", latestFrame) }
        session.setVirtualDisplayHDR(true)
        let hdr = try await waitUntilEveryDisplay("the HDR picture", isHDR)
        XCTAssertTrue(hdr, "The presented frame never became HDR: \(presented)")
        try await Task.sleep(for: .seconds(3))
        print("HDR PROBE with HDR on presented=\(presented)")
        if let latestFrame { Self.printLightLevels("HDR", latestFrame) }
        XCTAssertTrue(presented.allSatisfy(isHDR), "HDR did not stay: \(presented)")

        session.setVirtualDisplayHDR(false)
        let sdrAgain = try await waitUntilEveryDisplay("the SDR picture again") { !isHDR($0) }
        XCTAssertTrue(sdrAgain, "The presented frame stayed HDR: \(presented)")
        try await Task.sleep(for: .seconds(2))
        print("HDR PROBE with HDR off presented=\(presented)")
    }

    /// How bright a frame is once its transfer function is undone, in units
    /// of standard white (1.0), and the code values behind its brightest part.
    private static func printLightLevels(_ label: String, _ frame: CVPixelBuffer) {
        func percentiles(_ image: CIImage, context: CIContext, colorSpace: CGColorSpace?) -> [Float] {
            let small = image.samplingNearest()
                .transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
            let width = Int(small.extent.width), height = Int(small.extent.height)
            var bitmap = [Float](repeating: 0, count: width * height * 4)
            context.render(
                small, toBitmap: &bitmap, rowBytes: width * 16, bounds: small.extent,
                format: .RGBAf, colorSpace: colorSpace)
            var values = [Float]()
            values.reserveCapacity(width * height)
            for pixel in stride(from: 0, to: bitmap.count, by: 4) {
                values.append(
                    0.2126 * bitmap[pixel] + 0.7152 * bitmap[pixel + 1] + 0.0722 * bitmap[pixel + 2])
            }
            values.sort()
            return [0.5, 0.9, 0.99, 0.999, 1].map {
                values[min(values.count - 1, Int(Float(values.count) * $0))]
            }
        }
        let managed = CIContext(options: [.workingFormat: CIFormat.RGBAh])
        let linear = percentiles(
            CIImage(cvPixelBuffer: frame), context: managed,
            colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let raw = CIContext(options: [.workingFormat: CIFormat.RGBAh, .workingColorSpace: NSNull()])
        let codes = percentiles(
            CIImage(cvPixelBuffer: frame, options: [.colorSpace: NSNull()]), context: raw,
            colorSpace: nil)
        // SMPTE ST 2084: code value to nits.
        func pqNits(_ code: Float) -> Float {
            let m1: Float = 0.1593017578125, m2: Float = 78.84375
            let c1: Float = 0.8359375, c2: Float = 18.8515625, c3: Float = 18.6875
            let power = pow(max(code, 0), 1 / m2)
            return 10000 * pow(max(power - c1, 0) / (c2 - c3 * power), 1 / m1)
        }
        func text(_ values: [Float]) -> String {
            values.map { String(format: "%.3f", $0) }.joined(separator: " ")
        }
        print("HDR PROBE \(label) light p50/p90/p99/p99.9/max linear=\(text(linear)) "
            + "code=\(text(codes)) nitsIfPQ=\(text(codes.map(pqNits)))")
    }
}
