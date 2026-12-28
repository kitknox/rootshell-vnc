import RFBProtocol
import XCTest
@testable import RFBTransport

/// The user chooses which display of a Mac a one-display Standard
/// session shows.
final class AppleDisplaySelectionTests: XCTestCase {
    private static let encodings: [Encoding] = [
        .appleMultiVariantScreenshare,
        .unknown(1105), .unknown(1104),
        .serverDisplayInfo, .raw,
    ]

    private static let main = AppleDisplayInfo(
        displayIndex: 1, originX: 0, originY: 0, width: 4, height: 2, flags: 0)
    private static let side = AppleDisplayInfo(
        displayIndex: 7, originX: 4, originY: 0, width: 2, height: 1, flags: 0)
    private static let twin = AppleDisplayInfo(
        displayIndex: 9, originX: 6, originY: 0, width: 2, height: 1, flags: 0)
    private static let wide = AppleDisplayInfo(
        displayIndex: 11, originX: 8, originY: 0, width: 3, height: 1, flags: 0)

    func testPreferredDisplayIsSelectedAtConnect() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side], preferred: 7)

        let rects = await firstUpdate.value
        let sent = await connection.sentBytes()
        XCTAssertEqual(count(setDisplay(7), in: sent), 1)
        XCTAssertEqual(count(setDisplay(1), in: sent), 0)
        XCTAssertEqual(rects?.last?.0.encoding, .desktopSize)
        XCTAssertEqual(rects?.last?.0.width, 2)
        XCTAssertEqual(rects?.last?.0.height, 1)
        await session.disconnect()
    }

    func testMissingPreferredDisplayFallsBackToTheFirst() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side], preferred: 42)

        _ = await firstUpdate.value
        let sent = await connection.sentBytes()
        XCTAssertEqual(count(setDisplay(1), in: sent), 1)
        XCTAssertEqual(count(setDisplay(42), in: sent), 0)
        await session.disconnect()
    }

    func testSwitchingWaitsForTheServerBeforeItChangesTheSize() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side], preferred: nil)
        _ = await firstUpdate.value
        let updates = nextUpdates(of: session, until: .desktopSize)
        let request = fullRequest(width: 2, height: 1)

        let switched = try await session.selectAppleDisplay(Self.side)

        XCTAssertTrue(switched)
        var sent = await connection.sentBytes()
        XCTAssertEqual(count(setDisplay(7), in: sent), 1)
        XCTAssertEqual(count(request, in: sent), 0)

        // An update of the old display that was on its way, then the answer.
        await connection.enqueueServerBytes(
            rawUpdate(x: 3, y: 1) + layoutUpdate([Self.main, Self.side]))
        let received = await updates.value

        XCTAssertEqual(
            received.map { $0.map(\.encoding) },
            [[.raw], [.unknown(1105), .desktopSize]],
            "The old update comes first, before the resize")
        XCTAssertEqual(received.last?.last?.width, 2)
        XCTAssertEqual(received.last?.last?.height, 1)
        sent = await sentBytes(of: connection, containing: request)
        let select = try XCTUnwrap(sent.range(of: setDisplay(7)))
        XCTAssertNotNil(
            sent.range(of: request, in: select.upperBound..<sent.endIndex))
        await session.disconnect()
    }

    func testSwitchingBetweenDisplaysOfOneSizeStillAsksForTheWholePicture() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.side, Self.twin], preferred: nil)
        _ = await firstUpdate.value
        let updates = nextUpdates(of: session, until: .desktopSize)
        let request = fullRequest(width: 2, height: 1)
        let before = count(request, in: await connection.sentBytes())

        let switched = try await session.selectAppleDisplay(Self.twin)
        await connection.enqueueServerBytes(
            layoutUpdate([Self.side, Self.twin]))
        _ = await updates.value

        XCTAssertTrue(switched)
        let sent = await sentBytes(
            of: connection, containing: request, times: before + 1)
        XCTAssertEqual(count(setDisplay(9), in: sent), 1)
        XCTAssertEqual(count(request, in: sent), before + 1)
        await session.disconnect()
    }

    func testFullRefreshDoesNotCombinePixelsAcrossSameSizeSwitch() async throws {
        let displays = [Self.side, Self.twin]
        let (session, connection, firstUpdate) = try await connect(displays: displays, preferred: nil)
        _ = await firstUpdate.value
        try await session.requestFullFramebuffer()
        let left = nextUpdates(of: session, until: .raw)
        await connection.enqueueServerBytes(rawUpdate(x: 0, y: 0))
        _ = await left.value

        let switched = try await session.selectAppleDisplay(Self.twin)
        XCTAssertTrue(switched)
        let confirmation = nextUpdates(of: session, until: .desktopSize)
        await connection.enqueueServerBytes(layoutUpdate(displays))
        _ = await confirmation.value

        let right = nextUpdates(of: session, until: .raw)
        await connection.enqueueServerBytes(rawUpdate(x: 1, y: 0))
        _ = await right.value
        let pending = await session.isFullFramebufferPending
        XCTAssertTrue(pending, "The left pixel came from the previous display")
        let replacement = nextUpdates(of: session, until: .raw)
        await connection.enqueueServerBytes(rawUpdate(x: 0, y: 0))
        _ = await replacement.value
        let complete = await !session.isFullFramebufferPending
        XCTAssertTrue(complete)
        await session.disconnect()
    }

    func testASecondDisplayThatAppearsIsAnsweredWithASelection() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main], preferred: nil)
        _ = await firstUpdate.value
        var sent = await connection.sentBytes()
        XCTAssertEqual(count(setDisplay(1), in: sent), 0)
        let updates = nextUpdates(of: session, until: .desktopSize)
        let request = fullRequest(width: 4, height: 2)

        await connection.enqueueServerBytes(
            layoutUpdate([Self.main, Self.side]))
        sent = await sentBytes(of: connection, containing: setDisplay(1))
        XCTAssertEqual(count(setDisplay(1), in: sent), 1)
        XCTAssertEqual(count(request, in: sent), 0)
        await connection.enqueueServerBytes(
            layoutUpdate([Self.main, Self.side]))
        let received = await updates.value

        XCTAssertEqual(received.last?.last?.width, 4)
        XCTAssertEqual(received.last?.last?.height, 2)
        sent = await sentBytes(of: connection, containing: request)
        XCTAssertEqual(count(setDisplay(1), in: sent), 1)
        XCTAssertEqual(count(request, in: sent), 1)
        await session.disconnect()
    }

    func testWithoutAnAnswerTheSwitchHappensAfterTheTimeout() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side], preferred: nil)
        _ = await firstUpdate.value
        let request = fullRequest(width: 2, height: 1)

        let events = nextEvents(of: session, untilResizes: 1)
        let switched = try await session.selectAppleDisplay(Self.side)
        let (received, active) = await events.value

        XCTAssertTrue(switched)
        XCTAssertEqual(active, [7], "The session learns which display it shows")
        XCTAssertEqual(received.last?.last?.encoding, .desktopSize)
        XCTAssertEqual(received.last?.last?.width, 2)
        // The scripted server never ends the DCT bootstrap, so the session
        // may add a full request of its own after the resize.
        let sent = await sentBytes(of: connection, containing: request)
        try await Task.sleep(for: .milliseconds(100))
        let before = count(request, in: await connection.sentBytes())
        XCTAssertGreaterThanOrEqual(count(request, in: sent), 1)

        // A late display list is not taken as an answer: no second switch.
        await connection.enqueueServerBytes(layoutUpdate([Self.main, Self.side]))
        try await Task.sleep(for: .milliseconds(100))
        let later = await connection.sentBytes()
        XCTAssertEqual(count(request, in: later), before)
        await session.disconnect()
    }

    /// An answer does not name the display asked for. A second choice made
    /// before the first is answered must not take the first one's answer.
    func testASecondChoiceWaitsForTheFirstSwitchToBeAnswered() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side, Self.wide], preferred: nil)
        _ = await firstUpdate.value
        let events = nextEvents(of: session, untilResizes: 2)

        let first = try await session.selectAppleDisplay(Self.side)
        let second = try await session.selectAppleDisplay(Self.wide)

        XCTAssertTrue(first)
        XCTAssertTrue(second)
        var sent = await connection.sentBytes()
        XCTAssertEqual(count(setDisplay(7), in: sent), 1)
        XCTAssertEqual(count(setDisplay(11), in: sent), 0,
                       "One SetDisplay at a time")

        // The answer to the first request, then pixels of that display.
        await connection.enqueueServerBytes(
            layoutUpdate([Self.main, Self.side, Self.wide])
                + rawUpdate(x: 1, y: 0))
        sent = await sentBytes(of: connection, containing: setDisplay(11))
        XCTAssertEqual(count(setDisplay(11), in: sent), 1,
                       "The latest choice follows once the first is answered")
        let select7 = try XCTUnwrap(sent.range(of: setDisplay(7)))
        XCTAssertNotNil(sent.range(
            of: setDisplay(11), in: select7.upperBound..<sent.endIndex))

        await connection.enqueueServerBytes(
            layoutUpdate([Self.main, Self.side, Self.wide]))
        let (updates, active) = await events.value

        let resizes = updates.compactMap { $0.last(where: { $0.encoding == .desktopSize }) }
        XCTAssertEqual(resizes.map(\.width), [2, 3],
                       "The first answer resizes to the first display")
        XCTAssertEqual(active, [7, 11])
        await session.disconnect()
    }

    /// A choice made during a switch, of the display shown before it, still
    /// counts: the session goes back once the switch is answered.
    func testChoosingTheShownDisplayDuringASwitchGoesBack() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side], preferred: nil)
        _ = await firstUpdate.value
        let events = nextEvents(of: session, untilResizes: 2)

        try await session.selectAppleDisplay(Self.side)
        try await session.selectAppleDisplay(Self.main)
        await connection.enqueueServerBytes(layoutUpdate([Self.main, Self.side]))
        _ = await sentBytes(of: connection, containing: setDisplay(1), times: 2)
        await connection.enqueueServerBytes(layoutUpdate([Self.main, Self.side]))
        let (_, active) = await events.value

        XCTAssertEqual(active, [7, 1])
        await session.disconnect()
    }

    /// The timeout passes while the reader waits for the body of an update
    /// of the old display. That update keeps the old size.
    func testTheTimeoutResizesOnlyAfterTheUpdateBeingRead() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side], preferred: nil)
        _ = await firstUpdate.value
        let events = nextEvents(of: session, untilResizes: 1)

        try await session.selectAppleDisplay(Self.side)
        let update = rawUpdate(x: 3, y: 1)
        let split = update.count - 4
        await connection.enqueueServerBytes(update.prefix(split))
        try await Task.sleep(
            for: TransportSession.appleDisplaySwitchAnswerTimeout
                + .milliseconds(300))
        await connection.enqueueServerBytes(update.suffix(from: split))
        let (updates, active) = await events.value

        XCTAssertEqual(
            updates.map { $0.map(\.encoding) },
            [[.raw], [.desktopSize]],
            "The old update comes first, before the resize")
        XCTAssertEqual(updates.last?.last?.width, 2)
        XCTAssertEqual(active, [7])
        await session.disconnect()
    }

    /// Older servers answer with classic ServerDisplayInfo records.
    func testClassicDisplayRecordsAnswerTheSwitch() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side], preferred: nil)
        _ = await firstUpdate.value
        let events = nextEvents(of: session, untilResizes: 1)

        let start = ContinuousClock.now
        try await session.selectAppleDisplay(Self.side)
        await connection.enqueueServerBytes(
            classicLayoutUpdate([Self.main, Self.side]))
        let (updates, active) = await events.value

        XCTAssertLessThan(
            ContinuousClock.now - start,
            TransportSession.appleDisplaySwitchAnswerTimeout,
            "Answered by the records, not by the timeout")
        XCTAssertEqual(
            updates.last?.map(\.encoding),
            [.serverDisplayInfo, .serverDisplayInfo, .desktopSize])
        XCTAssertEqual(updates.last?.last?.width, 2)
        XCTAssertEqual(active, [7])
        await session.disconnect()
    }

    /// The chosen display was not attached at connect, so the session shows
    /// the first one. When the Mac announces the chosen one, it switches.
    func testAChosenDisplayThatAppearsLaterIsShown() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side], preferred: 11)
        _ = await firstUpdate.value
        var sent = await connection.sentBytes()
        XCTAssertEqual(count(setDisplay(1), in: sent), 1)
        let events = nextEvents(of: session, untilResizes: 1)

        await connection.enqueueServerBytes(
            layoutUpdate([Self.main, Self.side, Self.wide]))
        sent = await sentBytes(of: connection, containing: setDisplay(11))
        XCTAssertEqual(count(setDisplay(11), in: sent), 1)
        await connection.enqueueServerBytes(
            layoutUpdate([Self.main, Self.side, Self.wide]))
        let (updates, active) = await events.value

        XCTAssertEqual(updates.last?.last?.width, 3)
        XCTAssertEqual(active, [11])
        await session.disconnect()
    }

    /// The first switch times out and is adopted. Its answer can still come,
    /// so the second choice waits for it: that answer is not the second's.
    func testALateAnswerIsNotTakenForTheNextSwitch() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side, Self.wide], preferred: nil)
        _ = await firstUpdate.value
        let events = nextEvents(of: session, untilResizes: 2)

        try await session.selectAppleDisplay(Self.side)
        try await session.selectAppleDisplay(Self.wide)
        try await Task.sleep(
            for: TransportSession.appleDisplaySwitchAnswerTimeout
                + .milliseconds(300))
        var sent = await connection.sentBytes()
        XCTAssertEqual(count(setDisplay(11), in: sent), 0,
                       "The adopted switch can still be answered")

        // The late answer to the first request, then pixels of that display.
        await connection.enqueueServerBytes(
            layoutUpdate([Self.main, Self.side, Self.wide])
                + rawUpdate(x: 1, y: 0))
        sent = await sentBytes(of: connection, containing: setDisplay(11))
        XCTAssertEqual(count(setDisplay(11), in: sent), 1)
        await connection.enqueueServerBytes(
            layoutUpdate([Self.main, Self.side, Self.wide]))
        let (updates, active) = await events.value

        XCTAssertEqual(
            updates.map { $0.map(\.encoding) },
            [[.desktopSize], [.unknown(1105)], [.raw],
             [.unknown(1105), .desktopSize]],
            "The late answer resizes nothing")
        XCTAssertEqual(updates.last?.last?.width, 3)
        XCTAssertEqual(active, [7, 11])
        await session.disconnect()
    }

    /// Without a late answer, the next choice goes out after the grace period.
    func testWithoutALateAnswerTheNextSwitchFollowsAfterTheGrace() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side, Self.wide], preferred: nil)
        _ = await firstUpdate.value
        let events = nextEvents(of: session, untilResizes: 2)

        let start = ContinuousClock.now
        try await session.selectAppleDisplay(Self.side)
        try await session.selectAppleDisplay(Self.wide)
        let sent = await sentBytes(
            of: connection, containing: setDisplay(11), timeout: .seconds(6))
        let elapsed = ContinuousClock.now - start

        XCTAssertEqual(count(setDisplay(11), in: sent), 1)
        XCTAssertGreaterThanOrEqual(
            elapsed,
            TransportSession.appleDisplaySwitchAnswerTimeout
                + TransportSession.appleDisplaySwitchLateAnswerGrace)
        await connection.enqueueServerBytes(
            layoutUpdate([Self.main, Self.side, Self.wide]))
        let (_, active) = await events.value
        XCTAssertEqual(active, [7, 11])
        await session.disconnect()
    }

    /// A screen plugged in before the chosen one does not replace the choice.
    func testAHotPluggedDisplayKeepsTheChoice() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main], preferred: 11)
        _ = await firstUpdate.value
        let events = nextEvents(of: session, untilResizes: 2)

        await connection.enqueueServerBytes(layoutUpdate([Self.main, Self.side]))
        var sent = await sentBytes(of: connection, containing: setDisplay(1))
        XCTAssertEqual(count(setDisplay(1), in: sent), 1)
        await connection.enqueueServerBytes(layoutUpdate([Self.main, Self.side]))
        await connection.enqueueServerBytes(
            layoutUpdate([Self.main, Self.side, Self.wide]))
        sent = await sentBytes(of: connection, containing: setDisplay(11))
        XCTAssertEqual(count(setDisplay(11), in: sent), 1,
                       "The chosen display is shown once it appears")
        await connection.enqueueServerBytes(
            layoutUpdate([Self.main, Self.side, Self.wide]))
        let (updates, active) = await events.value

        XCTAssertEqual(updates.last?.last?.width, 3)
        XCTAssertEqual(active, [1, 11])
        await session.disconnect()
    }

    /// The display asked for is unplugged before the answer: nothing of it
    /// is adopted, and the session names a display that is there.
    func testAnAnswerWithoutTheDisplayAsksForTheFirst() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side], preferred: nil)
        _ = await firstUpdate.value
        let events = nextEvents(of: session, untilResizes: 1)

        try await session.selectAppleDisplay(Self.side)
        await connection.enqueueServerBytes(layoutUpdate([Self.main]))
        let sent = await sentBytes(
            of: connection, containing: setDisplay(1), times: 2)
        XCTAssertEqual(count(setDisplay(1), in: sent), 2)
        await connection.enqueueServerBytes(layoutUpdate([Self.main]))
        let (updates, active) = await events.value

        let resizes = updates.flatMap { $0 }.filter { $0.encoding == .desktopSize }
        XCTAssertEqual(resizes.map(\.width), [4], "Never the size of the gone display")
        XCTAssertEqual(active, [1])
        await session.disconnect()
    }

    func testOversizedDisplayCannotBecomeTheTimeoutFallback() async throws {
        let oversized = AppleDisplayInfo(
            displayIndex: 7, originX: 4, originY: 0, width: 16_385, height: 16_384, flags: 0)
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, oversized], preferred: nil)
        _ = await firstUpdate.value

        let switched = try await session.selectAppleDisplay(oversized)

        XCTAssertFalse(switched)
        let sent = await connection.sentBytes()
        XCTAssertEqual(count(setDisplay(7), in: sent), 0)
        await session.disconnect()
    }

    func testAllDisplaysSessionDoesNotSwitch() async throws {
        let (session, connection, firstUpdate) = try await connect(
            displays: [Self.main, Self.side], preferred: nil, displayCount: 2)
        _ = await firstUpdate.value

        let switched = try await session.selectAppleDisplay(Self.side)

        XCTAssertFalse(switched)
        let sent = await connection.sentBytes()
        XCTAssertEqual(count(setDisplay(7), in: sent), 0)
        await session.disconnect()
    }

    // MARK: - Helpers

    private func connect(
        displays: [AppleDisplayInfo],
        preferred: UInt32?,
        displayCount: Int = 1
    ) async throws -> (
        TransportSession, ScriptedRFBConnection,
        Task<[(FramebufferRect, Data)]?, Never>
    ) {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        // ServerInit: the combined desktop.
        script.append(contentsOf: [0, 8, 0, 2])
        script.append(PixelFormat.bgra8888.wireBytes())
        script.append(contentsOf: [0, 0, 0, 3])
        script.append(Data("mac".utf8))
        script.append(layoutUpdate(displays))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "displays.test",
            port: 5900,
            password: "",
            preferredEncodings: Self.encodings,
            displayCount: displayCount,
            connection: connection)
        await session.setPreferredAppleDisplayID(preferred)
        let firstUpdate = Task { () -> [(FramebufferRect, Data)]? in
            for await event in session.events {
                guard case .framebufferUpdate(let rects) = event else { continue }
                try? await session.finishFramebufferUpdate()
                return rects
            }
            return nil
        }
        try await session.connect()
        return (session, connection, firstUpdate)
    }

    /// The rectangles of the next updates, up to one with `encoding`.
    private func nextUpdates(
        of session: TransportSession,
        until encoding: Encoding
    ) -> Task<[[FramebufferRect]], Never> {
        Task {
            var updates: [[FramebufferRect]] = []
            for await event in session.events {
                guard case .framebufferUpdate(let rects) = event else { continue }
                try? await session.finishFramebufferUpdate()
                updates.append(rects.map(\.0))
                if rects.contains(where: { $0.0.encoding == encoding }) {
                    break
                }
            }
            return updates
        }
    }

    /// The rectangles of the next updates, up to the `resizes`-th resize, and
    /// the displays the transport said it shows meanwhile.
    private func nextEvents(
        of session: TransportSession,
        untilResizes resizes: Int
    ) -> Task<([[FramebufferRect]], [UInt32]), Never> {
        Task {
            var updates: [[FramebufferRect]] = []
            var active: [UInt32] = []
            var seen = 0
            for await event in session.events {
                switch event {
                case .appleActiveDisplay(let displayID):
                    active.append(displayID)
                case .framebufferUpdate(let rects):
                    try? await session.finishFramebufferUpdate()
                    updates.append(rects.map(\.0))
                    if rects.contains(where: { $0.0.encoding == .desktopSize }) {
                        seen += 1
                    }
                default:
                    break
                }
                if seen == resizes { break }
            }
            return (updates, active)
        }
    }

    /// What the client sent, once `pattern` is in it `times` times.
    private func sentBytes(
        of connection: ScriptedRFBConnection,
        containing pattern: Data,
        times: Int = 1,
        timeout: Duration = .seconds(2)
    ) async -> Data {
        for _ in 0..<Int((timeout / .milliseconds(10)).rounded(.up)) {
            if count(pattern, in: await connection.sentBytes()) >= times { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await connection.sentBytes()
    }

    private func fullRequest(width: UInt16, height: UInt16) -> Data {
        ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0, y: 0, width: width, height: height).serialize()
    }

    /// One update with a 1x1 raw rectangle.
    private func rawUpdate(x: UInt8, y: UInt8) -> Data {
        Data([0, 0, 0, 1, 0, x, 0, y, 0, 1, 0, 1, 0, 0, 0, 0, 1, 2, 3, 255])
    }

    /// One update with a DisplayInfo2 rectangle (encoding 1105).
    private func layoutUpdate(_ displays: [AppleDisplayInfo]) -> Data {
        Data([0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x04, 0x51])
            + appleDisplayInfo2TestPayload(displays: displays)
    }

    /// One update with a classic ServerDisplayInfo rectangle per display.
    private func classicLayoutUpdate(_ displays: [AppleDisplayInfo]) -> Data {
        var data = Data([0, 0, 0, UInt8(displays.count)])
        let encoding = UInt32(bitPattern: Encoding.serverDisplayInfo.rawValue)
        for display in displays {
            data.append(Data(repeating: 0, count: 8))
            data.append(contentsOf: withUnsafeBytes(of: encoding.bigEndian, Array.init))
            for value: UInt32 in [
                display.displayIndex,
                UInt32(bitPattern: display.originX),
                UInt32(bitPattern: display.originY),
                display.width, display.height, display.flags,
            ] {
                data.append(contentsOf: withUnsafeBytes(of: value.bigEndian, Array.init))
            }
        }
        return data
    }

    private func setDisplay(_ id: UInt8) -> Data {
        Data([0x0d, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, id])
    }

    private func count(_ pattern: Data, in data: Data) -> Int {
        var found = 0
        var start = data.startIndex
        while let range = data.range(of: pattern, in: start..<data.endIndex) {
            found += 1
            start = range.upperBound
        }
        return found
    }
}
