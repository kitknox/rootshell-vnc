import Foundation
import RFBProtocol
import XCTest
@testable import RFBTransport
@testable import rootshellVNC

/// Pausing a High Performance session, against scripted Macs with real video.
final class VNCSessionMediaPauseTests: XCTestCase {
    /// Hands out a new Mac for every connection.
    private final class Macs: @unchecked Sendable {
        private let lock = NSLock()
        private var dialed: [ScriptedHighPerformanceMac] = []

        var all: [ScriptedHighPerformanceMac] { lock.withLock { dialed } }

        func dial() async -> ScriptedRFBConnection {
            let mac = await ScriptedHighPerformanceMac()
            lock.withLock { dialed.append(mac) }
            return mac.connection
        }
    }

    private let macs = Macs()

    @MainActor
    private func connect(
        pauses: Bool = true,
        sizing: VNCConfiguration.DisplaySizingMode = .remoteDisplay,
        playsSound: Bool = true,
        reconnects: Bool = true
    ) async throws -> VNCSession {
        var configuration = VNCConfiguration(
            videoQualityMode: .adaptive,
            displaySizingMode: sizing,
            enableRemoteAudio: playsSound,
            reconnectionPolicy: VNCReconnectionPolicy(
                isEnabled: reconnects, maximumAttempts: 3, initialDelay: 0, jitter: 0),
            transportProvider: { [macs] _, _ in await macs.dial() },
            datagramProvider: { [macs] _, remotePort, _ in
                try macs.all.last?.openMediaSocket(port: remotePort) ?? -1
            })
        configuration.pausesHighPerformanceMedia = pauses
        let viewer = VNCSession(configuration: configuration)
        try await viewer.connect(credentials: VNCCredentials(
            host: "scripted-mac.test", password: "password"))
        return viewer
    }

    @MainActor
    private func waitUntil(
        seconds: Int = 5, _ condition: () async -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(seconds))
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// Finish the open negotiation, or start one, and show a picture.
    @MainActor
    private func showPicture(
        from mac: ScriptedHighPerformanceMac,
        answering configuration: ScriptedHighPerformanceMac.MediaConfiguration? = nil
    ) async throws {
        var answered = configuration
        if answered == nil { answered = try await mac.sendMediaMessageOne() }
        try await mac.sendMediaMessageTwo()
        try mac.sendPicture(try XCTUnwrap(answered))
    }

    @MainActor
    private func pauses(_ viewer: VNCSession) async -> Bool {
        await waitUntil { await viewer.setPictureUpdatesPaused(true) }
    }

    @MainActor
    func testAPauseStopsTheStreamAndAResumeShowsANewPicture() async throws {
        let viewer = try await connect()
        defer { viewer.disconnect() }
        let mac = try XCTUnwrap(macs.all.first)
        let configuration = try await mac.sendMediaMessageOne()
        let isEarly = await viewer.setPictureUpdatesPaused(true)
        XCTAssertFalse(isEarly, "Nothing has decoded yet")
        try await showPicture(from: mac, answering: configuration)
        viewer.isPictureInPictureActive = true
        let hasPicture = await waitUntil { viewer.isPresentingPicture }
        XCTAssertTrue(hasPicture)
        viewer.noteMediaBootstrapHealthy()
        let isSeen = await viewer.setPictureUpdatesPaused(true)
        XCTAssertFalse(isSeen, "Picture in Picture shows it")
        viewer.isPictureInPictureActive = false

        for cycle in 1...2 {
            let isPaused = await pauses(viewer)
            XCTAssertTrue(isPaused, "cycle \(cycle)")
            await mac.sendMediaError()
            let isStillPaused = await viewer.setPictureUpdatesPaused(true)
            XCTAssertTrue(isStillPaused)
            let stopped = await mac.mediaConfigurations()
            XCTAssertEqual(stopped.count, 2 * cycle)
            XCTAssertEqual(stopped.last?.videoOffers.count, 0)

            let isResumed = await viewer.setPictureUpdatesPaused(false)
            XCTAssertTrue(isResumed)
            let resumed = await mac.mediaConfigurations(count: 2 * cycle + 1)
            let answered = try XCTUnwrap(resumed.last)
            XCTAssertEqual(answered.videoOffers.count, 1)
            if cycle == 1 {
                // The picture overtakes the Mac's answer.
                let before = await viewer.currentStatistics()?.framesDecoded ?? 0
                try mac.sendPicture(answered)
                let hasDecoded = await waitUntil {
                    await viewer.currentStatistics()?.framesDecoded ?? 0 > before
                }
                XCTAssertTrue(hasDecoded)
                try await Task.sleep(for: .milliseconds(300))
                let pause = await viewer.activeTransport?.appleMediaPause
                XCTAssertEqual(pause, .resuming)
                try await mac.sendMediaMessageTwo()
            } else {
                // The Mac's display wakes: the first stream has no picture,
                // and the Mac offers another.
                try await mac.sendMediaMessageTwo()
                try await showPicture(from: mac)
            }
        }
        // The last resume ends only when its picture decodes.
        let isOver = await waitUntil {
            await viewer.activeTransport?.appleMediaPause == .off
        }
        XCTAssertTrue(isOver)
        XCTAssertEqual(macs.all.count, 1, "The connection stays")
    }

    /// The first resumed stream of a Mac whose display slept has no picture.
    /// The second comes when the display is awake, which can take seconds.
    @MainActor
    func testAResumeWaitsForTheDisplayToWake() async throws {
        let viewer = try await connect(sizing: .matchClient, playsSound: false)
        defer { viewer.disconnect() }
        let mac = try XCTUnwrap(macs.all.first)
        try await showPicture(from: mac)
        let isPaused = await pauses(viewer)
        XCTAssertTrue(isPaused)
        await mac.sendMediaError()
        let before = await mac.displayRequests().count
        _ = try await viewer.activeTransport?.requestRemoteDisplaySize(
            pixelWidth: 2384, pixelHeight: 1456, pointWidth: 1192, pointHeight: 728)
        await viewer.setPictureUpdatesPaused(false)
        try await mac.sendMediaMessageTwo()

        // Without a pause, three seconds without video mean a reconnect.
        try await Task.sleep(for: .seconds(5))
        XCTAssertEqual(macs.all.count, 1)
        let waiting = await mac.displayRequests().count
        XCTAssertEqual(waiting, before)
        let answered = try await mac.sendMediaMessageOne()
        try await mac.sendMediaMessageTwo()
        let isAnswered = await waitUntil {
            await viewer.activeTransport?.appleMediaRequests.pending.isEmpty == true
        }
        XCTAssertTrue(isAnswered)
        try await Task.sleep(for: .milliseconds(300))
        let stillWaiting = await mac.displayRequests().count
        XCTAssertEqual(stillWaiting, before, "Nothing has decoded yet")
        try mac.sendPicture(answered)
        let requests = await mac.displayRequests(count: before + 1)
        XCTAssertEqual(requests.count, before + 1)
    }

    /// The tab becomes visible while an unrelated write is ahead of the stop.
    @MainActor
    func testResumeWithdrawsAQueuedStop() async throws {
        let viewer = try await connect()
        defer { viewer.disconnect() }
        let mac = try XCTUnwrap(macs.all.first)
        let transport = try XCTUnwrap(viewer.activeTransport)
        try await showPicture(from: mac)
        let ready = await waitUntil {
            await transport.appleMediaRequests.pending.isEmpty && viewer.isPresentingPicture
        }
        XCTAssertTrue(ready)
        viewer.noteMediaBootstrapHealthy()

        await mac.connection.holdSends(startingWith: 3) // FramebufferUpdateRequest
        let write = Task { try await transport.requestFramebufferUpdate(incremental: true) }
        let held = await waitUntil { await mac.connection.heldSendCount == 1 }
        XCTAssertTrue(held)
        let pause = Task { await viewer.setPictureUpdatesPaused(true) }
        let queued = await waitUntil { await transport.queuedControlSendCount == 1 }
        XCTAssertTrue(queued)
        var resumed: Bool?
        let resume = Task { resumed = await viewer.setPictureUpdatesPaused(false) }
        let completed = await waitUntil { resumed != nil }
        await mac.connection.releaseSends()
        guard completed else {
            resume.cancel()
            return XCTFail("Resume waited for the writer instead of withdrawing the queued stop")
        }
        try await write.value
        let stopped = await pause.value
        XCTAssertEqual(resumed, true)
        XCTAssertFalse(stopped)
        let state = await transport.appleMediaPause
        XCTAssertEqual(state, .off)
        let configurations = await mac.mediaConfigurations()
        XCTAssertEqual(configurations.map(\.videoOffers.count), [1])
        let canPauseAgain = await viewer.setPictureUpdatesPaused(true)
        XCTAssertTrue(canPauseAgain)
    }

    /// A reply can arrive before the client's send completes. The caller
    /// must still know to resume and release any offers held by the transport.
    @MainActor
    func testIgnoredStopBeforeSendReturnsStillRequiresResume() async throws {
        let viewer = try await connect()
        defer { viewer.disconnect() }
        let mac = try XCTUnwrap(macs.all.first)
        let transport = try XCTUnwrap(viewer.activeTransport)
        try await showPicture(from: mac)
        let ready = await waitUntil {
            await transport.appleMediaRequests.pending.isEmpty && viewer.isPresentingPicture
        }
        XCTAssertTrue(ready)
        viewer.noteMediaBootstrapHealthy()
        await mac.connection.holdSends(startingWith: 0x1c) // Media configuration
        let pause = Task { await viewer.setPictureUpdatesPaused(true) }
        let held = await waitUntil { await mac.connection.heldSendCount == 1 }
        XCTAssertTrue(held)
        do {
            try await mac.sendMediaMessageTwo()
        } catch {
            await mac.connection.releaseSends()
            throw error
        }
        let ignored = await waitUntil { await transport.appleMediaIgnoredStop }
        await mac.connection.releaseSends()
        XCTAssertTrue(ignored)
        let needsResume = await pause.value
        XCTAssertTrue(needsResume)
        XCTAssertTrue(viewer.hasGivenUpPausingMedia)
        let stillPaused = await viewer.setPictureUpdatesPaused(true)
        XCTAssertTrue(stillPaused)

        await mac.offerMedia(hdr: true)
        let heldOffer = await waitUntil { await transport.heldAppleMediaMessageOne != nil }
        XCTAssertTrue(heldOffer)
        let resumed = await viewer.setPictureUpdatesPaused(false)
        XCTAssertTrue(resumed)
        let configurations = await mac.mediaConfigurations()
        XCTAssertEqual(configurations.map(\.videoOffers.count), [1, 0, 1])
        XCTAssertEqual(try configurations.last?.hdrModeBitmap(ofStream: 0), 9)
        try await showPicture(from: mac, answering: configurations.last)
        let active = await waitUntil { await transport.appleMediaPause == .off }
        XCTAssertTrue(active)
        let pausedAgain = await viewer.setPictureUpdatesPaused(true)
        XCTAssertFalse(pausedAgain)
    }

    @MainActor
    func testOverlappingResumesShareTheWriteResult() async throws {
        let cases = [(false, false), (false, true), (true, false), (true, true)]
        for (failWrite, interveningPause) in cases {
            let viewer = try await connect()
            defer { viewer.disconnect() }
            let mac = try XCTUnwrap(macs.all.last)
            try await showPicture(from: mac)
            let paused = await pauses(viewer)
            XCTAssertTrue(paused)
            await mac.sendMediaError()
            await mac.connection.holdSends(startingWith: 2) // SetEncodings
            let first = Task { await viewer.setPictureUpdatesPaused(false) }
            let held = await waitUntil { await mac.connection.heldSendCount == 1 }
            XCTAssertTrue(held)
            if interveningPause {
                // A rejected pause must not detach callers from the resume
                // whose SetEncodings write is still in progress.
                var accepted: Bool?
                let pause = Task { accepted = await viewer.setPictureUpdatesPaused(true) }
                guard await waitUntil({ accepted != nil }) else {
                    await mac.connection.releaseSends()
                    pause.cancel()
                    return XCTFail("Pause waited for the held resume write")
                }
                XCTAssertEqual(accepted, false)
            }
            var secondStarted = false
            let second = Task {
                secondStarted = true
                return await viewer.setPictureUpdatesPaused(false)
            }
            let overlapping = await waitUntil { secondStarted }
            if failWrite { await mac.connection.failNextSend() }
            await mac.connection.releaseSends()
            XCTAssertTrue(overlapping)
            let results = await [first.value, second.value]
            XCTAssertEqual(results, [!failWrite, !failWrite])
            if !failWrite {
                let awaitingReply = await viewer.setPictureUpdatesPaused(false)
                XCTAssertTrue(awaitingReply)
            }
            let configurations = await mac.mediaConfigurations()
            XCTAssertEqual(configurations.map(\.videoOffers.count), failWrite ? [1, 0] : [1, 0, 1])
            if !failWrite {
                try await showPicture(from: mac, answering: configurations.last)
                let active = await waitUntil { await viewer.activeTransport?.appleMediaPause == .off }
                XCTAssertTrue(active)
            }
        }
    }

    /// An offer replaces the decoder even while the viewer is hidden. No
    /// picture is expected until an explicit resume starts a new generation.
    @MainActor
    func testReplacementOfferWhileStoppedWaitsForExplicitResume() async throws {
        let viewer = try await connect()
        defer { viewer.disconnect() }
        let mac = try XCTUnwrap(macs.all.first)
        try await showPicture(from: mac)
        let transport = try XCTUnwrap(viewer.activeTransport)
        for generation in 1...2 as ClosedRange<UInt64> {
            let paused = await pauses(viewer)
            XCTAssertTrue(paused)
            await mac.sendMediaError()
            let manager = try XCTUnwrap(viewer.videoStreamManager)
            let stream = manager.decodeProgress.streamGeneration
            await mac.offerStream()
            let replaced = await waitUntil {
                manager.decodeProgress.streamGeneration != stream
                    && manager.currentMediaGeneration == generation
            }
            XCTAssertTrue(replaced)
            // Cover startup FIR attempts and the entire resume timeout.
            try await Task.sleep(for: .seconds(generation == 1 ? 6 : 11))
            XCTAssertEqual(mac.takeKeyframeRequests(), [])
            XCTAssertTrue(viewer.activeTransport === transport)
            XCTAssertFalse(viewer.hasGivenUpPausingMedia)
            let state = await transport.appleMediaPause
            XCTAssertEqual(state, .stopped)
            let resumed = await viewer.setPictureUpdatesPaused(false)
            guard resumed else { return XCTFail("Could not resume generation \(generation)") }
            let configurations = await mac.mediaConfigurations()
            let answer = try XCTUnwrap(configurations.last)
            try await showPicture(from: mac, answering: answer)
            let active = await waitUntil { await transport.appleMediaPause == .off }
            XCTAssertTrue(active)
        }
        XCTAssertEqual(macs.all.count, 1)
    }

    /// The replacement decoder starts at the same media generation. Only
    /// its watchdog can see the new picture in its own decoded band tracker.
    @MainActor
    func testReplacedResumeDoesNotReconnectAHealthyStream() async throws {
        let viewer = try await connect()
        defer { viewer.disconnect() }
        let mac = try XCTUnwrap(macs.all.first)
        try await showPicture(from: mac)
        let paused = await pauses(viewer)
        XCTAssertTrue(paused)
        await mac.sendMediaError()
        let resumed = await viewer.setPictureUpdatesPaused(false)
        XCTAssertTrue(resumed)
        let configurations = await mac.mediaConfigurations()
        try await mac.sendMediaMessageTwo()
        let manager = try XCTUnwrap(viewer.videoStreamManager)
        let awaitingPicture = await waitUntil {
            await viewer.activeTransport?.appleMediaPause == .awaitingPicture
                && manager.currentMediaGeneration == 2
        }
        XCTAssertTrue(awaitingPicture)
        let stream = manager.decodeProgress.streamGeneration
        await mac.offerStream()
        let replaced = await waitUntil {
            manager.decodeProgress.streamGeneration != stream && manager.currentMediaGeneration == 2
        }
        XCTAssertTrue(replaced)
        try mac.sendPicture(try XCTUnwrap(configurations.last))
        let healthy = await waitUntil { await viewer.activeTransport?.appleMediaPause == .off }
        XCTAssertTrue(healthy)
        // Allow the retired watchdog's entire FIR and reconnect window to pass.
        try await Task.sleep(for: .seconds(11))
        XCTAssertEqual(mac.takeKeyframeRequests(), [])
        XCTAssertEqual(macs.all.count, 1)
        XCTAssertFalse(viewer.hasGivenUpPausingMedia)
    }

    /// The picture overtakes a control reply that never comes. A pending
    /// display change must not leave the connection stuck in resume forever.
    @MainActor
    func testDecodedResumeWithoutAnAnswerReconnects() async throws {
        let viewer = try await connect(sizing: .matchClient, playsSound: false)
        defer { viewer.disconnect() }
        let mac = try XCTUnwrap(macs.all.first)
        try await showPicture(from: mac)
        let paused = await pauses(viewer)
        XCTAssertTrue(paused)
        await mac.sendMediaError()
        let count = await mac.displayRequests().count
        _ = try await viewer.activeTransport?.requestRemoteDisplaySize(
            pixelWidth: 2384, pixelHeight: 1456, pointWidth: 1192, pointHeight: 728)
        let resumed = await viewer.setPictureUpdatesPaused(false)
        XCTAssertTrue(resumed)
        let configurations = await mac.mediaConfigurations()
        let before = await viewer.currentStatistics()?.framesDecoded ?? 0
        try mac.sendPicture(try XCTUnwrap(configurations.last))
        let decoded = await waitUntil {
            await viewer.currentStatistics()?.framesDecoded ?? 0 > before
        }
        XCTAssertTrue(decoded)
        let recovered = await waitUntil(seconds: 20) {
            macs.all.count == 2 && viewer.connectionState.isConnected
        }
        XCTAssertTrue(recovered)
        let sent = await mac.displayRequests().count
        XCTAssertEqual(sent, count, "Do not resize an unacknowledged stream")
        XCTAssertTrue(viewer.hasGivenUpPausingMedia)
        let tiles = await viewer.activeTransport?.currentAppleMediaTilesPerFrame
        XCTAssertEqual(tiles, 1)
    }

    /// A Mac offers its stream twice at the start. The second offer replaces
    /// the decoder, so the first one's watchdog never sees a picture.
    @MainActor
    func testAReplacedStreamOfferRequestsNoKeyframes() async throws {
        let viewer = try await connect()
        defer { viewer.disconnect() }
        let mac = try XCTUnwrap(macs.all.first)
        let configuration = try await mac.sendMediaMessageOne()
        await mac.offerStream()
        try await mac.sendMediaMessageTwo()
        let isAnswered = await waitUntil {
            await viewer.activeTransport?.appleMediaRequests.pending.isEmpty == true
        }
        XCTAssertTrue(isAnswered)
        try mac.sendPicture(configuration)
        let hasPicture = await waitUntil {
            await viewer.currentStatistics()?.framesDecoded ?? 0 > 0
        }
        XCTAssertTrue(hasPicture)
        try await Task.sleep(for: .seconds(4))
        XCTAssertEqual(mac.takeKeyframeRequests(), [])
        XCTAssertEqual(macs.all.count, 1)
    }

    @MainActor
    func testSessionsThatMustNotPauseKeepStreaming() async throws {
        let sessions: [(String, connect: () async throws -> VNCSession, mayPause: Bool)] = [
            ("ordinary", { try await self.connect() }, true),
            ("switched off", { try await self.connect(pauses: false) }, false),
            ("plays sound", { try await self.connect(sizing: .matchClient) }, false),
            ("silent", { try await self.connect(sizing: .matchClient, playsSound: false) }, true),
            ("cannot reconnect", { try await self.connect(reconnects: false) }, false),
        ]
        for (name, connect, mayPause) in sessions {
            let viewer = try await connect()
            defer { viewer.disconnect() }
            let mac = try XCTUnwrap(macs.all.last)
            try await showPicture(from: mac)
            let isStreaming = await waitUntil {
                await viewer.activeTransport?.videoSourceCount == 1 && viewer.isHighPerformanceMode
            }
            XCTAssertTrue(isStreaming, name)
            viewer.noteMediaBootstrapHealthy()
            // The first attempts can come before the Mac's answer.
            let isPaused = await waitUntil(seconds: mayPause ? 5 : 1) {
                await viewer.setPictureUpdatesPaused(true)
            }
            XCTAssertEqual(isPaused, mayPause, name)
            let stops = await mac.mediaConfigurations().filter(\.videoOffers.isEmpty)
            XCTAssertEqual(stops.count, mayPause ? 1 : 0, name)
        }
    }

    /// A Mac or a router that drops paused connections must not cause an
    /// endless loop of reconnects.
    @MainActor
    func testTwoLostPausesInARowAreTheLast() async throws {
        let viewer = try await connect()
        defer { viewer.disconnect() }
        for connection in 1...3 {
            let mac = try XCTUnwrap(macs.all.last)
            try await showPicture(from: mac)
            let isPaused = await pauses(viewer)
            XCTAssertTrue(isPaused, "connection \(connection)")
            if connection == 2 {
                // A pause that ends well forgives the loss before it.
                await mac.sendMediaError()
                await viewer.setPictureUpdatesPaused(false)
                try await showPicture(from: mac, answering: await mac.mediaConfigurations().last)
                let isPausedAgain = await pauses(viewer)
                XCTAssertTrue(isPausedAgain)
            }
            XCTAssertFalse(viewer.hasGivenUpPausingMedia, "connection \(connection)")
            await mac.connection.finishServerStream()
            let isBack = await waitUntil {
                macs.all.count == connection + 1 && viewer.connectionState.isConnected
            }
            XCTAssertTrue(isBack)
        }
        XCTAssertTrue(viewer.hasGivenUpPausingMedia)
        XCTAssertEqual(macs.all.count, 4)
    }

    /// Only the resume tells: afterwards a new connection would try again.
    @MainActor
    func testAMacThatIgnoresAStopIsNotStoppedAgain() async throws {
        let viewer = try await connect()
        defer { viewer.disconnect() }
        let mac = try XCTUnwrap(macs.all.first)
        try await showPicture(from: mac)
        let isPaused = await pauses(viewer)
        XCTAssertTrue(isPaused)
        try await mac.sendMediaMessageTwo()
        await viewer.setPictureUpdatesPaused(false)
        try await showPicture(from: mac, answering: await mac.mediaConfigurations().last)
        let hasGivenUp = await waitUntil { viewer.hasGivenUpPausingMedia }
        XCTAssertTrue(hasGivenUp)
        let isPausedAgain = await waitUntil(seconds: 1) {
            await viewer.setPictureUpdatesPaused(true)
        }
        XCTAssertFalse(isPausedAgain)
        let stops = await mac.mediaConfigurations().filter(\.videoOffers.isEmpty)
        XCTAssertEqual(stops.count, 1)
    }

    /// The stream worked with this many tiles before the pause, so the new
    /// connection must not try others.
    @MainActor
    func testAResumeWithoutVideoReconnectsAsBefore() async throws {
        let viewer = try await connect()
        defer { viewer.disconnect() }
        try await showPicture(from: try XCTUnwrap(macs.all.first))
        let isPaused = await pauses(viewer)
        XCTAssertTrue(isPaused)
        await viewer.setPictureUpdatesPaused(false)
        let isBack = await waitUntil(seconds: 25) {
            macs.all.count == 2 && viewer.connectionState.isConnected
        }
        XCTAssertTrue(isBack)
        let tiles = await viewer.activeTransport?.currentAppleMediaTilesPerFrame
        XCTAssertEqual(tiles, 1)
        XCTAssertTrue(viewer.hasGivenUpPausingMedia)
    }
}
