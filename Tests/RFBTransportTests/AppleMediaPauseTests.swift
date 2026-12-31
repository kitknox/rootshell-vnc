import Foundation
import RFBProtocol
import XCTest
@testable import RFBTransport

/// Stopping and resuming the High Performance stream on a live connection,
/// against a scripted Mac.
final class AppleMediaPauseTests: XCTestCase {
    /// A Mac whose first video has arrived.
    private func streamingMac(
        displayCount: Int = 1,
        securityTypes: [SecurityType] = [.macAuthentication, .vncAuthentication]
    ) async throws -> ScriptedHighPerformanceMac {
        let mac = await ScriptedHighPerformanceMac(
            displayCount: displayCount, securityTypes: securityTypes)
        try await mac.session.connect()
        try await mac.runMediaGeneration(displays: displayCount)
        await assertStreaming(mac, displays: displayCount)
        return mac
    }

    /// Video comes over UDP and can overtake the Mac's answer. Both must be in.
    private func assertStreaming(
        _ mac: ScriptedHighPerformanceMac, displays: Int = 1, line: UInt = #line
    ) async {
        let isStreaming = await waitUntil {
            let isAnswered = await mac.session.appleMediaRequests.pending.isEmpty
            let sources = await mac.session.videoSourceCount
            return isAnswered && sources == displays
        }
        XCTAssertTrue(isStreaming, line: line)
    }

    /// The Mac accepts the stream, and the session has read that.
    private func accept(
        from mac: ScriptedHighPerformanceMac, line: UInt = #line
    ) async throws {
        try await mac.sendMediaMessageTwo()
        let isAnswered = await waitUntil { await mac.session.appleMediaRequests.pending.isEmpty }
        XCTAssertTrue(isAnswered, line: line)
    }

    /// Keep one write on its way, so that the next ones queue up behind it.
    private func holdAWrite(
        of mac: ScriptedHighPerformanceMac
    ) async -> Task<Void, Error> {
        await mac.connection.holdSends()
        let write = Task { try await mac.session.requestFramebufferUpdate(incremental: true) }
        let isHeld = await waitUntil { await mac.connection.heldSendCount == 1 }
        XCTAssertTrue(isHeld)
        return write
    }

    private func assertQueuedWrites(
        _ count: Int, on mac: ScriptedHighPerformanceMac, line: UInt = #line
    ) async {
        let isQueued = await waitUntil { await mac.session.queuedControlSendCount == count }
        XCTAssertTrue(isQueued, line: line)
    }

    private func waitUntil(_ condition: () async -> Bool) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// Long enough for the session to answer something it should not answer.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(200))
    }

    // MARK: - Stopping

    func testAStopOffersSoundButNoVideoAndIsSentOnce() async throws {
        let mac = try await streamingMac()
        try await mac.session.stopAppleMedia(generation: 1)
        try await mac.session.stopAppleMedia(generation: 1)
        let pause = await mac.session.appleMediaPause
        XCTAssertEqual(pause, .stopped)
        let configurations = await mac.mediaConfigurations()
        XCTAssertEqual(configurations.count, 2)
        // The Mac refuses a configuration without an audio offer.
        XCTAssertEqual(configurations.last?.hasAudioOffer, true)
        XCTAssertEqual(configurations.last?.videoOffers.count, 0)
        XCTAssertEqual(configurations.last?.receiverFlags, configurations.first?.receiverFlags)
        await mac.session.disconnect()
    }

    func testNothingIsStoppedBeforeTheMacAcceptsTheStream() async throws {
        let mac = await ScriptedHighPerformanceMac()
        try await mac.session.connect()
        try await mac.session.stopAppleMedia(generation: 1)
        _ = try await mac.sendMediaMessageOne()
        try await mac.session.stopAppleMedia(generation: 1)
        let pause = await mac.session.appleMediaPause
        XCTAssertEqual(pause, .off)
        let configurations = await mac.mediaConfigurations()
        XCTAssertEqual(configurations.count, 1)
        await mac.session.disconnect()
    }

    /// wayshare may answer with an error and go on sending.
    func testAServerThatIsNotAMacIsNotStopped() async throws {
        let mac = try await streamingMac(securityTypes: [.vncAuthentication])
        try await mac.session.stopAppleMedia(generation: 1)
        let pause = await mac.session.appleMediaPause
        XCTAssertEqual(pause, .off)
        await mac.session.disconnect()
    }

    func testTwoVirtualDisplaysAreNotStopped() async throws {
        let mac = try await streamingMac(displayCount: 2)
        try await mac.session.stopAppleMedia(generation: 1)
        let pause = await mac.session.appleMediaPause
        XCTAssertEqual(pause, .off)
        await mac.session.disconnect()
    }

    /// Another write can be on its way when the stop is asked for. What
    /// happens meanwhile decides whether the stop is sent.
    func testAnOfferThatOvertakesTheStopWins() async throws {
        let mac = try await streamingMac()
        let write = await holdAWrite(of: mac)
        let stop = Task { try await mac.session.stopAppleMedia(generation: 1) }
        await assertQueuedWrites(1, on: mac)
        await mac.offerMedia()
        await assertQueuedWrites(2, on: mac)
        await mac.connection.releaseSends()
        try await write.value
        _ = await stop.result
        let configurations = await mac.mediaConfigurations(count: 2)
        XCTAssertEqual(configurations.map(\.videoOffers.count), [1, 1])
        let pause = await mac.session.appleMediaPause
        XCTAssertEqual(pause, .off)
        await mac.session.disconnect()
    }

    /// Both calls find a running stream. The second one must not undo the
    /// first, or nothing would start the stream again.
    func testTwoStopsAtOnceStopOnce() async throws {
        let mac = try await streamingMac()
        let write = await holdAWrite(of: mac)
        let stops = (1...2).map { _ in
            Task { try await mac.session.stopAppleMedia(generation: 1) }
        }
        await assertQueuedWrites(2, on: mac)
        await mac.connection.releaseSends()
        try await write.value
        for stop in stops { _ = await stop.result }
        let pause = await mac.session.appleMediaPause
        XCTAssertEqual(pause, .stopped)
        let configurations = await mac.mediaConfigurations()
        XCTAssertEqual(configurations.map(\.videoOffers.count), [1, 0])

        await mac.sendMediaError()
        try await mac.session.resumeAppleMedia()
        let resumed = await mac.mediaConfigurations(count: 3)
        XCTAssertEqual(resumed.last?.videoOffers.count, 1)
        await mac.session.disconnect()
    }

    func testReportsAboutTheStreamEndWithIt() async throws {
        let mac = try await streamingMac()
        let isReporting = await waitUntil { mac.takeMediaReports() > 0 }
        XCTAssertTrue(isReporting)
        try await mac.session.stopAppleMedia(generation: 1)
        await mac.sendMediaError()
        try await settle()
        _ = mac.takeMediaReports()
        // Reports go out every 50 ms, and every second for sound.
        try await Task.sleep(for: .milliseconds(1200))
        XCTAssertEqual(mac.takeMediaReports(), 0)

        try await mac.session.resumeAppleMedia()
        try await mac.sendMediaMessageTwo()
        _ = mac.takeMediaReports()
        let configurations = await mac.mediaConfigurations()
        try mac.sendVideo(try XCTUnwrap(configurations.last))
        let isReportingAgain = await waitUntil { mac.takeMediaReports() > 0 }
        XCTAssertTrue(isReportingAgain)
        await mac.session.disconnect()
    }

    func testAnOfferDuringAPauseIsAnsweredByTheResume() async throws {
        let mac = try await streamingMac()
        try await mac.session.stopAppleMedia(generation: 1)
        await mac.sendMediaError()
        // The Mac offers a stream by itself, for example when its display
        // wakes. This one differs from the first: it is HDR.
        await mac.offerMedia(hdr: true)
        let isKept = await waitUntil { await mac.session.heldAppleMediaMessageOne != nil }
        XCTAssertTrue(isKept)
        let paused = await mac.mediaConfigurations()
        XCTAssertEqual(paused.count, 2, "An answer would start the video")

        try await mac.session.resumeAppleMedia()
        try await settle()
        // The resume used the offer up, so nothing is left to answer now.
        try await mac.sendMediaMessageTwo()
        try await settle()
        let resumed = await mac.mediaConfigurations()
        XCTAssertEqual(resumed.count, 3)
        XCTAssertEqual(try resumed.last?.hdrModeBitmap(ofStream: 0), 9)
        await mac.session.disconnect()
    }

    // MARK: - Resuming

    /// A higher-priority resume can reach the actor before an earlier stop.
    func testAnOlderStopCannotOvertakeAResume() async throws {
        let mac = try await streamingMac()
        try await mac.session.resumeAppleMedia(sequence: 2)
        try await mac.session.stopAppleMedia(generation: 1, sequence: 1)
        let state = await mac.session.appleMediaPause
        XCTAssertEqual(state, .off)
        let sent = await mac.mediaConfigurations()
        XCTAssertEqual(sent.map(\.videoOffers.count), [1])

        try await mac.session.stopAppleMedia(generation: 1, sequence: 3)
        try await mac.session.resumeAppleMedia(sequence: 2)
        let stopped = await mac.session.appleMediaPause
        XCTAssertEqual(stopped, .stopped)
        await mac.session.disconnect()
    }

    /// The Mac answers in order, so its answer to the stop can come after the
    /// resume. It must not end the new negotiation.
    func testAResumeDoesNotWaitForTheAnswerToTheStop() async throws {
        let mac = try await streamingMac()
        try await mac.session.stopAppleMedia(generation: 1)
        let sentBefore = await mac.connection.sentBytes().count
        try await mac.session.resumeAppleMedia()
        let sent = await mac.connection.sentBytes().dropFirst(sentBefore)
        // SetEncodings wakes the Mac's display, so it goes first.
        XCTAssertEqual(sent.first, 2)
        let configurations = await mac.mediaConfigurations()
        XCTAssertEqual(configurations.count, 3)
        XCTAssertNotEqual(configurations.last?.videoKeys, configurations.first?.videoKeys)

        await mac.sendMediaError()
        try await settle()
        var pause = await mac.session.appleMediaPause
        XCTAssertEqual(pause, .resuming)
        try await mac.sendMediaMessageTwo()
        let isAnswered = await waitUntil {
            await mac.session.appleMediaPause == .awaitingPicture
        }
        XCTAssertTrue(isAnswered)
        try mac.sendVideo(try XCTUnwrap(configurations.last))

        let ignored = await mac.session.appleMediaIgnoredStop
        XCTAssertFalse(ignored)
        let retired = await mac.session.noteAppleMediaDecoded(generation: 1)
        XCTAssertEqual(retired, .obsolete, "A picture of the old stream does not end the pause")
        let finished = await mac.session.noteAppleMediaDecoded(generation: 2)
        XCTAssertEqual(finished, .resumed)
        pause = await mac.session.appleMediaPause
        XCTAssertEqual(pause, .off)

        // The next pause works like the first, but only for the new picture.
        try await mac.session.stopAppleMedia(generation: 1)
        pause = await mac.session.appleMediaPause
        XCTAssertEqual(pause, .off)
        try await mac.session.stopAppleMedia(generation: 2)
        let stops = await mac.mediaConfigurations().filter(\.videoOffers.isEmpty)
        XCTAssertEqual(stops.count, 2)
        await mac.session.disconnect()
    }

    func testAnOfferDuringAResumeIsAnsweredAfterIt() async throws {
        let mac = try await streamingMac()
        try await mac.session.stopAppleMedia(generation: 1)
        await mac.sendMediaError()
        try await mac.session.resumeAppleMedia()
        await mac.offerMedia()
        try await settle()
        let waiting = await mac.mediaConfigurations()
        XCTAssertEqual(waiting.count, 3)

        try await mac.sendMediaMessageTwo()
        let answered = await mac.mediaConfigurations(count: 4)
        XCTAssertEqual(answered.count, 4)
        for generation in 2...3 as ClosedRange<UInt64> {
            let early = await mac.session.noteAppleMediaDecoded(generation: generation)
            XCTAssertEqual(early, generation == 2 ? .obsolete : .awaitingAnswer)
        }
        try await accept(from: mac)
        let finished = await mac.session.noteAppleMediaDecoded(generation: 3)
        XCTAssertEqual(finished, .resumed)
        await mac.session.disconnect()
    }

    /// An offer that came too early was never answered, so its stream never ran.
    func testAResumeAsksForTheStreamThatRan() async throws {
        let mac = await ScriptedHighPerformanceMac()
        try await mac.session.connect()
        let running = try await mac.sendMediaMessageOne()
        await mac.offerMedia(hdr: true)
        try await mac.sendMediaMessageTwo()
        try mac.sendVideo(running)
        await assertStreaming(mac)

        try await mac.session.stopAppleMedia(generation: 1)
        try await mac.session.resumeAppleMedia()
        let sent = await mac.mediaConfigurations()
        XCTAssertEqual(sent.map(\.videoOffers.count), [1, 0, 1])
        XCTAssertEqual(
            try sent.last?.hdrModeBitmap(ofStream: 0), try running.hdrModeBitmap(ofStream: 0))
        await mac.session.disconnect()
    }

    /// The Mac offers another stream if it could not start the resumed one.
    func testARefusedResumeWaitsForTheNextOffer() async throws {
        let mac = try await streamingMac()
        try await mac.session.stopAppleMedia(generation: 1)
        await mac.sendMediaError()
        try await mac.session.resumeAppleMedia()
        await mac.sendMediaError()
        let isRefused = await waitUntil {
            await mac.session.appleMediaPause == .awaitingPicture
        }
        XCTAssertTrue(isRefused)
        let answered = try await mac.sendMediaMessageOne()
        XCTAssertEqual(answered.videoOffers.count, 1)
        try await accept(from: mac)
        let isOver = await mac.session.noteAppleMediaDecoded(generation: 3)
        XCTAssertEqual(isOver, .resumed)
        await mac.session.disconnect()
    }

    /// A Mac whose display wakes needs two generations.
    func testANewDisplaySizeWaitsForTheResumedPicture() async throws {
        let mac = try await streamingMac()
        try await mac.session.stopAppleMedia(generation: 1)
        await mac.sendMediaError()
        _ = try await mac.session.requestRemoteDisplaySize(
            pixelWidth: 2384, pixelHeight: 1456, pointWidth: 1192, pointHeight: 728)
        try await mac.session.resumeAppleMedia()
        try await accept(from: mac)
        _ = try await mac.sendMediaMessageOne()
        let isOver = await mac.session.noteAppleMediaDecoded(generation: 2)
        XCTAssertEqual(isOver, .obsolete)
        try await accept(from: mac)
        try await settle()
        let waiting = await mac.displayRequests()
        XCTAssertEqual(waiting.count, 0)

        _ = await mac.session.noteAppleMediaDecoded(generation: 3)
        let requests = await mac.displayRequests(count: 1)
        XCTAssertEqual(requests.count, 1)
        await mac.session.disconnect()
    }

    /// Message 2 for a stop means that the Mac still sends.
    func testAnIgnoredStopIsNoticed() async throws {
        let mac = try await streamingMac()
        try await mac.session.stopAppleMedia(generation: 1)
        try await mac.session.resumeAppleMedia()
        try await mac.sendMediaMessageTwo()
        let noticed = await waitUntil { await mac.session.appleMediaIgnoredStop }
        XCTAssertTrue(noticed)
        await mac.session.disconnect()
    }

    /// Nobody can tell what the Mac received.
    func testARequestThatCannotBeSentEndsTheConnection() async throws {
        for failsOnResume in [false, true] {
            let mac = try await streamingMac()
            if failsOnResume { try await mac.session.stopAppleMedia(generation: 1) }
            await mac.connection.failNextSend()
            do {
                if failsOnResume {
                    try await mac.session.resumeAppleMedia()
                } else {
                    try await mac.session.stopAppleMedia(generation: 1)
                }
                XCTFail("The write failed")
            } catch {}
            let isClosed = await waitUntil { await mac.connection.isClosed }
            XCTAssertTrue(isClosed)
        }
    }

    func testAResumeStartsNothingAfterAStopThatFailed() async throws {
        let mac = try await streamingMac()
        await mac.connection.holdSends()
        let stop = Task { try await mac.session.stopAppleMedia(generation: 1) }
        let isHeld = await waitUntil { await mac.connection.heldSendCount == 1 }
        XCTAssertTrue(isHeld)
        let resume = Task { try await mac.session.resumeAppleMedia() }
        await assertQueuedWrites(1, on: mac)
        await mac.connection.failNextSend()
        await mac.connection.releaseSends()
        _ = await stop.result
        _ = await resume.result
        let isClosed = await waitUntil { await mac.connection.isClosed }
        XCTAssertTrue(isClosed)
        let configurations = await mac.mediaConfigurations()
        XCTAssertEqual(configurations.count, 1)
    }

    // MARK: - Errors

    /// A server can lose its stream (wayshare). A generation without video
    /// follows, and its watchdog reconnects. During a pause nothing is lost.
    func testAnErrorNobodyAskedForBeginsAnEmptyGeneration() async throws {
        let mac = try await streamingMac()
        let generations = AsyncStream<UInt64>.makeStream()
        await mac.session.setAppleMediaGenerationSink { generation, _ in
            generations.continuation.yield(generation)
        }
        try await mac.session.stopAppleMedia(generation: 1)
        await mac.sendMediaError()
        await mac.sendMediaError()
        try await settle()
        try await mac.session.resumeAppleMedia()
        try await accept(from: mac)
        _ = await mac.session.noteAppleMediaDecoded(generation: 2)
        await mac.sendMediaError()
        try await settle()
        generations.continuation.finish()
        var begun: [UInt64] = []
        for await generation in generations.stream { begun.append(generation) }
        XCTAssertEqual(begun, [2, 3], "One for the resume, one for the last error")
        let configurations = await mac.mediaConfigurations()
        XCTAssertEqual(configurations.count, 3)
        await mac.session.disconnect()
    }

    func testAnotherServerThatLosesItsStreamBeginsAnEmptyGeneration() async throws {
        let mac = try await streamingMac(securityTypes: [.vncAuthentication])
        let generations = AsyncStream<UInt64>.makeStream()
        await mac.session.setAppleMediaGenerationSink { generation, _ in
            generations.continuation.yield(generation)
        }
        await mac.sendMediaError(code: 3)
        let hasNoVideo = await waitUntil { await mac.session.videoSourceCount == 0 }
        XCTAssertTrue(hasNoVideo)
        generations.continuation.finish()
        var begun: [UInt64] = []
        for await generation in generations.stream { begun.append(generation) }
        XCTAssertEqual(begun, [2])
        await mac.session.disconnect()
    }

    /// An error is no offer. Taken for one, it left the session waiting for an
    /// answer, and the next offer was ignored.
    func testARefusedConfigurationLeavesRoomForTheNextOffer() async throws {
        let mac = await ScriptedHighPerformanceMac()
        try await mac.session.connect()
        _ = try await mac.sendMediaMessageOne()
        await mac.sendMediaError()
        try await mac.runMediaGeneration()
        let configurations = await mac.mediaConfigurations()
        XCTAssertEqual(configurations.count, 2)
        await mac.session.disconnect()
    }

    func testRequestsAreAnsweredInOrder() {
        var requests = AppleMediaRequestQueue()
        XCTAssertNil(requests.finishWithError())
        XCTAssertTrue(requests.finishWithMessageTwo(), "Nothing was open")

        requests.append(.stop)
        requests.append(.stream)
        XCTAssertEqual(requests.finishWithError(), .stop)
        XCTAssertTrue(requests.finishWithMessageTwo())
        XCTAssertEqual(requests.pending, [])

        requests.append(.stop)
        requests.append(.stream)
        XCTAssertFalse(requests.finishWithMessageTwo(), "The stop was skipped")
        XCTAssertEqual(requests.pending, [])

        requests.append(.stop)
        XCTAssertFalse(requests.finishWithMessageTwo(), "The stop was taken for a stream")
        XCTAssertEqual(requests.pending, [])

        // A configuration sent before the first offer may never be answered.
        requests.append(.stream)
        requests.append(.stream)
        XCTAssertTrue(requests.finishWithMessageTwo())
        XCTAssertEqual(requests.pending, [])

        requests.append(.stream)
        requests.append(.stream)
        requests.removeLast(.stream)
        XCTAssertEqual(requests.pending, [.stream])
    }
}
