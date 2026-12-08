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
        let updates = nextUpdates(of: session, until: .desktopSize)
        let request = fullRequest(width: 2, height: 1)

        let switched = try await session.selectAppleDisplay(Self.side)
        let received = await updates.value

        XCTAssertTrue(switched)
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

    /// What the client sent, once `pattern` is in it `times` times.
    private func sentBytes(
        of connection: ScriptedRFBConnection,
        containing pattern: Data,
        times: Int = 1
    ) async -> Data {
        for _ in 0..<200 {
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
