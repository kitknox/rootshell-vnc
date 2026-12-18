import Foundation
import RFBProtocol
import XCTest
@testable import RFBTransport
@testable import RFBRendering
@testable import rootshellVNC

/// Two virtual displays in High Performance, against a scripted Mac.
final class AppleTwoVirtualDisplaysSessionTests: XCTestCase {
    private static let left = AppleDisplayInfo(
        displayIndex: 10, originX: 0, originY: 0, width: 3840, height: 2160, flags: 0)
    private static let right = AppleDisplayInfo(
        displayIndex: 11, originX: 3840, originY: 0, width: 3840, height: 2160, flags: 0)

    private static let request = ClientMessage.appleDisplayConfiguration(
        AppleDisplayConfiguration(displays: AppleTwoVirtualDisplays.displays(
            pixelWidth: 3840, pixelHeight: 2160, pointWidth: 1920, pointHeight: 1080))
    ).serialize()

    private func connectedMac() async throws -> ScriptedHighPerformanceMac {
        let mac = await ScriptedHighPerformanceMac(displayCount: 2)
        try await mac.session.connect()
        return mac
    }

    /// Apple's order: the displays first, or the Mac offers one video stream.
    func testBothDisplaysAreAskedForBeforeSetEncodings() async throws {
        let mac = try await connectedMac()
        let sent = await mac.connection.sentBytes()
        let displays = try XCTUnwrap(sent.range(of: Self.request))
        let encodings = try XCTUnwrap(sent.range(of: ClientMessage
            .setEncodings(ScriptedHighPerformanceMac.encodings).serialize()))
        XCTAssertLessThan(displays.lowerBound, encodings.lowerBound)
        let requests = await mac.displayRequests()
        XCTAssertEqual(requests, [Self.request])
        await mac.session.disconnect()
    }

    func testTheAnswerOffersTwoVideoStreamsWithTheirOwnKeys() async throws {
        let mac = try await connectedMac()
        try await mac.announce([Self.left, Self.right])
        let configuration = try await mac.runMediaGeneration(displays: 2)
        XCTAssertEqual(configuration.videoOffers.count, 2)
        XCTAssertEqual(Set(configuration.videoKeys).count, 2)
        XCTAssertEqual(configuration.receiverFlags & 0x7, 0x7, "Apple's viewer sends 0x7")
        await mac.session.disconnect()
    }

    /// Video of each stream must reach its own display.
    func testEachStreamIsRoutedToItsDisplay() async throws {
        let mac = try await connectedMac()
        let routed = RoutedDisplays()
        await mac.session.setAppleMediaRoutedRTPSink { _, display in routed.add(display) }
        try await mac.announce([Self.left, Self.right])
        try await mac.runMediaGeneration(displays: 2)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while routed.values.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(Set(routed.values), [0, 1])
        await mac.session.disconnect()
    }

    private static func connectedMacWithVideoSources() async throws -> ScriptedHighPerformanceMac {
        let mac = await ScriptedHighPerformanceMac(displayCount: 2)
        try await mac.session.connect()
        try await mac.announce([Self.left, Self.right])
        try await mac.runMediaGeneration(displays: 2)
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while await mac.session.videoSourceCount < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let receivers = await mac.session.videoSourceReceiverIndexes
        XCTAssertEqual(receivers, [1, 2])
        return mac
    }

    func testForegroundRefreshRequestsBothVideoSockets() async throws {
        let mac = try await Self.connectedMacWithVideoSources()
        await mac.session.noteAppleMediaInterruption()
        await mac.session.requestVideoKeyframesForAllDisplays()
        XCTAssertEqual(mac.takeKeyframeRequests(), [0, 1])
        await mac.session.disconnect()
    }

    @MainActor
    func testSecondaryGateRetriesOnItsOwnSocketWithoutAnotherLossCallback() async throws {
        let mac = try await Self.connectedMacWithVideoSources()
        let primary = VideoStreamManager()
        let secondary = VideoStreamManager()
        for manager in [primary, secondary] {
            manager.irapGateEnabled = true
            manager.startStream(streamID: 1, width: 3840, height: 2160) { _, _ in }
        }
        defer {
            primary.stopStream()
            secondary.stopStream()
        }
        let viewer = VNCSession()
        _ = viewer.superviseVideoLoss(
            primary: primary, secondary: secondary, transport: mac.session)
        // Latch the gate without firing onLossDetected. Only the persistent
        // supervisor can request a picture, and the Mac never supplies one.
        secondary.installCompoundRecoveryGateForTesting(sources: [0x1002])
        XCTAssertTrue(secondary.hasGatedBands)
        XCTAssertFalse(primary.hasGatedBands)

        var requests: [Int] = []
        let retryDeadline = ContinuousClock.now.advanced(by: .seconds(8))
        while requests.count < 2, ContinuousClock.now < retryDeadline {
            try await Task.sleep(for: .milliseconds(50))
            requests.append(contentsOf: mac.takeKeyframeRequests())
        }
        XCTAssertEqual(requests, [1, 1])
        await mac.session.disconnect()
    }

    /// Apple's viewer never resizes two displays, and the Mac reset the
    /// connection when we did.
    func testResizeAndHDRSendNothingAndHDRIsNotOffered() async throws {
        let mac = try await connectedMac()
        try await mac.announce([Self.left, Self.right])
        try await mac.runMediaGeneration(displays: 2)
        _ = try await mac.session.requestRemoteDisplaySize(
            pixelWidth: 2560, pixelHeight: 1600, pointWidth: 1280, pointHeight: 800)
        // HDR is not offered: it would need the display request again.
        let supportsHDR = await mac.session.supportsVirtualDisplayHDR
        XCTAssertFalse(supportsHDR)
        let hdrSent = try await mac.session.setVirtualDisplayHDR(true)
        XCTAssertFalse(hdrSent)
        let hdrRequested = await mac.session.isVirtualDisplayHDRRequested
        XCTAssertFalse(hdrRequested, "HDR would claim to be on while the Mac stays SDR")
        // Longer than the delay of a display request that waits for video.
        try await Task.sleep(for: .milliseconds(500))
        let requests = await mac.displayRequests()
        XCTAssertEqual(requests, [Self.request])
        let settled = await mac.session.isAppleRemoteDisplayResizeSettled
        XCTAssertTrue(settled)
        await mac.session.disconnect()
    }

    /// The picture sizes follow the Mac, not the window.
    func testPictureSizesFollowTheMac() async throws {
        let mac = try await connectedMac()
        func sizes() async -> [[Int]]? {
            await mac.session.twoVirtualDisplayPixelSizes?.map { [$0.width, $0.height] }
        }
        var current = await sizes()
        XCTAssertEqual(current, [[3840, 2160], [3840, 2160]], "Before the Mac answers: as asked")

        // The user picks another resolution in System Settings on the Mac.
        try await mac.announce([
            AppleDisplayInfo(displayIndex: 10, originX: 0, originY: 0, width: 2880, height: 1800, flags: 0),
            AppleDisplayInfo(displayIndex: 11, originX: 2880, originY: 0, width: 3840, height: 2160, flags: 0),
        ])
        current = await sizes()
        XCTAssertEqual(current, [[2880, 1800], [3840, 2160]])
        await mac.session.disconnect()
    }

    /// The two sizes (pixels, then points) in the two records of a request.
    private func sizes(inRequest data: Data) -> [[UInt32]] {
        (0..<2).map { index in
            let mode = 12 + index * 184 + 156
            return (0..<4).map { field in
                (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(data[mode + field * 4 + $1]) }
            }
        }
    }

    /// A size the host staged before connecting is the size of both displays.
    func testASizeRequestedBeforeConnectingIsTheFirstRequest() async throws {
        let mac = await ScriptedHighPerformanceMac(displayCount: 2)
        _ = try await mac.session.requestRemoteDisplaySize(
            pixelWidth: 3024, pixelHeight: 1964, pointWidth: 1512, pointHeight: 982)
        try await mac.session.connect()
        let requests = await mac.displayRequests(count: 1)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(sizes(inRequest: try XCTUnwrap(requests.first)), [
            [3024, 1964, 1512, 982],
            [3024, 1964, 1512, 982],
        ])
        let pictureSizes = await mac.session.twoVirtualDisplayPixelSizes?.map { [$0.width, $0.height] }
        XCTAssertEqual(pictureSizes, [[3024, 1964], [3024, 1964]])

        // Asking again, for the same size or another, sends nothing.
        _ = try await mac.session.requestRemoteDisplaySize(
            pixelWidth: 3024, pixelHeight: 1964, pointWidth: 1512, pointHeight: 982)
        _ = try await mac.session.requestRemoteDisplaySize(
            pixelWidth: 2560, pixelHeight: 1600, pointWidth: 1280, pointHeight: 800)
        try await Task.sleep(for: .milliseconds(500))
        let later = await mac.displayRequests()
        XCTAssertEqual(later, requests)
        await mac.session.disconnect()
    }

    func testWithoutASizeTheRequestHasApplesDefault() async throws {
        let mac = try await connectedMac()
        let requests = await mac.displayRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(sizes(inRequest: try XCTUnwrap(requests.first)), [
            [3840, 2160, 1920, 1080],
            [3840, 2160, 1920, 1080],
        ])
        await mac.session.disconnect()
    }

    func testServerWithoutVirtualDisplaysIsNotAsked() async throws {
        let mac = await ScriptedHighPerformanceMac(displayCount: 2, serverCommands: [])
        try await mac.session.connect()
        let requests = await mac.displayRequests()
        let sizes = await mac.session.twoVirtualDisplayPixelSizes
        XCTAssertEqual(requests, [])
        XCTAssertNil(sizes)
        await mac.session.disconnect()
    }
}

private final class RoutedDisplays: @unchecked Sendable {
    private let lock = NSLock()
    private var displays: [Int] = []
    var values: [Int] { lock.withLock { displays } }
    func add(_ display: Int?) { lock.withLock { displays.append(display ?? -1) } }
}
