import XCTest
import rootshellVNC
import RFBProtocol
@testable import RFBTransport

/// Offline end-to-end coverage of `TransportSession` over a scripted
/// ``RFBConnection`` — the first tests that drive the real handshake and
/// read loop without a live VNC server.
final class TransportSessionScriptedTests: XCTestCase {

    private static let appleDCTEncodings: [Encoding] = [
        .appleMultiVariantScreenshare,
        .unknown(1105), .unknown(1104),
        .serverDisplayInfo, .raw,
    ]

    func testBusyMacReportsOnceBeforeOpeningMediaSockets() async throws {
        let mac = await ScriptedHighPerformanceMac(requestsVirtualDisplays: false)
        try await mac.session.connect()
        let header = Self.rectangleHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1010)
        let busy = Data([0, 16, 0, 3, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1])
        await mac.connection.enqueueServerBytes(Self.framebufferUpdate([
            (header, busy), (header, busy)
        ]))
        // Real Macs can follow the refusal with ordinary offers. Neither
        // the port-bearing AVC message nor the 1103 offer may start media.
        var offer = Data(repeating: 0, count: AppleMediaStreamOffer.wirePayloadSize)
        offer[1] = 1
        offer[3] = 1
        offer[8] = 0x17
        offer[9] = 0x0c // 5900
        offer[14] = 0x17
        offer[15] = 0x0d // 5901
        let stream = Self.rectangleHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1103)
        await mac.connection.enqueueServerBytes(Self.framebufferUpdate([
            (header, Data([0, UInt8(offer.count)]) + offer), (stream, offer)
        ]))
        let count = await Self.withTimeout(seconds: 2) {
            var reports = 0
            var updates = 0
            for await event in mac.session.events {
                switch event {
                case .appleMediaInUse: reports += 1
                case .mediaStreamOffer, .appleMediaUDPStarted, .appleMediaUnavailable: return -1
                case .framebufferUpdate:
                    updates += 1
                    if updates == 2 { return reports }
                    try? await mac.session.finishFramebufferUpdate()
                default: break
                }
            }
            return -1
        }
        await mac.session.disconnect()
        XCTAssertEqual(count, 1)
    }

    func testNativeDisplaySelectionDoesNotConfirmHalfScaleOrRaceAnotherSelection() async throws {
        try await checkDisplaySelectionDuringScaling(deferred: false)
    }

    func testDeferredMultiDisplayScalingValidatesAgainstNativeUnion() async throws {
        try await checkDisplaySelectionDuringScaling(deferred: true)
    }

    private func checkDisplaySelectionDuringScaling(deferred: Bool) async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue, 0, 0, 0, 0])
        script.append(Self.appleServerInitMessage(
            width: deferred ? 0 : 5376, height: deferred ? 0 : 2234,
            name: "Mac", flags: 0x52, serverCommands: [8]))
        await connection.enqueueServerBytes(script)
        let session = TransportSession(
            host: "scaling.test", port: 5900, password: "",
            preferredEncodings: Self.appleDCTEncodings,
            streamResolution: .half, connection: connection)
        try await session.connect()

        func layout(_ divisor: UInt32) -> [AppleDisplayInfo] {
            [
                AppleDisplayInfo(displayIndex: 1, originX: 0, originY: 0,
                                 width: 3456 / divisor, height: 2234 / divisor, flags: 1),
                AppleDisplayInfo(displayIndex: 2, originX: Int32(3456 / divisor), originY: 0,
                                 width: 1920 / divisor, height: 1080 / divisor, flags: 0)
            ]
        }
        func announce(_ displays: [AppleDisplayInfo]) async -> UInt16? {
            await connection.enqueueServerBytes(Self.framebufferUpdate([(
                Self.rectangleHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1105),
                appleDisplayInfo2TestPayload(displays: displays)
            )]))
            return await Self.withTimeout(seconds: 2) {
                for await event in session.events {
                    if case .framebufferUpdate(let batch) = event {
                        try? await session.finishFramebufferUpdate()
                        return batch.last?.0.width ?? 0
                    }
                }
                return 0
            }
        }
        let nativeWidth = await announce(layout(1))
        // Deferred layout recovery commits the union directly, without
        // appending a selected-display resize to the first layout update.
        XCTAssertEqual(nativeWidth, deferred ? 0 : 3456)
        try await session.sendPointerEvent(buttonMask: 0, x: 100, y: 70)
        let before = await connection.sentBytes()
        XCTAssertEqual(before.suffix(6), MessageWriter.writePointerEvent(buttonMask: 0, x: 100, y: 70))
        try await session.selectAppleDisplay(layout(1)[1])
        let queued = await connection.sentBytes()
        XCTAssertEqual(before, queued, "SetDisplay must wait for the scaling reply")
        let halfWidth = await announce(layout(2))
        XCTAssertEqual(halfWidth, 1728)
        let switchCommand = Data([13, 0, 0, 0, 0, 0, 0, 2])
        let sent = await Self.withTimeout(seconds: 2) {
            while !Task.isCancelled {
                if await connection.sentBytes().range(of: switchCommand) != nil { return true }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return false
        }
        XCTAssertEqual(sent, true)
        let switchedWidth = await announce(layout(2))
        XCTAssertEqual(switchedWidth, 960)
        try await session.sendPointerEvent(buttonMask: 0, x: 100, y: 70)
        let after = await connection.sentBytes()
        XCTAssertEqual(after.suffix(6), MessageWriter.writePointerEvent(buttonMask: 0, x: 200, y: 140))
        await session.disconnect()
    }

    func testStandardServerScalingUsesStreamGeometryAndDesktopInput() async throws {
        try await checkServerScaling(fullQuality: false)
        try await checkServerScaling(fullQuality: true)
    }

    func testHalfScaleWaitsForDeferredServerInitGeometry() async throws {
        try await checkServerScaling(fullQuality: false, initialSize: (0, 0))
        try await checkServerScaling(fullQuality: true, initialSize: (0, 0))
        try await checkServerScaling(fullQuality: false, initialSize: (3456, 0))
        try await checkServerScaling(fullQuality: true, initialSize: (0, 2234))
    }

    private func checkServerScaling(
        fullQuality: Bool, initialSize: (UInt16, UInt16) = (3456, 2234)
    ) async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue, 0, 0, 0, 0])
        script.append(Self.appleServerInitMessage(
            width: initialSize.0, height: initialSize.1, name: "Mac", flags: 0x52,
            serverCommands: [8, AppleScrollEvent.messageType]))
        await connection.enqueueServerBytes(script)
        let session = TransportSession(
            host: "scaling.test", port: 5900, password: "",
            preferredEncodings: fullQuality ? [.zlib, .unknown(1105), .desktopSize] : Self.appleDCTEncodings,
            preferFullQualityVideo: fullQuality,
            streamResolution: .half, connection: connection)
        try await session.connect()
        let scale = Data([8, 0, 0x3f, 0xe0, 0, 0, 0, 0, 0, 0])
        let initial = await connection.sentBytes()
        let deferred = initialSize.0 == 0 || initialSize.1 == 0
        XCTAssertEqual(Self.occurrenceCount(of: scale, in: initial), deferred ? 0 : 1)

        // The Mac sends DesktopSize in Full Quality and DisplayInfo2 in Adaptive.
        func geometry(width: UInt16, height: UInt16) -> Data {
            if fullQuality {
                return Self.framebufferUpdate([(
                    Self.rectangleHeader(x: 0, y: 0, width: width, height: height, encoding: -223),
                    Data()
                )])
            }
            let display = AppleDisplayInfo(
                displayIndex: 1, originX: 0, originY: 0,
                width: UInt32(width), height: UInt32(height), flags: 1)
            return Self.framebufferUpdate([(
                Self.rectangleHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1105),
                appleDisplayInfo2TestPayload(displays: [display])
            )])
        }

        if deferred {
            await connection.enqueueServerBytes(geometry(width: 3456, height: 2234))
            let received = await Self.withTimeout(seconds: 2) {
                for await event in session.events {
                    if case .framebufferUpdate = event {
                        try? await session.finishFramebufferUpdate()
                        return true
                    }
                }
                return false
            }
            XCTAssertEqual(received, true)
            let requested = await connection.sentBytes()
            XCTAssertEqual(Self.occurrenceCount(of: scale, in: requested), 1)
            // Sending a request does not change input until the Mac answers.
            try await session.sendPointerEvent(buttonMask: 0, x: 100, y: 70)
            let beforeReply = await connection.sentBytes()
            XCTAssertEqual(beforeReply.suffix(6), MessageWriter.writePointerEvent(
                buttonMask: 0, x: 100, y: 70))
        }

        await connection.enqueueServerBytes(geometry(width: 1728, height: 1117))
        let rects = await Self.withTimeout(seconds: 2) {
            for await event in session.events {
                if case .framebufferUpdate(let batch) = event {
                    try? await session.finishFramebufferUpdate()
                    return batch.map(\.0)
                }
            }
            return []
        }
        XCTAssertEqual(rects?.last, FramebufferRect(
            x: 0, y: 0, width: 1728, height: 1117, encoding: .desktopSize))
        let sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: scale, in: sent), 1)
        XCTAssertTrue(sent.suffix(10).elementsEqual(MessageWriter.writeFramebufferUpdateRequest(
            incremental: false, x: 0, y: 0, width: 1728, height: 1117)))
        try await session.sendInputEvents([
            .pointer(buttonMask: 1, x: 1727, y: 1116),
            .key(downFlag: true, key: 65),
        ])
        try await session.sendScrollEvent(AppleScrollEvent(pointDeltaY: 3, x: 100, y: 70))
        try await session.sendGestureEvent(AppleGestureEvent(kind: .began, x: 100, y: 70))
        try await session.sendMagnifyEvent(AppleMagnifyEvent(
            magnification: 0.25, x: 100, y: 70, phase: .changed))
        var expected = MessageWriter.writePointerEvent(buttonMask: 1, x: 3454, y: 2232)
        expected.append(MessageWriter.writeKeyEvent(downFlag: true, key: 65))
        expected.append(MessageWriter.writeAppleScrollEvent(
            AppleScrollEvent(pointDeltaY: 3, x: 200, y: 140)))
        expected.append(MessageWriter.writeAppleGestureEvent(
            AppleGestureEvent(kind: .began, x: 200, y: 140)))
        expected.append(MessageWriter.writeAppleMagnifyEvent(
            AppleMagnifyEvent(magnification: 0.25, x: 200, y: 140, phase: .changed)))
        let input = await connection.sentBytes()
        XCTAssertEqual(input.dropFirst(sent.count), expected)
        await session.disconnect()
    }

    func testPasswordOnlyHighPerformanceSelectsConsoleBeforeMatchClientMedia() async throws {
        let encodings: [Encoding] = [
            .appleH264, .mediaStreamOffer, .serverDisplayInfo, .raw,
        ]
        var serverBytes = ProtocolVersion.apple.wireBytes()
        serverBytes.append(contentsOf: [1, SecurityType.vncAuthentication.rawValue])
        serverBytes.append(Data(repeating: 0x5a, count: 16)) // VNC challenge
        serverBytes.append(contentsOf: [0, 0, 0, 0]) // SecurityResult OK
        serverBytes.append(Self.appleServerInitMessage(
            width: 2880,
            height: 1800,
            name: "Password Only Mac"))
        serverBytes.append(Self.appleSessionActionAdvertisement(
            allowedActions: 0x0000_000f,
            machineName: "Password Only Mac"))
        serverBytes.append(contentsOf: [
            0x00, 0x50, // 80-byte result
            0x00, 0x01, // protocol version
            0x00, 0x00, // success
        ])
        serverBytes.append(Data(repeating: 0, count: 76))

        let fixture = try LoopbackRFBFixture(serverBytes: serverBytes)
        defer { fixture.close() }
        let session = TransportSession(
            host: "127.0.0.1",
            port: fixture.port,
            password: "vnc-password",
            preferredEncodings: encodings,
            requestsVirtualDisplays: true)

        try await session.connect()

        var expectedAfterAuth = Data([0xc1])
        expectedAfterAuth.append(Self.appleConsoleSessionSelectionMessage())
        expectedAfterAuth.append(ClientMessage.setPixelFormat(.bgra8888).serialize())
        expectedAfterAuth.append(ClientMessage.setEncodings(encodings).serialize())
        expectedAfterAuth.append(ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0,
            y: 0,
            width: 2880,
            height: 1800).serialize())

        let bytesBeforeClientInit = ProtocolVersion.apple.wireBytes().count
            + 1 // selected VNC security type
            + 16 // DES response to the server challenge
        let expectedCount = bytesBeforeClientInit + expectedAfterAuth.count
        let captured = await fixture.waitForClientBytes(atLeast: expectedCount)
        let sent = try XCTUnwrap(captured)

        var expectedPrefix = ProtocolVersion.apple.wireBytes()
        expectedPrefix.append(SecurityType.vncAuthentication.rawValue)
        XCTAssertEqual(sent.prefix(expectedPrefix.count), expectedPrefix)
        XCTAssertEqual(
            Data(sent.dropFirst(bytesBeforeClientInit).prefix(expectedAfterAuth.count)),
            expectedAfterAuth)
        // Password-only Pro Mode is triggered by encoding 1010. The keyed
        // Apple auth flow's legacy viewer-info/media-request messages would be
        // extra bytes here and cause the server to close before AVC message 1.
        let unexpectedExtraBytes = await fixture.waitForClientBytes(
            atLeast: expectedCount + 1,
            timeout: .milliseconds(200))
        XCTAssertNil(unexpectedExtraBytes)

        var mediaMessageOne = Data(repeating: 0, count: 36)
        mediaMessageOne[1] = 1 // version 1
        mediaMessageOne[3] = 1 // message 1
        mediaMessageOne[8] = UInt8(fixture.port >> 8)
        mediaMessageOne[9] = UInt8(fixture.port & 0xff)
        mediaMessageOne[14] = UInt8(fixture.port >> 8)
        mediaMessageOne[15] = UInt8(fixture.port & 0xff)
        var framedMediaMessage = Data([0, UInt8(mediaMessageOne.count)])
        framedMediaMessage.append(mediaMessageOne)
        try fixture.sendServerBytes(Self.framebufferUpdate([(
            Self.rectangleHeader(
                x: 0, y: 0, width: 0, height: 0,
                encoding: Encoding.appleH264.rawValue),
            framedMediaMessage,
        )]))

        let observedOffers = await Self.withTimeout(seconds: 2) {
            for await event in session.events {
                if case .mediaStreamOffer(let offer) = event {
                    return [offer]
                }
            }
            return []
        }
        let mediaOffer = observedOffers?.first
        XCTAssertEqual(mediaOffer?.messageType, 1)
        XCTAssertEqual(mediaOffer?.videoStream1UDPPort, fixture.port)
        XCTAssertEqual(mediaOffer?.width, 2880)
        XCTAssertEqual(mediaOffer?.height, 1800)

        await session.disconnect()
    }

    /// A server that skips the 1103 offer (wayshare) starts High Performance
    /// at encoding-1010 message 1 after Apple SRP. The decoder must still get
    /// an offer, and the session key must not switch the control stream to
    /// encrypted records the server never agreed to.
    func testAppleSRPHighPerformanceWithoutOfferStaysPlaintext() async throws {
        let encodings: [Encoding] = [
            .appleH264, .mediaStreamOffer, .serverDisplayInfo, .raw,
        ]
        let srp = try TestSRPServer(password: "secret", iterations: 1000)
        var serverBytes = ProtocolVersion.apple.wireBytes()
        serverBytes.append(contentsOf: [1, SecurityType.appleSRP.rawValue])
        let fixture = try LoopbackRFBFixture(serverBytes: serverBytes)
        defer { fixture.close() }
        let session = TransportSession(
            host: "127.0.0.1",
            port: fixture.port,
            password: "secret",
            username: "kit",
            preferredEncodings: encodings)
        let connectTask = Task { try await session.connect() }

        let handshakePrefix = ProtocolVersion.apple.wireBytes().count + 1
        let stepOneLength = 8 + (2 + 3) + 2 + 2 + (1 + 16)
        let stepOneBytes = await fixture.waitForClientBytes(atLeast: handshakePrefix + stepOneLength)
        let stepOne = try XCTUnwrap(stepOneBytes)
        XCTAssertEqual(stepOne[handshakePrefix - 1], SecurityType.appleSRP.rawValue)
        try fixture.sendServerBytes(srp.challengeMessage)

        let expectedOptions = "mda=SHA-512,replay_detection,kdf=SALTED-SHA512-PBKDF2"
        let stepThreeLength = 8 + (2 + 256) + (1 + 64)
            + (2 + expectedOptions.utf8.count) + (1 + 16)
        let afterStepThree = handshakePrefix + stepOneLength + stepThreeLength
        let stepThreeBytes = await fixture.waitForClientBytes(atLeast: afterStepThree)
        let stepThree = try XCTUnwrap(stepThreeBytes)
        var proof = SRPWireFields(unwrapping: Data(stepThree.dropFirst(handshakePrefix + stepOneLength)))
        let verified = try XCTUnwrap(srp.verify(a: proof.mpi(), m1: proof.opaque()))
        XCTAssertEqual(proof.string(), expectedOptions)
        var reply = TestSRPServer.confirmationMessage(m2: verified.m2)
        reply.append(contentsOf: [0, 0, 0, 0])
        // 0x52 is a Mac nobody else is using: no session question.
        reply.append(Self.appleServerInitMessage(
            width: 1280, height: 800, name: "wayshare", flags: 0x52))
        try fixture.sendServerBytes(reply)
        try await connectTask.value

        // The initial update request is a separate write after the media
        // request; snapshotting before it lands misreads it as message 28.
        let burstTail = ClientMessage.appleMediaStreamRequest.serialize()
            + ClientMessage.framebufferUpdateRequest(
                incremental: false, x: 0, y: 0, width: 1280, height: 800).serialize()
        let sentRequest = await Self.waitUntil {
            guard let sent = await fixture.waitForClientBytes(atLeast: afterStepThree) else {
                return false
            }
            return sent.range(of: burstTail) != nil
        }
        XCTAssertTrue(sentRequest)
        let beforeMessageOneBytes = await fixture.waitForClientBytes(atLeast: afterStepThree)
        let beforeMessageOne = try XCTUnwrap(beforeMessageOneBytes).count

        var mediaMessageOne = Data(repeating: 0, count: 36)
        mediaMessageOne[1] = 1 // version 1
        mediaMessageOne[3] = 1 // message 1
        mediaMessageOne[8] = UInt8(fixture.port >> 8)
        mediaMessageOne[9] = UInt8(fixture.port & 0xff)
        mediaMessageOne[14] = UInt8(fixture.port >> 8)
        mediaMessageOne[15] = UInt8(fixture.port & 0xff)
        var framedMediaMessage = Data([0, UInt8(mediaMessageOne.count)])
        framedMediaMessage.append(mediaMessageOne)
        try fixture.sendServerBytes(Self.framebufferUpdate([(
            Self.rectangleHeader(
                x: 0, y: 0, width: 0, height: 0,
                encoding: Encoding.appleH264.rawValue),
            framedMediaMessage,
        )]))

        let observedOffers = await Self.withTimeout(seconds: 2) {
            for await event in session.events {
                if case .mediaStreamOffer(let offer) = event {
                    return [offer]
                }
            }
            return []
        }
        XCTAssertEqual(observedOffers?.first?.messageType, 1)
        XCTAssertEqual(observedOffers?.first?.videoStream1UDPPort, fixture.port)

        // The compound media configuration (type 28) goes out as a plain RFB
        // message, not inside a u16-length AES record.
        let afterMessageOneBytes = await fixture.waitForClientBytes(atLeast: beforeMessageOne + 1)
        let afterMessageOne = try XCTUnwrap(afterMessageOneBytes)
        XCTAssertEqual(afterMessageOne[beforeMessageOne], 0x1c)

        await session.disconnect()
    }

    func testPasswordOnlyHighPerformanceRequestsConsoleWhenDirectConnectIsUnavailable() async throws {
        let encodings: [Encoding] = [
            .appleH264, .mediaStreamOffer, .serverDisplayInfo, .raw,
        ]
        var serverBytes = ProtocolVersion.apple.wireBytes()
        serverBytes.append(contentsOf: [1, SecurityType.vncAuthentication.rawValue])
        serverBytes.append(Data(repeating: 0x5a, count: 16))
        serverBytes.append(contentsOf: [0, 0, 0, 0])
        serverBytes.append(Self.appleServerInitMessage(
            width: 2560,
            height: 1440,
            name: "Current Console Mac"))
        // Actions 0 and 2 are offered. Action 1, the direct-console path used
        // by some hosts, is deliberately absent.
        serverBytes.append(Self.appleSessionActionAdvertisement(
            allowedActions: 0x0000_0005,
            machineName: "Current Console Mac"))
        serverBytes.append(contentsOf: [
            0x00, 0x50,
            0x00, 0x01,
            0x00,
        ])
        serverBytes.append(Data(repeating: 0, count: 77))

        let fixture = try LoopbackRFBFixture(serverBytes: serverBytes)
        defer { fixture.close() }
        let session = TransportSession(
            host: "127.0.0.1",
            port: fixture.port,
            password: "vnc-password",
            preferredEncodings: encodings)

        try await session.connect()

        let bytesBeforeClientInit = ProtocolVersion.apple.wireBytes().count
            + 1
            + 16
        var expectedAfterAuth = Data([0xc1])
        expectedAfterAuth.append(Self.appleConsoleSessionSelectionMessage(action: 0))
        expectedAfterAuth.append(ClientMessage.setPixelFormat(.bgra8888).serialize())
        expectedAfterAuth.append(ClientMessage.setEncodings(encodings).serialize())
        expectedAfterAuth.append(ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0,
            y: 0,
            width: 2560,
            height: 1440).serialize())
        let expectedCount = bytesBeforeClientInit + expectedAfterAuth.count
        let captured = await fixture.waitForClientBytes(atLeast: expectedCount)
        let sent = try XCTUnwrap(captured)
        XCTAssertEqual(
            Data(sent.dropFirst(bytesBeforeClientInit).prefix(expectedAfterAuth.count)),
            expectedAfterAuth)

        await session.disconnect()
    }

    func testPasswordOnlySessionSelectionReadsOneByteResultStatus() async throws {
        let encodings: [Encoding] = [.appleH264, .mediaStreamOffer, .raw]
        var serverBytes = ProtocolVersion.apple.wireBytes()
        serverBytes.append(contentsOf: [1, SecurityType.vncAuthentication.rawValue])
        serverBytes.append(Data(repeating: 0x5a, count: 16))
        serverBytes.append(contentsOf: [0, 0, 0, 0])
        serverBytes.append(Self.appleServerInitMessage(
            width: 1920,
            height: 1080,
            name: "Rejected Session Mac"))
        serverBytes.append(Self.appleSessionActionAdvertisement(
            allowedActions: 0x0000_0007,
            machineName: "Rejected Session Mac"))
        serverBytes.append(contentsOf: [
            0x00, 0x50,
            0x00, 0x01,
            0x02,
        ])
        serverBytes.append(Data(repeating: 0, count: 77))

        let fixture = try LoopbackRFBFixture(serverBytes: serverBytes)
        defer { fixture.close() }
        let session = TransportSession(
            host: "127.0.0.1",
            port: fixture.port,
            password: "vnc-password",
            preferredEncodings: encodings)

        do {
            try await session.connect()
            XCTFail("Expected the server to reject session selection")
        } catch let error as VNCProtocolError {
            XCTAssertEqual(
                error,
                .protocolViolation(
                    "Apple session selection failed (version=1, status=2)"))
        }
        await session.disconnect()
    }

    func testDesktopSizeRetainsItsOrderRelativeToVirtualDisplayRequest() async throws {
        let mac = await ScriptedHighPerformanceMac()
        try await mac.session.connect()
        _ = try await mac.session.requestRemoteDisplaySize(
            pixelWidth: 5120, pixelHeight: 2880, pointWidth: 5120, pointHeight: 2880)
        let resize = Self.framebufferUpdate([(
            Self.rectangleHeader(x: 0, y: 0, width: 5120, height: 2880,
                                 encoding: Encoding.desktopSize.rawValue),
            Data()
        )])
        await mac.connection.enqueueServerBytes(resize)
        try await mac.runMediaGeneration()
        let requests = await mac.displayRequests(count: 1)
        XCTAssertEqual(requests.count, 1)
        await mac.connection.enqueueServerBytes(resize)

        // Consume both identical announcements only after the request was sent.
        let order = await Self.resizeGenerations(mac.session, count: 2)
        await mac.session.disconnect()
        XCTAssertEqual(order, [0, 1])
    }

    private func connectedVirtualDisplay() async throws -> ScriptedHighPerformanceMac {
        let mac = await ScriptedHighPerformanceMac()
        try await mac.session.connect()
        _ = try await mac.session.requestRemoteDisplaySize(
            pixelWidth: 2384, pixelHeight: 1456, pointWidth: 1192, pointHeight: 728)
        try await mac.runMediaGeneration()
        let requests = await mac.displayRequests(count: 1)
        XCTAssertEqual(requests.count, 1)
        try await mac.runMediaGeneration()
        let settled = await mac.displayChangeSettles()
        XCTAssertTrue(settled)
        return mac
    }

    func testLateFirstDecoderUsesNegotiatedTilesWhileNextDisplayIsPending() async throws {
        let mac = await ScriptedHighPerformanceMac()
        try await mac.session.connect()
        _ = try await mac.session.requestRemoteDisplaySize(
            pixelWidth: 5120, pixelHeight: 2880, pointWidth: 5120, pointHeight: 2880)
        try await mac.runMediaGeneration()
        let requests = await mac.displayRequests(count: 1)
        XCTAssertEqual(requests.count, 1)
        let requested = await mac.session.currentAppleMediaTilesPerFrame
        let initial = await mac.session.appleMediaDecoderTilesPerFrame
        XCTAssertEqual(requested, 4)
        XCTAssertEqual(initial, 1)
        _ = try await mac.sendMediaMessageOne()
        let replacement = await mac.session.appleMediaDecoderTilesPerFrame
        XCTAssertEqual(replacement, 4)
        await mac.session.disconnect()
    }

    func testLateDecoderDrainsOnlyPacketsFromCurrentNegotiation() async throws {
        let mac = try await connectedVirtualDisplay()
        // The scripted Mac sent SSRC 0x1001 and then 0x1002 before any
        // decoder was installed. Only the second has current parameter sets.
        let packets = AsyncStream<Data>.makeStream()
        await mac.session.setAppleMediaRoutedRTPSink { data, _ in
            packets.continuation.yield(data)
        }
        // Settlement tracks ingress. The startup reorder hold may still
        // be running, so collect through delivery of the new source.
        let sources = await Self.withTimeout(seconds: 2) {
            var received: [UInt32] = []
            for await packet in packets.stream {
                let source = packet.dropFirst(8).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                received.append(source)
                if source == 0x1002 { break }
            }
            return received
        }
        packets.continuation.finish()
        XCTAssertEqual(sources, [0x1002])
        await mac.session.disconnect()
    }

    func testRepeatedDecoderInstallDoesNotNotifyAudioOfGenerationChange() async throws {
        let mac = try await connectedVirtualDisplay()
        let events = AsyncStream<String>.makeStream()
        let onChange: @Sendable (UInt64, Int) -> Void = { generation, tiles in
            events.continuation.yield("change \(generation) \(tiles)")
        }
        await mac.session.setAppleMediaGenerationSink(onChange)
        _ = try await mac.session.requestRemoteDisplaySize(
            pixelWidth: 5120, pixelHeight: 2880, pointWidth: 5120, pointHeight: 2880)
        for _ in 0..<2 {
            await mac.session.installAppleMediaGenerationSink(
                initializingDecoder: { generation, tiles in
                    events.continuation.yield("decoder \(generation) \(tiles)")
                },
                onChange: onChange)
        }
        _ = try await mac.sendMediaMessageOne()
        events.continuation.finish()
        var observed: [String] = []
        for await event in events.stream { observed.append(event) }
        XCTAssertEqual(observed, ["decoder 2 1", "decoder 2 1", "change 3 4"])
        await mac.session.disconnect()
    }

    private static func resizeGenerations(
        _ session: TransportSession, count: Int
    ) async -> [UInt64?]? {
        await withTimeout(seconds: 3) {
            var result: [UInt64?] = []
            for await event in session.events {
                guard case .framebufferUpdate(let rects) = event else { continue }
                for (rect, _) in rects where rect.isSuccessfulDesktopResize {
                    result.append(rect.virtualDisplayRequestGeneration)
                }
                try? await session.finishFramebufferUpdate()
                if result.count == count { break }
            }
            return result
        }
    }

    func testQueuedDisplayWriteDoesNotAdvanceIncomingResizeGeneration() async throws {
        let mac = try await connectedVirtualDisplay()

        await mac.connection.holdSends()
        // If a regression causes parsing to issue another control write,
        // release the writer so the assertions can fail instead of hanging.
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            await mac.connection.releaseSends()
        }
        defer { timeout.cancel() }
        let input = Task { try await mac.session.sendKeyEvent(downFlag: false, key: 65) }
        let held = await Self.waitUntil { await mac.connection.heldSendCount == 1 }
        XCTAssertTrue(held)
        let resize = Task {
            try await mac.session.requestRemoteDisplaySize(
                pixelWidth: 5120, pixelHeight: 2880, pointWidth: 5120, pointHeight: 2880)
        }
        let queued = await Self.waitUntil { await !mac.session.isAppleRemoteDisplayResizeSettled }
        XCTAssertTrue(queued)
        let currentTiles = await mac.session.currentAppleMediaTilesPerFrame
        XCTAssertEqual(currentTiles, 1)
        // No part of the resize command has reached the scripted Mac.
        // Parse the old desktop while the unrelated input owns the writer.
        let oldSize = Self.framebufferUpdate([(
            Self.rectangleHeader(x: 0, y: 0, width: 2384, height: 1456,
                                 encoding: Encoding.desktopSize.rawValue), Data()
        )])
        try await mac.session.ingestAppleDecryptedRFBPayload(oldSize)
        await mac.connection.releaseSends()
        try await input.value
        _ = try await resize.value
        let generations = await Self.resizeGenerations(mac.session, count: 1)
        XCTAssertEqual(generations, [1])
        XCTAssertEqual(mac.session.latestVirtualDisplayRequest?.generation, 2)
        XCTAssertEqual(mac.session.latestVirtualDisplayRequest?.mediaGeneration, 3)
        let nextTiles = await mac.session.currentAppleMediaTilesPerFrame
        XCTAssertEqual(nextTiles, 4)
        await mac.session.disconnect()
    }

    func testFragmentedDecryptedResizeKeepsGenerationAcrossDisplayRequests() async throws {
        let mac = try await connectedVirtualDisplay()
        XCTAssertEqual(mac.session.latestVirtualDisplayRequest?.generation, 1)

        let resize = Self.rectangleHeader(
            x: 0, y: 0, width: 2384, height: 1456, encoding: Encoding.desktopSize.rawValue)
        let pixel = Self.rectangleHeader(
            x: 0, y: 0, width: 1, height: 1, encoding: Encoding.raw.rawValue)
        let batch = Self.framebufferUpdate([(resize, Data()), (pixel, Data(repeating: 0, count: 4))])
        // The resize is complete, but the next rectangle needs one more byte.
        try await mac.session.ingestAppleDecryptedRFBPayload(batch.dropLast())
        _ = try await mac.session.requestRemoteDisplaySize(
            pixelWidth: 5120, pixelHeight: 2880, pointWidth: 5120, pointHeight: 2880)
        XCTAssertEqual(mac.session.latestVirtualDisplayRequest?.generation, 2)
        // Finish the first batch and parse an identical new one in the same record.
        try await mac.session.ingestAppleDecryptedRFBPayload(Data(batch.suffix(1)) + batch)
        let generations = await Self.resizeGenerations(mac.session, count: 2)
        await mac.session.disconnect()
        XCTAssertEqual(generations, [1, 2])
    }

    func testDecryptedFramebufferUpdateBudgetKeepsOriginalGeometryAcrossResize() async throws {
        let mac = try await connectedVirtualDisplay()
        let resize = Self.rectangleHeader(
            x: 0, y: 0, width: 6016, height: 3384, encoding: Encoding.desktopSize.rawValue)
        try await mac.session.ingestAppleDecryptedRFBPayload(
            Self.framebufferUpdate([(resize, Data())]))

        // This 6K Raw body fits the original budget but exceeds the 1080p
        // floor. Split its header and then reparse it with a partial body.
        let raw = Self.rectangleHeader(
            x: 0, y: 0, width: 6016, height: 3384, encoding: Encoding.raw.rawValue)
        let update = Self.framebufferUpdate([(raw, Data())])
        try await mac.session.ingestAppleDecryptedRFBPayload(update.dropLast())
        _ = try await mac.session.requestRemoteDisplaySize(
            pixelWidth: 1920, pixelHeight: 1080, pointWidth: 1920, pointHeight: 1080)
        XCTAssertEqual(mac.session.latestVirtualDisplayRequest?.generation, 2)
        try await mac.session.ingestAppleDecryptedRFBPayload(Data(update.suffix(1)))
        try await mac.session.ingestAppleDecryptedRFBPayload(Data([0, 0, 0, 0]))
        await mac.session.disconnect()
    }

    func testPlaintextFramebufferUpdateKeepsRectangleLimitsAcrossCreditWait() async throws {
        for encoding: Encoding in [.raw, .zlib, .zrle, .appleMultiVariantScreenshare] {
            let mac = try await connectedVirtualDisplay()
            // Announce a 6K desktop and fill the credit window with one tile.
            let tile = Self.rectangleHeader(
                x: 0, y: 0, width: 1024, height: 1024, encoding: Encoding.raw.rawValue)
            let resize = Self.rectangleHeader(
                x: 0, y: 0, width: 6016, height: 3384, encoding: Encoding.desktopSize.rawValue)
            let first = Self.framebufferUpdate([
                (tile, Data(repeating: 0, count: 4 * 1024 * 1024)), (resize, Data()),
            ])
            let baseline = await mac.session.statisticsSnapshot()
            await mac.connection.enqueueServerBytes(first)
            let delivered = await Self.waitUntil {
                await mac.session.statisticsSnapshot().framebufferUpdateCount > baseline.framebufferUpdateCount
            }
            XCTAssertTrue(delivered)

            // Send just the next message type. The plaintext reader captures
            // its geometry and waits for credit before reading the header.
            await mac.connection.enqueueServerBytes(Data([0]))
            let waiting = await Self.waitUntil {
                await mac.session.statisticsSnapshot().controlChannelBytesReceived
                    > baseline.controlChannelBytesReceived + UInt64(first.count)
            }
            XCTAssertTrue(waiting)
            _ = try await mac.session.requestRemoteDisplaySize(
                pixelWidth: 1920, pixelHeight: 1080, pointWidth: 1920, pointHeight: 1080)
            XCTAssertEqual(mac.session.latestVirtualDisplayRequest?.generation, 2)

            // The declared body exceeds the new 64 MiB limit. Omit it and
            // verify that the reader requests it after the old tile is acknowledged.
            let header = Self.rectangleHeader(
                x: 0, y: 0, width: 6016, height: 3384, encoding: encoding.rawValue)
            let prefix = encoding == .raw ? Data() : Self.uint32Bytes(6016 * 3384 * 4)
            let next = Self.framebufferUpdate([(header, prefix)])
            await mac.connection.enqueueServerBytes(next.dropFirst())
            let generations = await Self.resizeGenerations(mac.session, count: 1)
            XCTAssertEqual(generations, [1])
            let readingBody = await Self.waitUntil { await mac.connection.hasPendingRead }
            await mac.session.disconnect()
            XCTAssertTrue(readingBody, "Rejected the in-flight \(encoding) rectangle after a shrink")
        }
    }

    func testStagedRemoteDisplayRequestMarksResizeUnsettled() async throws {
        let states = LockedResizeSettledStates()
        let session = TransportSession(
            host: "display.test",
            port: 5900,
            password: "",
            preferredEncodings: [.appleH264, .raw],
            requestsVirtualDisplays: true)
        await session.setAppleRemoteDisplayResizeSettledSink {
            states.append($0)
        }

        XCTAssertEqual(states.snapshot(), [true])
        let disposition = try await session.requestRemoteDisplaySize(
            pixelWidth: 2048,
            pixelHeight: 1536,
            pointWidth: 1024,
            pointHeight: 768)

        XCTAssertEqual(disposition, .waitingForServerSupport)
        XCTAssertEqual(states.snapshot(), [true, false])
    }

    /// Standard Match Client on a Mac: command 29 goes out right after
    /// ServerInit, a newer size waits for DisplayInfo2, and the announced
    /// display becomes a DesktopSize followed by a full-frame request.
    func testAppleStandardMatchClientAdoptsVirtualDisplayFromDisplayInfo2() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.appleServerInitMessage(
            width: 6,
            height: 4,
            name: "Standard Mac",
            flags: 0x52,
            serverCommands: [AppleServerCapabilities.displayConfigurationCommand]))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "standard-match.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            requestsVirtualDisplays: true,
            connection: connection)
        await session.setVirtualDisplayReleaseTiming(
            timeout: .milliseconds(20), wakeSettle: .zero)
        let staged = try await session.requestRemoteDisplaySize(
            pixelWidth: 4, pixelHeight: 2, pointWidth: 2, pointHeight: 1)
        XCTAssertEqual(staged, .waitingForServerSupport)
        try await session.connect()

        let displayName = Data("rootshell Virtual Display".utf8)
        var sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: displayName, in: sent), 1)
        let settledAfterSend = await session.isAppleRemoteDisplayResizeSettled
        XCTAssertFalse(settledAfterSend)

        let queued = try await session.requestRemoteDisplaySize(
            pixelWidth: 8, pixelHeight: 4, pointWidth: 4, pointHeight: 2)
        XCTAssertEqual(queued, .appleVirtualDisplay)
        sent = await connection.sentBytes()
        XCTAssertEqual(
            Self.occurrenceCount(of: displayName, in: sent), 1,
            "A newer size must wait for the in-flight display change")

        let updateTask = Task { () -> [FramebufferRect]? in
            for await event in session.events {
                guard case .framebufferUpdate(let rects) = event else { continue }
                try? await session.finishFramebufferUpdate()
                return rects.map(\.0)
            }
            return nil
        }
        let virtualDisplay = AppleDisplayInfo(
            displayIndex: 32, originX: 0, originY: 0,
            width: 4, height: 2, flags: 0)
        await connection.enqueueServerBytes(Self.framebufferUpdate([(
            Self.rectangleHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1105),
            appleDisplayInfo2TestPayload(displays: [virtualDisplay])
        )]))
        let rects = await Self.withTimeout(seconds: 2) {
            await updateTask.value
        } ?? nil

        XCTAssertEqual(
            rects?.last,
            FramebufferRect(x: 0, y: 0, width: 4, height: 2, encoding: .desktopSize))
        let fullFrame = ClientMessage.framebufferUpdateRequest(
            incremental: false, x: 0, y: 0, width: 4, height: 2).serialize()
        let sentQueuedAndFullFrame = await Self.waitUntil {
            let bytes = await connection.sentBytes()
            return Self.occurrenceCount(of: displayName, in: bytes) == 2
                && Self.occurrenceCount(of: fullFrame, in: bytes) == 1
        }
        XCTAssertTrue(sentQueuedAndFullFrame)
        var setDisplay = Data([0x0d, 0x00, 0x00, 0x00])
        setDisplay.append(Self.uint32Bytes(virtualDisplay.displayIndex))
        sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: setDisplay, in: sent), 0)
        await session.disconnect()
    }

    /// The request of one Standard virtual display, written out by hand.
    func testAppleStandardVirtualDisplayRequestBytes() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.appleServerInitMessage(
            width: 6,
            height: 4,
            name: "Standard Mac",
            flags: 0x52,
            serverCommands: [AppleServerCapabilities.displayConfigurationCommand]))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "standard-bytes.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            requestsVirtualDisplays: true,
            connection: connection)
        await session.setVirtualDisplayReleaseTiming(
            timeout: .milliseconds(20), wakeSettle: .zero)
        _ = try await session.requestRemoteDisplaySize(
            pixelWidth: 3632, pixelHeight: 2272, pointWidth: 1816, pointHeight: 1136)
        try await session.connect()

        var expected = Data([0x1d, 0x00, 0x00, 0xc0, 0x00, 0x01, 0x00, 0x01, 0, 0, 0, 0])
        expected.append(contentsOf: [0x00, 0xb8])
        let name = Data("rootshell Virtual Display".utf8)
        expected.append(name + Data(repeating: 0, count: 120 - name.count))
        expected.append(contentsOf: [0, 0, 0, 1, 0, 0, 0, 0]) // Dynamic Resolution, attributes
        expected.append(contentsOf: [0x43, 0xd1, 0xaa, 0x5b, 0x43, 0x83, 0x28, 0x08]) // millimeters
        expected.append(contentsOf: [0, 0, 0x20, 0, 0, 0, 0x20, 0]) // maximum 8192 x 8192
        expected.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 7, 0, 1])
        expected.append(contentsOf: [
            0x00, 0x00, 0x0e, 0x30, 0x00, 0x00, 0x08, 0xe0,
            0x00, 0x00, 0x07, 0x18, 0x00, 0x00, 0x04, 0x70,
        ])
        expected.append(contentsOf: [0x40, 0x4e, 0, 0, 0, 0, 0, 0]) // 60 Hz
        expected.append(contentsOf: [0, 0, 0, 0]) // mode flags
        let sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: expected, in: sent), 1)
        await session.disconnect()
    }

    /// Absolute control rides ahead of the first command 29, stays held while
    /// a queued change follows, and is released once after the last settles.
    func testAppleMatchClientHoldsAbsoluteControlAcrossBackToBackChanges() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.appleServerInitMessage(
            width: 6,
            height: 4,
            name: "Standard Mac",
            flags: 0x52,
            serverCommands: [AppleServerCapabilities.displayConfigurationCommand]))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "absolute-control.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            requestsVirtualDisplays: true,
            connection: connection)
        await session.setVirtualDisplayReleaseTiming(
            timeout: .milliseconds(20), wakeSettle: .zero)
        await session.setAbsoluteControlTiming(
            release: .milliseconds(100), maximumHold: .seconds(10))
        _ = try await session.requestRemoteDisplaySize(
            pixelWidth: 4, pixelHeight: 2, pointWidth: 2, pointHeight: 1)
        try await session.connect()

        let absolute = Data([10, 0, 0, 2])
        let control = Data([10, 0, 0, 1])
        let displayName = Data("rootshell Virtual Display".utf8)
        var sent = await connection.sentBytes()
        let modeIndex = try XCTUnwrap(sent.firstRange(of: absolute)?.lowerBound)
        let displayIndex = try XCTUnwrap(sent.firstRange(of: displayName)?.lowerBound)
        XCTAssertLessThan(modeIndex, displayIndex)

        _ = try await session.requestRemoteDisplaySize(
            pixelWidth: 8, pixelHeight: 4, pointWidth: 4, pointHeight: 2)
        let updates = Task {
            for await event in session.events {
                guard case .framebufferUpdate = event else { continue }
                try? await session.finishFramebufferUpdate()
            }
        }
        defer { updates.cancel() }
        await connection.enqueueServerBytes(Self.framebufferUpdate([(
            Self.rectangleHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1105),
            appleDisplayInfo2TestPayload(displays: [AppleDisplayInfo(
                displayIndex: 32, originX: 0, originY: 0,
                width: 4, height: 2, flags: 0)])
        )]))
        let sentQueued = await Self.waitUntil {
            Self.occurrenceCount(of: displayName, in: await connection.sentBytes()) == 2
        }
        XCTAssertTrue(sentQueued)
        try await Task.sleep(for: .milliseconds(300))
        sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: absolute, in: sent), 1)
        XCTAssertEqual(
            Self.occurrenceCount(of: control, in: sent), 0,
            "Control must stay absolute while the queued change is in flight")

        await connection.enqueueServerBytes(Self.framebufferUpdate([(
            Self.rectangleHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1105),
            appleDisplayInfo2TestPayload(displays: [AppleDisplayInfo(
                displayIndex: 32, originX: 0, originY: 0,
                width: 8, height: 4, flags: 0)])
        )]))
        let released = await Self.waitUntil {
            Self.occurrenceCount(of: control, in: await connection.sentBytes()) == 1
        }
        XCTAssertTrue(released)
        try await Task.sleep(for: .milliseconds(200))
        sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: absolute, in: sent), 1)
        XCTAssertEqual(Self.occurrenceCount(of: control, in: sent), 1)
        await session.disconnect()
    }

    /// Without the ServerInit absolute-control flag no control mode is sent.
    func testAppleMatchClientSkipsAbsoluteControlWithoutPermission() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.appleServerInitMessage(
            width: 6,
            height: 4,
            name: "Standard Mac",
            flags: 0x50,
            serverCommands: [AppleServerCapabilities.displayConfigurationCommand]))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "no-absolute-control.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            requestsVirtualDisplays: true,
            connection: connection)
        await session.setVirtualDisplayReleaseTiming(
            timeout: .milliseconds(20), wakeSettle: .zero)
        _ = try await session.requestRemoteDisplaySize(
            pixelWidth: 4, pixelHeight: 2, pointWidth: 2, pointHeight: 1)
        try await session.connect()

        let sent = await connection.sentBytes()
        XCTAssertEqual(
            Self.occurrenceCount(of: Data("rootshell Virtual Display".utf8), in: sent), 1)
        XCTAssertEqual(Self.occurrenceCount(of: Data([10, 0, 0, 2]), in: sent), 0)
        await session.disconnect()
    }

    /// A resize that reaches the actor while the previous command 29 is still
    /// being written must queue, not send a second command.
    func testAppleStandardMatchClientQueuesResizeDuringSuspendedWrite() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.appleServerInitMessage(
            width: 6,
            height: 4,
            name: "Standard Mac",
            flags: 0x52,
            serverCommands: [AppleServerCapabilities.displayConfigurationCommand]))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "standard-reentrancy.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            requestsVirtualDisplays: true,
            connection: connection)
        await session.setVirtualDisplayReleaseTiming(
            timeout: .milliseconds(20), wakeSettle: .zero)
        try await session.connect()

        await connection.holdSends()
        let first = Task {
            try await session.requestRemoteDisplaySize(
                pixelWidth: 4, pixelHeight: 2, pointWidth: 2, pointHeight: 1)
        }
        let firstWriteHeld = await Self.waitUntil {
            await connection.heldSendCount == 1
        }
        XCTAssertTrue(firstWriteHeld)

        let second = Task {
            try await session.requestRemoteDisplaySize(
                pixelWidth: 8, pixelHeight: 4, pointWidth: 4, pointHeight: 2)
        }
        let secondWriteStarted = await Self.waitUntil(timeout: .milliseconds(300)) {
            await connection.heldSendCount > 1
        }
        XCTAssertFalse(secondWriteStarted, "The second size must queue behind the first")

        await connection.releaseSends()
        _ = try await first.value
        let secondDisposition = try await second.value
        XCTAssertEqual(secondDisposition, .appleVirtualDisplay)
        let displayName = Data("rootshell Virtual Display".utf8)
        var sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: displayName, in: sent), 1)

        let firstDisplay = AppleDisplayInfo(
            displayIndex: 32, originX: 0, originY: 0,
            width: 4, height: 2, flags: 0)
        await connection.enqueueServerBytes(Self.framebufferUpdate([(
            Self.rectangleHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1105),
            appleDisplayInfo2TestPayload(displays: [firstDisplay])
        )]))
        let sentQueued = await Self.waitUntil {
            Self.occurrenceCount(
                of: displayName, in: await connection.sentBytes()) == 2
        }
        XCTAssertTrue(sentQueued)
        sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: displayName, in: sent), 2)
        await session.disconnect()
    }

    /// The unanswered-request timeout starts only once the write completes:
    /// a write held past it must not let the queued size overlap it.
    func testAppleStandardMatchClientTimeoutWaitsForSlowWrite() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.appleServerInitMessage(
            width: 6,
            height: 4,
            name: "Standard Mac",
            flags: 0x52,
            serverCommands: [AppleServerCapabilities.displayConfigurationCommand]))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "standard-slow-write.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            requestsVirtualDisplays: true,
            connection: connection)
        await session.setVirtualDisplayReleaseTiming(
            timeout: .milliseconds(20), wakeSettle: .zero)
        await session.setStandardVirtualDisplayTimeout(.milliseconds(50))
        try await session.connect()

        await connection.holdSends()
        let first = Task {
            try await session.requestRemoteDisplaySize(
                pixelWidth: 4, pixelHeight: 2, pointWidth: 2, pointHeight: 1)
        }
        let firstWriteHeld = await Self.waitUntil {
            await connection.heldSendCount == 1
        }
        XCTAssertTrue(firstWriteHeld)
        let queued = try await session.requestRemoteDisplaySize(
            pixelWidth: 8, pixelHeight: 4, pointWidth: 4, pointHeight: 2)
        XCTAssertEqual(queued, .appleVirtualDisplay)

        let overlapped = await Self.waitUntil(timeout: .milliseconds(400)) {
            await connection.heldSendCount > 1
        }
        XCTAssertFalse(overlapped, "A held write must not time out")

        await connection.releaseSends()
        _ = try await first.value
        let displayName = Data("rootshell Virtual Display".utf8)
        // No DisplayInfo2 arrives, so the timeout armed after the write
        // releases the queued size.
        let sentQueued = await Self.waitUntil {
            Self.occurrenceCount(
                of: displayName, in: await connection.sentBytes()) == 2
        }
        XCTAssertTrue(sentQueued)
        await session.disconnect()
    }

    /// The Mac removes a Standard viewer's virtual display at disconnect only
    /// once that viewer has asked for a media stream, and it wakes its display
    /// before answering. The connection must stay open until the answer.
    func testAppleStandardMatchClientAsksForDisplayReleaseBeforeClosing() async throws {
        let (session, connection) = try await Self.standardMatchClientSession(
            host: "standard-release.test")
        let sentBeforeDisconnect = await connection.sentBytes().count

        let closed = CompletionFlag()
        Task {
            await session.disconnect()
            await closed.set()
        }
        let request = ClientMessage.appleMediaStreamRequest.serialize()
        let asked = await Self.waitUntil {
            await connection.sentBytes().dropFirst(sentBeforeDisconnect).suffix(request.count)
                == request
        }
        XCTAssertTrue(asked)
        let release = Data(await connection.sentBytes().dropFirst(sentBeforeDisconnect))
        // SetEncodings leads with encoding 1010, which the request depends on.
        XCTAssertEqual(release.prefix(2), Data([0x02, 0x00]))
        XCTAssertEqual(
            Data(release.dropFirst(4).prefix(4)),
            Self.uint32Bytes(UInt32(bitPattern: Encoding.appleH264.rawValue)))

        let closedEarly = await Self.waitUntil(timeout: .milliseconds(300)) {
            await closed.isSet
        }
        XCTAssertFalse(closedEarly, "The connection must wait for the Mac's answer")

        var mediaMessageOne = Data(repeating: 0, count: 36)
        mediaMessageOne[1] = 1 // version 1
        mediaMessageOne[3] = 1 // message 1
        var framedMediaMessage = Data([0, UInt8(mediaMessageOne.count)])
        framedMediaMessage.append(mediaMessageOne)
        await connection.enqueueServerBytes(Self.framebufferUpdate([(
            Self.rectangleHeader(
                x: 0, y: 0, width: 0, height: 0,
                encoding: Encoding.appleH264.rawValue),
            framedMediaMessage,
        )]))
        let closedAfterAnswer = await Self.waitUntil { await closed.isSet }
        XCTAssertTrue(closedAfterAnswer)
        // The answer is a confirmation only: no media negotiation follows.
        let sentAfterAnswer = await connection.sentBytes()
        XCTAssertEqual(sentAfterAnswer.count, sentBeforeDisconnect + release.count)
    }

    func testAppleStandardMatchClientClosesWhenDisplayReleaseGoesUnanswered() async throws {
        let (session, connection) = try await Self.standardMatchClientSession(
            host: "standard-release-timeout.test")
        await session.setVirtualDisplayReleaseTiming(
            timeout: .milliseconds(50), wakeSettle: .zero)

        let closed = await Self.withTimeout(seconds: 2) {
            await session.disconnect()
            return true
        }
        XCTAssertEqual(closed, true)
        let request = ClientMessage.appleMediaStreamRequest.serialize()
        let sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: request, in: sent), 1)
    }

    /// With no virtual display there is nothing for the Mac to release.
    func testAppleStandardSessionWithoutVirtualDisplayClosesAtOnce() async throws {
        let (session, connection) = try await Self.standardMatchClientSession(
            host: "standard-no-release.test", requestsDisplay: false)
        let sentBeforeDisconnect = await connection.sentBytes().count

        let closed = await Self.withTimeout(seconds: 1) {
            await session.disconnect()
            return true
        }
        XCTAssertEqual(closed, true)
        let sentAfterDisconnect = await connection.sentBytes().count
        XCTAssertEqual(sentAfterDisconnect, sentBeforeDisconnect)
    }

    private actor CompletionFlag {
        private(set) var isSet = false
        func set() { isSet = true }
    }

    private static func standardMatchClientSession(
        host: String,
        requestsDisplay: Bool = true
    ) async throws -> (TransportSession, ScriptedRFBConnection) {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(appleServerInitMessage(
            width: 6,
            height: 4,
            name: "Standard Mac",
            flags: 0x52,
            serverCommands: [AppleServerCapabilities.displayConfigurationCommand]))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: host,
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            requestsVirtualDisplays: true,
            connection: connection)
        if requestsDisplay {
            _ = try await session.requestRemoteDisplaySize(
                pixelWidth: 4, pixelHeight: 2, pointWidth: 2, pointHeight: 1)
        }
        try await session.connect()
        return (session, connection)
    }

    /// Without Apple's capability bitmap, Match Client is SetDesktopSize only,
    /// and only after the server announces ExtendedDesktopSize.
    func testConventionalServerMatchClientNeverSendsAppleDisplayCommand() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_8.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(width: 6, height: 4, name: "conventional"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "conventional-match.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            requestsVirtualDisplays: true,
            connection: connection)
        let staged = try await session.requestRemoteDisplaySize(
            pixelWidth: 4, pixelHeight: 2, pointWidth: 2, pointHeight: 1)
        XCTAssertEqual(staged, .waitingForServerSupport)
        try await session.connect()

        let setDesktopSize = ClientMessage.setDesktopSize(SetDesktopSizeRequest(
            width: 4, height: 2,
            screens: [SetDesktopSizeScreen(id: 7, width: 4, height: 2)])).serialize()
        var sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: setDesktopSize, in: sent), 0)

        var layout = Data([1, 0, 0, 0])
        layout.append(Self.uint32Bytes(7))
        layout.append(contentsOf: [0, 0, 0, 0, 0, 6, 0, 4])
        layout.append(Self.uint32Bytes(0))
        await connection.enqueueServerBytes(Self.framebufferUpdate([(
            Self.rectangleHeader(
                x: 0, y: 0, width: 6, height: 4,
                encoding: Encoding.extendedDesktopSize.rawValue),
            layout
        )]))

        let sentSetDesktopSize = await Self.waitUntil {
            Self.occurrenceCount(
                of: setDesktopSize, in: await connection.sentBytes()) == 1
        }
        XCTAssertTrue(sentSetDesktopSize)
        sent = await connection.sentBytes()
        XCTAssertEqual(
            Self.occurrenceCount(of: Data("rootshell Virtual Display".utf8), in: sent), 0)
        await session.disconnect()
    }

    /// neatvnc (wayvnc) answers a SetDesktopSize it refuses with the client's
    /// requested layout and a nonzero status. That echo is not the server's
    /// geometry: adopting it maps every tap against a desktop that does not
    /// exist (issue #16). The accepted layout must stay in force.
    func testRejectedSetDesktopSizeKeepsAcceptedLayout() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_8.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(width: 1920, height: 1080, name: "wayvnc"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "wayvnc.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            requestsVirtualDisplays: true,
            connection: connection)
        _ = try await session.requestRemoteDisplaySize(
            pixelWidth: 1080, pixelHeight: 2400, pointWidth: 360, pointHeight: 800)
        try await session.connect()

        func layoutPayload(id: UInt32, width: UInt16, height: UInt16) -> Data {
            var layout = Data([1, 0, 0, 0])
            layout.append(Self.uint32Bytes(id))
            layout.append(contentsOf: [
                0, 0, 0, 0,
                UInt8(width >> 8), UInt8(width & 0xff),
                UInt8(height >> 8), UInt8(height & 0xff),
            ])
            layout.append(Self.uint32Bytes(0))
            return layout
        }

        await connection.enqueueServerBytes(Self.framebufferUpdate([(
            Self.rectangleHeader(
                x: 0, y: 0, width: 1920, height: 1080,
                encoding: Encoding.extendedDesktopSize.rawValue),
            layoutPayload(id: 7, width: 1920, height: 1080)
        )]))
        let firstRequest = ClientMessage.setDesktopSize(SetDesktopSizeRequest(
            width: 1080, height: 2400,
            screens: [SetDesktopSizeScreen(id: 7, width: 1080, height: 2400)])).serialize()
        let sentFirstRequest = await Self.waitUntil {
            Self.occurrenceCount(
                of: firstRequest, in: await connection.sentBytes()) == 1
        }
        XCTAssertTrue(sentFirstRequest)

        // reason 1 (this client's request), status 1 (resize prohibited),
        // carrying the requested geometry under a different screen id.
        await connection.enqueueServerBytes(Self.framebufferUpdate([(
            Self.rectangleHeader(
                x: 1, y: 1, width: 1080, height: 2400,
                encoding: Encoding.extendedDesktopSize.rawValue),
            layoutPayload(id: 9, width: 1080, height: 2400)
        )]))

        let observed = await Self.withTimeout(seconds: 2) {
            var layouts: [ExtendedDesktopSizePayload] = []
            var updates: [[(FramebufferRect, Data)]] = []
            for await event in session.events {
                switch event {
                case .desktopLayout(let layout):
                    layouts.append(layout)
                case .framebufferUpdate(let rects):
                    updates.append(rects)
                    if updates.count == 2 {
                        return (layouts, updates.last?.first?.0)
                    }
                default:
                    break
                }
            }
            return (layouts, nil)
        }
        let (layouts, rejection) = try XCTUnwrap(observed)
        XCTAssertEqual(layouts.map { $0.screens.map(\.id) }, [[7]])
        XCTAssertEqual(layouts.first?.screens.first?.width, 1920)
        XCTAssertEqual(layouts.first?.screens.first?.height, 1080)
        XCTAssertEqual(rejection?.isSuccessfulDesktopResize, false)

        // A later request still targets the screen the server reported, not
        // the id from the rejected echo.
        _ = try await session.requestRemoteDisplaySize(
            pixelWidth: 2400, pixelHeight: 1080, pointWidth: 800, pointHeight: 360)
        let followUp = ClientMessage.setDesktopSize(SetDesktopSizeRequest(
            width: 2400, height: 1080,
            screens: [SetDesktopSizeScreen(id: 7, width: 2400, height: 1080)])).serialize()
        let sentFollowUp = await Self.waitUntil {
            Self.occurrenceCount(of: followUp, in: await connection.sentBytes()) == 1
        }
        XCTAssertTrue(sentFollowUp)
        await session.disconnect()
    }

    /// `portableEncodings` rewrites the list for conventional servers rather
    /// than adding to it, so it has to honour the server-rendered choice too.
    /// Asserting the whole byte stream proves nothing else shifted with it.
    func testServerRenderedCursorOmitsCursorEncodingsForConventionalServer() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_3.wireBytes()
        script.append(contentsOf: [0, 0, 0, SecurityType.none.rawValue])
        script.append(Self.serverInitMessage(
            width: 640, height: 480, name: "legacy-linux"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "legacy-linux.test",
            port: 5900,
            password: "",
            preferredEncodings: [.copyRect, .raw],
            serverRendersCursor: true,
            connection: connection)
        try await session.connect()

        var expected = ProtocolVersion.v3_3.wireBytes()
        expected.append(0x01) // ClientInit, immediately after the version.
        expected.append(ClientMessage.setPixelFormat(.bgra8888).serialize())
        expected.append(ClientMessage.setEncodings([
            .copyRect, .raw, .zrle, .zlib,
            .desktopSize, .extendedDesktopSize, .extendedClipboard,
        ]).serialize())
        expected.append(ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0, y: 0, width: 640, height: 480).serialize())
        let sent = await connection.sentBytes()
        XCTAssertEqual(sent, expected)
        await session.disconnect()
    }

    /// The Apple path keeps the configured list verbatim instead of rewriting
    /// it, so the suppression has to happen before that list is installed. A
    /// host that builds the transport itself takes the default encodings,
    /// which carry the portable cursor shapes.
    func testServerRenderedCursorOmitsCursorEncodingsFromDefaultAppleList() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: 640, height: 480, name: "apple-scripted"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            serverRendersCursor: true,
            connection: connection)
        try await session.connect()

        // The default list with the two portable cursor shapes taken out and
        // nothing else disturbed.
        let cursorless = ClientMessage.setEncodings([
            .copyRect, .raw,
            .desktopSize, .extendedDesktopSize,
            .encryptionInfo, .serverDisplayInfo,
            .mediaStreamOffer, .mediaStreamAnswer,
        ]).serialize()
        let withCursors = ClientMessage.setEncodings(
            ConnectionStateMachine.defaultPreferredEncodings).serialize()
        let sent = await connection.sentBytes()

        XCTAssertEqual(Self.occurrenceCount(of: cursorless, in: sent), 1)
        XCTAssertEqual(Self.occurrenceCount(of: withCursors, in: sent), 0)
        await session.disconnect()
    }

    func testRFB33ServerSelectedNoneDoesNotSendSecuritySelectionByte() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_3.wireBytes()
        script.append(contentsOf: [0, 0, 0, SecurityType.none.rawValue])
        script.append(Self.serverInitMessage(
            width: 640, height: 480, name: "legacy-linux"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "legacy-linux.test",
            port: 5900,
            password: "",
            preferredEncodings: [.copyRect, .raw],
            connection: connection)
        try await session.connect()

        var expected = ProtocolVersion.v3_3.wireBytes()
        expected.append(0x01) // ClientInit, immediately after the version.
        expected.append(ClientMessage.setPixelFormat(.bgra8888).serialize())
        expected.append(ClientMessage.setEncodings([
            .copyRect, .raw, .zrle, .zlib, .cursor, .xCursor,
            .desktopSize, .extendedDesktopSize, .extendedClipboard,
        ]).serialize())
        expected.append(ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0, y: 0, width: 640, height: 480).serialize())
        let sent = await connection.sentBytes()
        XCTAssertEqual(sent, expected)
        await session.disconnect()
    }

    func testRFB33RequireEncryptionStopsBeforeUnencryptedClientInit() async {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_3.wireBytes()
        script.append(contentsOf: [0, 0, 0, SecurityType.none.rawValue])
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "legacy-linux.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            connection: connection,
            securityPolicy: .requireEncryption)
        do {
            try await session.connect()
            XCTFail("Expected requireEncryption to reject RFB 3.3 None")
        } catch let error as VNCProtocolError {
            guard case .authenticationFailed = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Only the version response is allowed. In particular, no ClientInit
        // byte may be sent after the policy rejection.
        let sent = await connection.sentBytes()
        XCTAssertEqual(sent, ProtocolVersion.v3_3.wireBytes())
        await session.disconnect()
    }

    func testRFB37NoneSkipsSecurityResultWithoutReportingUnexpectedMessage() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_7.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        // RFB 3.7 None proceeds directly to ServerInit: there is no
        // SecurityResult between the security selection and this message.
        script.append(Self.serverInitMessage(
            width: 800, height: 600, name: "rfb37-none"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "linux.example",
            port: 5900,
            password: "",
            preferredEncodings: [.copyRect, .raw],
            connection: connection)
        try await session.connect()

        let reachedServerInitWithoutError = await Self.withTimeout(seconds: 2) {
            for await event in session.events {
                switch event {
                case .serverInit:
                    return true
                case .error:
                    return false
                default:
                    break
                }
            }
            return false
        }
        XCTAssertEqual(reachedServerInitWithoutError, true)

        var expected = ProtocolVersion.v3_7.wireBytes()
        expected.append(SecurityType.none.rawValue)
        expected.append(0x01) // ClientInit, with no intervening result.
        expected.append(ClientMessage.setPixelFormat(.bgra8888).serialize())
        expected.append(ClientMessage.setEncodings([
            .copyRect, .raw, .zrle, .zlib, .cursor, .xCursor,
            .desktopSize, .extendedDesktopSize, .extendedClipboard,
        ]).serialize())
        expected.append(ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0, y: 0, width: 800, height: 600).serialize())
        let sent = await connection.sentBytes()
        XCTAssertEqual(sent, expected)
        await session.disconnect()
    }

    func testRFB37VeNCryptConsumesSecurityResultAndPreservesLocalhostTLSIdentity() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_7.wireBytes()
        script.append(contentsOf: [1, SecurityType.vencrypt.rawValue])
        // VeNCrypt 0.2 accepted, with X509None as the sole subtype.
        script.append(contentsOf: [0, 2, 0, 1])
        script.append(Self.uint32Bytes(260))
        script.append(1) // Subtype accepted.
        script.append(contentsOf: [0, 0, 0, 0]) // RFB SecurityResult OK
        script.append(Self.serverInitMessage(
            width: 1024, height: 768, name: "rfb37-vencrypt"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "localhost",
            port: 5900,
            password: "",
            preferredEncodings: [.copyRect, .raw],
            connection: connection,
            securityPolicy: .requireEncryption)
        try await session.connect()

        // The transport may dial/media-route localhost over IPv4, but TLS
        // must validate the certificate against the user-entered identity.
        let tlsEndpoint = await connection.upgradedTLSEndpoint()
        XCTAssertEqual(tlsEndpoint?.0, "localhost")
        XCTAssertEqual(tlsEndpoint?.1, 5900)

        var expected = ProtocolVersion.v3_7.wireBytes()
        expected.append(SecurityType.vencrypt.rawValue)
        expected.append(contentsOf: [0, 2]) // VeNCrypt version
        expected.append(Self.uint32Bytes(260)) // X509None
        expected.append(0x01) // ClientInit follows SecurityResult.
        expected.append(ClientMessage.setPixelFormat(.bgra8888).serialize())
        expected.append(ClientMessage.setEncodings([
            .copyRect, .raw, .zrle, .zlib, .cursor, .xCursor,
            .desktopSize, .extendedDesktopSize, .extendedClipboard,
        ]).serialize())
        expected.append(ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0, y: 0, width: 1024, height: 768).serialize())
        let sent = await connection.sentBytes()
        XCTAssertEqual(sent, expected)
        await session.disconnect()
    }

    func testPlainRFB38HandshakeAndRawUpdateOverScriptedConnection() async throws {
        let connection = ScriptedRFBConnection()

        // Server script: version, one security type (None), SecurityResult OK,
        // then ServerInit. TransportSession reads these strictly in order.
        var script = Data("RFB 003.008\n".utf8)
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: 1024, height: 768, name: "scripted"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: [.copyRect, .raw],
            connection: connection)
        try await session.connect()

        // The complete client half of the handshake, byte for byte: version
        // echo, security selection, ClientInit, then the post-init burst.
        var expectedClientBytes = ProtocolVersion.v3_8.wireBytes()
        expectedClientBytes.append(SecurityType.none.rawValue)
        expectedClientBytes.append(0x01) // ClientInit: shared session
        expectedClientBytes.append(
            ClientMessage.setPixelFormat(.bgra8888).serialize())
        expectedClientBytes.append(ClientMessage.setEncodings([
            .copyRect, .raw, .zrle, .zlib, .cursor, .xCursor,
            .desktopSize, .extendedDesktopSize, .extendedClipboard,
        ]).serialize())
        expectedClientBytes.append(ClientMessage.framebufferUpdateRequest(
            incremental: false, x: 0, y: 0, width: 1024, height: 768
        ).serialize())
        let sent = await connection.sentBytes()
        XCTAssertEqual(sent, expectedClientBytes)

        // Raw-encoded FramebufferUpdate round trip through the read loop.
        let pixels = Data((1...8).map(UInt8.init)) // 2x1 at 4 bytes/pixel
        var update = Data([0, 0, 0, 1]) // type, padding, one rectangle
        update.append(Self.rectangleHeader(
            x: 0, y: 0, width: 2, height: 1, encoding: Encoding.raw.rawValue))
        update.append(pixels)
        await connection.enqueueServerBytes(update)

        let observed = await Self.withTimeout(seconds: 10) {
            () -> (ServerInit?, [(FramebufferRect, Data)]?) in
            var serverInit: ServerInit?
            for await event in session.events {
                switch event {
                case .serverInit(let received):
                    serverInit = received
                case .framebufferUpdate(let rects):
                    return (serverInit, rects)
                default:
                    break
                }
            }
            return (serverInit, nil)
        }

        let receivedServerInit = observed?.0
        let receivedUpdate = observed?.1
        XCTAssertNotNil(receivedUpdate)
        XCTAssertEqual(receivedServerInit?.framebufferWidth, 1024)
        XCTAssertEqual(receivedServerInit?.framebufferHeight, 768)
        XCTAssertEqual(receivedServerInit?.name, "scripted")
        XCTAssertEqual(receivedUpdate?.count, 1)
        XCTAssertEqual(
            receivedUpdate?.first?.0,
            FramebufferRect(x: 0, y: 0, width: 2, height: 1, encoding: .raw))
        XCTAssertEqual(receivedUpdate?.first?.1, pixels)

        await session.disconnect()
    }

    func testZeroSizedServerInitRecoversThroughDesktopSizeOnSameConnection() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_8.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: 0, height: 0, name: "deferred-capture"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "deferred-capture.test",
            port: 5900,
            password: "",
            preferredEncodings: [.copyRect, .raw],
            connection: connection)
        try await session.connect()

        let initialRequest = ClientMessage.framebufferUpdateRequest(
            incremental: false, x: 0, y: 0, width: 0, height: 0).serialize()
        let initialBytes = await connection.sentBytes()
        XCTAssertTrue(initialBytes.suffix(initialRequest.count)
            .elementsEqual(initialRequest))

        let width: UInt16 = 1280
        let height: UInt16 = 720
        await connection.enqueueServerBytes(Self.framebufferUpdate([(
            Self.rectangleHeader(
                x: 0, y: 0, width: width, height: height,
                encoding: Encoding.desktopSize.rawValue),
            Data(),
        )]))

        let resized = await Self.withTimeout(seconds: 2) {
            for await event in session.events {
                if case .framebufferUpdate(let rects) = event {
                    return rects.last?.0.isSuccessfulDesktopResize == true
                }
            }
            return false
        }
        XCTAssertEqual(resized, true)

        try await session.finishFramebufferUpdate()
        let incrementalRequest = ClientMessage.framebufferUpdateRequest(
            incremental: true,
            x: 0, y: 0, width: width, height: height).serialize()
        let sentPositiveRequest = await Self.waitUntil {
            let bytes = await connection.sentBytes()
            return bytes.suffix(incrementalRequest.count)
                .elementsEqual(incrementalRequest)
        }
        XCTAssertTrue(sentPositiveRequest)
        await session.disconnect()
    }

    /// An Apple-protocol server without DCT (wayshare) answers the initial
    /// request with portable rectangles; later requests must be incremental.
    func testAppleServerWithoutDCTFallsBackToIncrementalRequests() async throws {
        let connection = ScriptedRFBConnection()
        let width: UInt16 = 2
        let height: UInt16 = 2
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: width, height: height, name: "apple-no-dct"))
        script.append(Self.framebufferUpdate([
            (Self.rectangleHeader(
                x: 0, y: 0, width: width, height: 1,
                encoding: Encoding.raw.rawValue), Data(count: 8)),
            (Self.rectangleHeader(
                x: 0, y: 1, width: width, height: 1,
                encoding: Encoding.raw.rawValue), Data(count: 8)),
        ]))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "apple-no-dct.test",
            port: 5900,
            password: "",
            preferredEncodings: Self.appleDCTEncodings,
            displayCount: 1,
            connection: connection)
        let updateTask = Task {
            for await event in session.events {
                guard case .framebufferUpdate = event else { continue }
                try? await session.finishFramebufferUpdate()
                return true
            }
            return false
        }
        try await session.connect()
        let receivedUpdate = await updateTask.value
        XCTAssertTrue(receivedUpdate)

        let fullRequest = ClientMessage.framebufferUpdateRequest(
            incremental: false, x: 0, y: 0, width: width, height: height).serialize()
        let incrementalRequest = ClientMessage.framebufferUpdateRequest(
            incremental: true, x: 0, y: 0, width: width, height: height).serialize()
        let sentIncremental = await Self.waitUntil {
            let sent = await connection.sentBytes()
            return Self.occurrenceCount(of: incrementalRequest, in: sent) == 1
        }
        XCTAssertTrue(sentIncremental)
        let sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: fullRequest, in: sent), 1)
        await session.disconnect()
    }

    func testMagnificationUsesAppleGestureEnvelopeAndRespectsServerCapability() async throws {
        let servers: [(version: ProtocolVersion, commands: [UInt8]?, shouldSend: Bool)] = [
            (.apple, [0x17], true),
            (.apple, nil, true),
            (.apple, [], false),
            (.v3_8, nil, false),
        ]
        for (version, commands, shouldSend) in servers {
            let connection = ScriptedRFBConnection()
            var script = version.wireBytes()
            script.append(contentsOf: [1, SecurityType.none.rawValue])
            script.append(contentsOf: [0, 0, 0, 0])
            if let commands {
                script.append(Self.appleServerInitMessage(
                    width: 1024, height: 768, name: "Mac", flags: 0x52, serverCommands: commands))
            } else {
                script.append(Self.serverInitMessage(width: 1024, height: 768, name: "Desktop"))
            }
            await connection.enqueueServerBytes(script)

            let session = TransportSession(
                host: "remote.test", port: 5900, password: "",
                preferredEncodings: [.raw], connection: connection)
            try await session.connect()
            let beforePinch = await connection.sentBytes().count
            let phases: [AppleMagnifyEvent.Phase] = [.began, .changed, .cancelled]
            for phase in phases {
                try await session.sendMagnifyEvent(AppleMagnifyEvent(
                    magnification: phase == .changed ? 0.25 : 0,
                    x: 0x1234, y: 0x4321, phase: phase))
            }

            let bytes = await connection.sentBytes().dropFirst(beforePinch)
            if shouldSend {
                let marker = Data([
                    0x17, 0x00, 0x00, 0x0c, 0x00, 0x01, 0x00, 0x01,
                    0x00, 0x00, 0x00, 0x06, 0x12, 0x34, 0x43, 0x21,
                ])
                var expected = marker
                for phase in phases {
                    expected.append(ClientMessage.appleMagnifyEvent(AppleMagnifyEvent(
                        magnification: phase == .changed ? 0.25 : 0,
                        x: 0x1234, y: 0x4321, phase: phase)).serialize())
                }
                var endMarker = marker
                endMarker[7] = 0x02
                expected.append(endMarker)
                XCTAssertEqual(bytes, expected)
            } else {
                XCTAssertTrue(bytes.isEmpty)
            }
            await session.disconnect()
        }
    }

    /// Standard sessions identify as an Apple viewer and send viewer info, or
    /// the server neither accepts their text nor sends pasteboard notices.
    func testAppleStandardSendsViewerInfoAndPackedClipboard() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.appleServerInitMessage(
            width: 1920,
            height: 1080,
            name: "Standard Mac",
            flags: 0x52,
            serverCommands: [
                AppleServerCapabilities.viewerInfoCommand,
                AppleClipboardProtocol.packedScrapMessageType,
            ]))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "standard.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            connection: connection)
        try await session.connect()

        var expected = Data([0x81])
        expected.append(ClientMessage.appleViewerInfo(
            acceptedServerMessages: [0, 2, 3, 0x14, 0x1e, 0x1f, 0x20, 0x22]).serialize())
        expected.append(ClientMessage.setPixelFormat(.bgra8888).serialize())
        let handshakeBytes = ProtocolVersion.apple.wireBytes().count + 1
        let sent = await connection.sentBytes()
        XCTAssertEqual(
            Data(sent.dropFirst(handshakeBytes).prefix(expected.count)),
            expected)

        try await session.sendClipboardText("hello")
        let afterClipboard = await connection.sentBytes()
        let packed = try AppleClipboardProtocol.packedTextMessage("hello")
        XCTAssertEqual(Self.occurrenceCount(of: packed, in: afterClipboard), 1)
        XCTAssertEqual(Self.occurrenceCount(
            of: ClientMessage.clientCutText("hello").serialize(),
            in: afterClipboard), 0)
        await session.disconnect()
    }

    /// wayshare advertises viewer info only alongside High Performance.
    func testAppleStandardSkipsUnadvertisedViewerInfo() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.appleServerInitMessage(
            width: 1280,
            height: 800,
            name: "wayshare",
            flags: 0x20))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "wayshare.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            connection: connection)
        try await session.connect()

        var expected = Data([0x81])
        expected.append(ClientMessage.setPixelFormat(.bgra8888).serialize())
        let handshakeBytes = ProtocolVersion.apple.wireBytes().count + 1
        let sent = await connection.sentBytes()
        XCTAssertEqual(
            Data(sent.dropFirst(handshakeBytes).prefix(expected.count)),
            expected)
        await session.disconnect()
    }

    func testAppleStandardRunsSessionSelectionWhenServerAnnouncesIt() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.appleServerInitMessage(
            width: 1920,
            height: 1080,
            name: "Selecting Mac",
            flags: 0x54))
        script.append(Self.appleSessionActionAdvertisement(
            allowedActions: 0x0000_000f,
            machineName: "Selecting Mac"))
        script.append(contentsOf: [
            0x00, 0x50, // 80-byte result
            0x00, 0x01, // protocol version
            0x00, 0x00, // success
        ])
        script.append(Data(repeating: 0, count: 76))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "selecting.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            connection: connection)
        try await session.connect()

        var expected = Data([0x81])
        expected.append(Self.appleConsoleSessionSelectionMessage())
        expected.append(ClientMessage.setPixelFormat(.bgra8888).serialize())
        let handshakeBytes = ProtocolVersion.apple.wireBytes().count + 1
        let sent = await connection.sentBytes()
        XCTAssertEqual(
            Data(sent.dropFirst(handshakeBytes).prefix(expected.count)),
            expected)
        await session.disconnect()
    }

    // MARK: Session question

    private static func sessionQuestionScript(
        allowedActions: UInt32,
        security: SecurityType = .none
    ) -> Data {
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, security.rawValue])
        if security == .vncAuthentication { script.append(Data(repeating: 0x5a, count: 16)) }
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(appleServerInitMessage(
            width: 1920, height: 1080, name: "Shared Mac", flags: 0x56))
        script.append(appleSessionActionAdvertisement(
            allowedActions: allowedActions, machineName: "Someone"))
        script.append(contentsOf: [0x00, 0x50, 0x00, 0x01, 0x00, 0x00])
        script.append(Data(repeating: 0, count: 76))
        return script
    }

    private static func sessionQuestionSession(
        allowedActions: UInt32,
        preference: AppleSessionPreference
    ) async -> (ScriptedRFBConnection, TransportSession) {
        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(sessionQuestionScript(allowedActions: allowedActions))
        return (connection, TransportSession(
            host: "shared.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            connection: connection,
            appleSessionPreference: preference))
    }

    private func assertAnswer(
        _ action: UInt8, in sent: Data, authBytes: Int = 0, line: UInt = #line
    ) {
        var expected = Data([0xc1])
        expected.append(Self.appleConsoleSessionSelectionMessage(action: action))
        let start = ProtocolVersion.apple.wireBytes().count + 1 + authBytes
        XCTAssertEqual(Data(sent.dropFirst(start).prefix(expected.count)), expected, line: line)
    }

    /// Unread, the question desynchronized every High Performance session with
    /// an account login while another user was at the screen. A VNC password
    /// belongs to no account, so it always shares the screen.
    func testHighPerformanceAnswersAnnouncedSessionQuestion() async throws {
        let cases: [(SecurityType, AppleSessionPreference, UInt8)] = [
            (.none, .shareConsole, 1),
            (.none, .separateSession, 2),
            (.vncAuthentication, .separateSession, 1),
        ]
        for (security, preference, action) in cases {
            let authBytes = security == .vncAuthentication ? 16 : 0
            let fixture = try LoopbackRFBFixture(serverBytes: Self.sessionQuestionScript(
                allowedActions: 0x7, security: security))
            defer { fixture.close() }
            let session = TransportSession(
                host: "127.0.0.1",
                port: fixture.port,
                password: "vnc-password",
                preferredEncodings: [.appleH264, .mediaStreamOffer, .serverDisplayInfo, .raw],
                appleSessionPreference: preference)
            try await session.connect()
            let captured = await fixture.waitForClientBytes(
                atLeast: ProtocolVersion.apple.wireBytes().count + 1 + authBytes + 75)
            assertAnswer(action, in: try XCTUnwrap(captured), authBytes: authBytes)
            await session.disconnect()
        }
    }

    func testStandardAsksForAndSelectsSeparateSession() async throws {
        let (connection, session) = await Self.sessionQuestionSession(
            allowedActions: 0x7, preference: .separateSession)
        try await session.connect()
        assertAnswer(2, in: await connection.sentBytes())
        await session.disconnect()
    }

    func testSeparateSessionNeverFallsBackToTheOtherUsersScreen() async throws {
        let (_, session) = await Self.sessionQuestionSession(
            allowedActions: 0x3, preference: .separateSession)
        do {
            try await session.connect()
            XCTFail("Connected to the other user's screen")
        } catch {}
        await session.disconnect()
    }

    func testMacUserDisconnectPrecedesEOFOnlyForExplicitNotice() async throws {
        for explicit in [true, false] {
            let (connection, session) = await Self.sessionQuestionSession(
                allowedActions: 0x7, preference: .shareConsole)
            try await session.connect()
            // The out-of-band FIN callback can run ahead of the last read.
            await connection.reportTransportFailure(.connectionClosed)
            if explicit {
                await connection.enqueueServerBytes(Data([0x14, 0, 0, 4, 0, 1, 0, 1]))
            }
            await connection.finishServerStream()
            let reported = await Self.withTimeout(seconds: 2) {
                for await event in session.events {
                    if case .appleUserClosedConnection = event { return true }
                    if case .disconnected = event { break }
                }
                return false
            }
            await session.disconnect()
            XCTAssertEqual(reported, explicit)
        }
    }

    func testDecryptedMacUserDisconnectAcrossRecords() async throws {
        let session = TransportSession(
            host: "shared.test", port: 5900, password: "",
            preferredEncodings: [.appleH264], connection: ScriptedRFBConnection())
        // A different state value and a bell precede the split close.
        try await session.ingestAppleDecryptedRFBPayload(
            Data([0x14, 0, 0, 4, 0, 1, 0, 0, 2, 0x14, 0, 0, 4]))
        try await session.ingestAppleDecryptedRFBPayload(Data([0, 1, 0, 1]))
        await session.disconnect()
        var events: [String] = []
        for await event in session.events {
            switch event {
            case .bell: events.append("bell")
            case .appleUserClosedConnection: events.append("close")
            default: break
            }
        }
        XCTAssertEqual(events, ["bell", "close"])
    }

    func testEndOfSeparateSessionIsReported() async throws {
        for preference in AppleSessionPreference.allCases {
            let (connection, session) = await Self.sessionQuestionSession(
                allowedActions: 0x7, preference: preference)
            try await session.connect()
            await connection.finishServerStream()
            let reported = await Self.withTimeout(seconds: 2) {
                var reported = false
                for await event in session.events {
                    if case .appleSeparateSessionEnded = event { reported = true }
                    if case .disconnected = event { break }
                }
                return reported
            }
            XCTAssertEqual(reported, preference == .separateSession, preference.rawValue)
            await session.disconnect()
        }
    }

    func testDesktopSizeDoesNotSuppressAppleDisplayEventsInSameUpdate() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: 0, height: 0, name: "apple-deferred"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "apple-deferred.test",
            port: 5900,
            password: "",
            preferredEncodings: [.serverDisplayInfo, .desktopSize, .raw],
            connection: connection)
        try await session.connect()

        let display = AppleDisplayInfo(
            displayIndex: 7,
            originX: 0,
            originY: 0,
            width: 1280,
            height: 720,
            flags: 1)
        await connection.enqueueServerBytes(Self.framebufferUpdate([
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: 1280, height: 720,
                    encoding: Encoding.desktopSize.rawValue),
                Data()
            ),
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: 0, height: 0,
                    encoding: Encoding.serverDisplayInfo.rawValue),
                Self.appleDisplayInfoPayload(display)
            ),
        ]))

        let observed = await Self.withTimeout(seconds: 2) {
            var record: AppleDisplayInfo?
            var layout: [AppleDisplayInfo]?
            for await event in session.events {
                switch event {
                case .displayInfo(let info):
                    record = info
                case .appleDisplayLayout(let displays):
                    layout = displays
                case .framebufferUpdate:
                    return (record, layout)
                default:
                    break
                }
            }
            return (record, layout)
        }
        XCTAssertEqual(observed?.0, display)
        XCTAssertEqual(observed?.1, [display])

        try await session.finishFramebufferUpdate()
        let sentPositiveRequest = await Self.waitUntil {
            let request = ClientMessage.framebufferUpdateRequest(
                incremental: true,
                x: 0, y: 0, width: 1280, height: 720).serialize()
            let bytes = await connection.sentBytes()
            return bytes.suffix(request.count).elementsEqual(request)
        }
        XCTAssertTrue(sentPositiveRequest)
        await session.disconnect()
    }

    func testStandardDisplayInfo2EmitsLegacyRecordsAndAtomicLayout() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: 1920, height: 1080, name: "apple-display-info-2"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "apple-display-info-2.test",
            port: 5900,
            password: "",
            preferredEncodings: [.unknown(1105), .raw],
            connection: connection)
        try await session.connect()

        let displays = [
            AppleDisplayInfo(
                displayIndex: 7,
                originX: 0,
                originY: 0,
                width: 1280,
                height: 720,
                flags: 1),
            AppleDisplayInfo(
                displayIndex: 9,
                originX: 1280,
                originY: 0,
                width: 640,
                height: 1080,
                flags: 0),
        ]
        await connection.enqueueServerBytes(Self.framebufferUpdate([(
            Self.rectangleHeader(
                x: 0, y: 0, width: 0, height: 0,
                encoding: 1105),
            appleDisplayInfo2TestPayload(displays: displays)
        )]))

        let observed = await Self.withTimeout(seconds: 2) {
            var records: [AppleDisplayInfo] = []
            var layout: [AppleDisplayInfo]?
            for await event in session.events {
                switch event {
                case .displayInfo(let display):
                    records.append(display)
                case .appleDisplayLayout(let displays):
                    layout = displays
                case .framebufferUpdate:
                    return (records, layout)
                default:
                    break
                }
            }
            return (records, layout)
        }
        XCTAssertEqual(observed?.0, displays)
        XCTAssertEqual(observed?.1, displays)

        try await session.finishFramebufferUpdate()
        await session.disconnect()
    }

    func testLastRectTerminatesUnknownLengthUpdateWithoutDesynchronizing() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_8.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: 800, height: 600, name: "tight-linux"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "tight-linux.test",
            port: 5900,
            password: "",
            preferredEncodings: [.tight, .lastRect, .raw],
            connection: connection)
        try await session.connect()

        var update = Data([0, 0, 0xff, 0xff])
        update.append(Self.rectangleHeader(
            x: 0, y: 0, width: 0, height: 0,
            encoding: Encoding.lastRect.rawValue))
        update.append(2) // Bell is the next complete server message.
        await connection.enqueueServerBytes(update)

        let sawUpdateThenBell = await Self.withTimeout(seconds: 2) {
            var sawUpdate = false
            for await event in session.events {
                switch event {
                case .framebufferUpdate:
                    sawUpdate = true
                case .bell:
                    return sawUpdate
                case .error:
                    return false
                default:
                    break
                }
            }
            return false
        }
        XCTAssertEqual(sawUpdateThenBell, true)
        await session.disconnect()
    }

    /// The build-130 field crash: a zlib rect whose length prefix decodes to
    /// ~1.47 GB. The session must reject it as a protocol violation and tear
    /// down cleanly instead of buffering gigabytes until Data's reallocation
    /// dies with a fatal assertion.
    func testGiantZlibLengthPrefixTerminatesWithProtocolViolation() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_8.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: 800, height: 600, name: "desynced"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "desynced.test",
            port: 5900,
            password: "",
            preferredEncodings: [.zlib, .raw],
            connection: connection)
        try await session.connect()

        var update = Data([0, 0, 0, 1]) // type, padding, one rectangle
        update.append(Self.rectangleHeader(
            x: 0, y: 0, width: 800, height: 600,
            encoding: Encoding.zlib.rawValue))
        // The exact garbage length observed in the field crash report.
        update.append(contentsOf: [0x57, 0xff, 0xf9, 0xc3])
        await connection.enqueueServerBytes(update)

        let observedError = await Self.withTimeout(seconds: 2) {
            () -> VNCProtocolError? in
            for await event in session.events {
                if case .error(let error) = event { return error }
            }
            return nil
        }
        guard case .protocolViolation = observedError else {
            return XCTFail("Expected protocolViolation, got \(String(describing: observedError))")
        }
        await session.disconnect()
    }

    func testFramebufferUpdateBudgetCountsTightAndZlibFramingBeforeBodyRead() async throws {
        // The 64 MiB floor applies to this small desktop. Omit the final
        // body so only a legal read can reach the scripted EOF.
        let limit = 64 * 1024 * 1024
        let tight = Self.rectangleHeader(
            x: 0, y: 0, width: 1, height: 1, encoding: Encoding.tight.rawValue)
        let zlib = Self.rectangleHeader(
            x: 0, y: 0, width: 1, height: 1, encoding: Encoding.zlib.rawValue)
        // Explicit palette filter, two RGB entries and one index byte.
        let palette = Data([0x40, 1, 1, 0, 0, 0, 255, 255, 255, 0])
        let jpeg = Data([0x90, 2, 0xff, 0xd8])
        let remaining = limit - palette.count - jpeg.count - 4
        for extra in [0, 1] {
            let connection = ScriptedRFBConnection()
            var script = ProtocolVersion.v3_8.wireBytes()
            script.append(contentsOf: [1, SecurityType.none.rawValue, 0, 0, 0, 0])
            script.append(Self.serverInitMessage(width: 800, height: 600, name: "budget"))
            await connection.enqueueServerBytes(script)
            let session = TransportSession(
                host: "budget.test", port: 5900, password: "",
                preferredEncodings: [.tight, .zlib, .raw], connection: connection)
            try await session.connect()
            await connection.enqueueServerBytes(Self.framebufferUpdate([
                (tight, palette), (tight, jpeg),
                (zlib, Self.uint32Bytes(UInt32(remaining + extra))),
            ]))
            await connection.finishServerStream()

            let error = await Self.withTimeout(seconds: 2) { () -> VNCProtocolError? in
                for await event in session.events {
                    if case .framebufferUpdate = event { XCTFail("Delivered a partial update") }
                    if case .error(let error) = event { return error }
                }
                return nil
            } ?? nil
            await session.disconnect()
            if extra == 0 {
                XCTAssertEqual(error, .connectionClosed)
            } else if case .protocolViolation(let message) = error {
                XCTAssertTrue(message.contains("Framebuffer update exceeds payload budget"))
            } else {
                XCTFail("Expected rejection before reading the body, got \(String(describing: error))")
            }
        }
    }

    func testDecryptedFramebufferUpdateBudgetSpansRecords() async throws {
        let session = TransportSession(
            host: "budget.test", port: 5900, password: "",
            preferredEncodings: [.raw], connection: ScriptedRFBConnection())
        // The second Raw rectangle fits alone, but not after the first pixel.
        let update = Self.framebufferUpdate([
            (Self.rectangleHeader(
                x: 0, y: 0, width: 1, height: 1, encoding: Encoding.raw.rawValue),
             Data([1, 2, 3, 4])),
            (Self.rectangleHeader(
                x: 0, y: 0, width: 4096, height: 4096, encoding: Encoding.raw.rawValue),
             Data()),
        ])
        try await session.ingestAppleDecryptedRFBPayload(update.dropLast())
        do {
            try await session.ingestAppleDecryptedRFBPayload(Data(update.suffix(1)))
            XCTFail("Waited for the over-budget Raw body")
        } catch VNCProtocolError.protocolViolation(let message) {
            XCTAssertTrue(message.contains("Framebuffer update exceeds payload budget"))
        }
        await session.disconnect()
    }

    func testFramebufferUpdateBudgetAllowsTiledLargeDesktops() throws {
        // Exercise the real reservations without allocating hundreds of MiB.
        let tileBytes = 6016 * 3384 * 4
        XCTAssertLessThan(tileBytes, TCPConnection.maxExactReadBytes)
        for rows: UInt16 in [1, 2] {
            var budget = TransportSession.FramebufferUpdateBudget(
                width: 4 * 6016, height: rows * 3384, bytesPerPixel: 4)
            for _ in 0..<(4 * Int(rows)) {
                try budget.reserve(tileBytes)
            }
            XCTAssertGreaterThan(budget.used, TCPConnection.maxExactReadBytes)
            XCTAssertLessThanOrEqual(budget.limit, FramebufferSizeLimit.maximumPixels * 4)
            try budget.reserve(budget.limit - budget.used)
            XCTAssertThrowsError(try budget.reserve(1))
        }
    }

    func testFramebufferUpdateBudgetWaitsForOldFrameAfterShrink() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_8.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue, 0, 0, 0, 0])
        script.append(Self.serverInitMessage(width: 6016, height: 3384, name: "resize"))
        await connection.enqueueServerBytes(script)
        let session = TransportSession(
            host: "budget.test", port: 5900, password: "",
            preferredEncodings: [.raw, .desktopSize], connection: connection)
        let delivered = LockedIntCounter()
        await session.setFramebufferUpdateSink { _ in
            delivered.increment()
            return true
        }
        try await session.connect()

        // A tile large enough to fill the pipeline window exercises the
        // same credit wait as a full 6K frame without allocating one.
        var burst = Self.framebufferUpdate([
            (Self.rectangleHeader(
                x: 0, y: 0, width: 1024, height: 1025, encoding: Encoding.raw.rawValue),
             Data(repeating: 0, count: 1024 * 1025 * 4)),
            (Self.rectangleHeader(
                x: 0, y: 0, width: 1920, height: 1080, encoding: Encoding.desktopSize.rawValue),
             Data()),
        ])
        burst.append(Self.framebufferUpdate([(
            Self.rectangleHeader(
                x: 0, y: 0, width: 1, height: 1, encoding: Encoding.raw.rawValue),
            Data([1, 2, 3, 4])
        )]))
        await connection.enqueueServerBytes(burst)
        let gotFirst = await Self.waitUntil { delivered.value >= 1 }
        XCTAssertTrue(gotFirst)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(delivered.value, 1)
        try await session.finishDirectFramebufferUpdate()
        let gotSecond = await Self.waitUntil { delivered.value == 2 }
        XCTAssertTrue(gotSecond)
        await session.disconnect()
    }

    func testGiantServerCutTextLengthTerminatesWithProtocolViolation() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_8.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: 640, height: 480, name: "hostile"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "hostile.test",
            port: 5900,
            password: "",
            preferredEncodings: [.raw],
            connection: connection)
        try await session.connect()

        // ServerCutText declaring a ~2 GB clipboard payload. Negative S32
        // lengths are ExtendedClipboard messages.
        var cutText = Data([3, 0, 0, 0]) // type + padding(3)
        cutText.append(contentsOf: [0x7f, 0xff, 0xff, 0xfe])
        await connection.enqueueServerBytes(cutText)

        let observedError = await Self.withTimeout(seconds: 2) {
            () -> VNCProtocolError? in
            for await event in session.events {
                if case .error(let error) = event { return error }
            }
            return nil
        }
        guard case .protocolViolation = observedError else {
            return XCTFail("Expected protocolViolation, got \(String(describing: observedError))")
        }
        await session.disconnect()
    }

    func testAppleStandardOneDisplayActivatesAutoUpdatesAfterEitherInitialRectangleOrder() async throws {
        let width: UInt16 = 2
        let height: UInt16 = 1
        let displayID: UInt32 = 0x1234_0007

        var displayInfo = Data(repeating: 0, count: 78)
        func write16(_ value: UInt16, at offset: Int) {
            displayInfo[offset] = UInt8(value >> 8)
            displayInfo[offset + 1] = UInt8(value & 0xff)
        }
        func write32(_ value: UInt32, at offset: Int) {
            displayInfo[offset] = UInt8(value >> 24)
            displayInfo[offset + 1] = UInt8((value >> 16) & 0xff)
            displayInfo[offset + 2] = UInt8((value >> 8) & 0xff)
            displayInfo[offset + 3] = UInt8(value & 0xff)
        }
        write16(76, at: 0)
        write16(1, at: 20)
        write32(displayID, at: 38)
        write16(0, at: 50)
        write16(0, at: 52)
        write16(height, at: 54)
        write16(width, at: 56)
        let displayRect = (
            Self.rectangleHeader(
                x: 0, y: 0, width: 0, height: 0,
                encoding: 1105),
            displayInfo
        )
        let dctBaseRect = (
            Self.rectangleHeader(
                x: 0, y: 0, width: width, height: height,
                encoding: Encoding.appleMultiVariantScreenshare.rawValue),
            Data([0, 0, 0, 1, 0])
        )
        var setDisplay = Data([0x0d, 0x00, 0x00, 0x00])
        setDisplay.append(Self.uint32Bytes(displayID))
        let fullRequest = ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        let setEncodings = ClientMessage.setEncodings(Self.appleDCTEncodings).serialize()
        let autoUpdate = ClientMessage.appleAutoFramebufferUpdate(
            intervalMilliseconds: 0,
            x: 0, y: 0, width: width, height: height
        ).serialize()

        for displayInfoFirst in [true, false] {
            let ordering = displayInfoFirst ? "DisplayInfo before DCT" : "DCT before DisplayInfo"
            let connection = ScriptedRFBConnection()
            var script = ProtocolVersion.apple.wireBytes()
            script.append(contentsOf: [1, SecurityType.none.rawValue])
            script.append(contentsOf: [0, 0, 0, 0])
            script.append(Self.serverInitMessage(
                width: width, height: height, name: "apple-scripted"))
            script.append(Self.framebufferUpdate(
                displayInfoFirst
                    ? [displayRect, dctBaseRect]
                    : [dctBaseRect, displayRect]))
            await connection.enqueueServerBytes(script)

            let session = TransportSession(
                host: "scripted.test",
                port: 5900,
                password: "",
                preferredEncodings: Self.appleDCTEncodings,
                displayCount: 1,
                connection: connection)
            let updateTask = Task {
                for await event in session.events {
                    guard case .framebufferUpdate = event else { continue }
                    try? await session.finishFramebufferUpdate()
                    return true
                }
                return false
            }

            try await session.connect()

            let enabledAutoUpdates = await Self.waitUntil {
                let sent = await connection.sentBytes()
                return Self.occurrenceCount(of: autoUpdate, in: sent) == 1
            }
            XCTAssertTrue(enabledAutoUpdates, ordering)
            let receivedUpdate = await updateTask.value
            XCTAssertTrue(receivedUpdate, ordering)

            let sent = await connection.sentBytes()
            XCTAssertEqual(Self.occurrenceCount(of: fullRequest, in: sent), 1, ordering)
            XCTAssertEqual(Self.occurrenceCount(of: setDisplay, in: sent), 0, ordering)
            XCTAssertEqual(Self.occurrenceCount(of: autoUpdate, in: sent), 1, ordering)
            if let encodingsRange = sent.range(of: setEncodings),
               let fullRange = sent.range(of: fullRequest),
               let autoRange = sent.range(of: autoUpdate) {
                XCTAssertLessThan(encodingsRange.lowerBound, fullRange.lowerBound, ordering)
                XCTAssertLessThan(fullRange.lowerBound, autoRange.lowerBound, ordering)
            } else {
                XCTFail("Missing expected Apple bootstrap message: \(ordering)")
            }
            await session.disconnect()
        }
    }

    func testAppleStandardOneDisplaySelectionAdoptsSelectedDisplayGeometry() async throws {
        // Mirrors a MacBook with an external monitor: the built-in display is
        // announced first but sits to the right of the larger external one, so
        // the combined ServerInit desktop is bigger than the selected display.
        let selectedID: UInt32 = 1
        let displays = [
            AppleDisplayInfo(
                displayIndex: selectedID,
                originX: 4, originY: 0,
                width: 2, height: 1,
                flags: 0),
            AppleDisplayInfo(
                displayIndex: 3,
                originX: 0, originY: 0,
                width: 4, height: 2,
                flags: 0),
        ]
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: 6, height: 2, name: "apple-two-displays"))
        script.append(Self.framebufferUpdate([(
            Self.rectangleHeader(
                x: 0, y: 0, width: 0, height: 0,
                encoding: 1105),
            appleDisplayInfo2TestPayload(displays: displays)
        )]))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "apple-two-displays.test",
            port: 5900,
            password: "",
            preferredEncodings: Self.appleDCTEncodings,
            displayCount: 1,
            connection: connection)
        let updateTask = Task { () -> FramebufferRect? in
            for await event in session.events {
                guard case .framebufferUpdate(let rects) = event else { continue }
                try? await session.finishFramebufferUpdate()
                return rects.last?.0
            }
            return nil
        }

        try await session.connect()
        let lastRect = await Self.withTimeout(seconds: 2) {
            await updateTask.value
        } ?? nil

        var setDisplay = Data([0x0d, 0x00, 0x00, 0x00])
        setDisplay.append(Self.uint32Bytes(selectedID))
        let sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: setDisplay, in: sent), 1)

        guard let resize = lastRect else {
            XCTFail("Missing framebuffer update")
            await session.disconnect()
            return
        }
        XCTAssertEqual(resize.encoding, .desktopSize)
        XCTAssertTrue(resize.isSuccessfulDesktopResize)
        XCTAssertEqual(resize.width, 2)
        XCTAssertEqual(resize.height, 1)
        await session.disconnect()
    }

    func testAppleStandardSoleDisplayAnnouncementDoesNotResetBootstrapSelection() async throws {
        let connection = ScriptedRFBConnection()
        let width: UInt16 = 2
        let height: UInt16 = 1

        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: width, height: height, name: "apple-scripted"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: Self.appleDCTEncodings,
            displayCount: 1,
            connection: connection)
        let updateTask = Task {
            var updateCount = 0
            for await event in session.events {
                guard case .framebufferUpdate = event else { continue }
                updateCount += 1
                try? await session.finishFramebufferUpdate()
                if updateCount == 3 { return updateCount }
            }
            return updateCount
        }

        try await session.connect()

        var displayInfo = Data(repeating: 0, count: 78)
        func write16(_ value: UInt16, at offset: Int) {
            displayInfo[offset] = UInt8(value >> 8)
            displayInfo[offset + 1] = UInt8(value & 0xff)
        }
        func write32(_ value: UInt32, at offset: Int) {
            displayInfo[offset] = UInt8(value >> 24)
            displayInfo[offset + 1] = UInt8((value >> 16) & 0xff)
            displayInfo[offset + 2] = UInt8((value >> 8) & 0xff)
            displayInfo[offset + 3] = UInt8(value & 0xff)
        }
        write16(76, at: 0)
        write16(1, at: 20)
        write32(3, at: 38)
        write16(height, at: 54)
        write16(width, at: 56)
        await connection.enqueueServerBytes(Self.framebufferUpdate([
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: 0, height: 0,
                    encoding: 1105),
                displayInfo
            ),
        ]))

        let fullRequest = ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        let retriedBootstrap = await Self.waitUntil {
            let sent = await connection.sentBytes()
            return Self.occurrenceCount(of: fullRequest, in: sent) == 2
        }
        XCTAssertTrue(retriedBootstrap)
        var sent = await connection.sentBytes()
        var setDisplay = Data([0x0d, 0x00, 0x00, 0x00])
        setDisplay.append(Self.uint32Bytes(3))
        XCTAssertEqual(Self.occurrenceCount(of: setDisplay, in: sent), 0)

        var dctControl = Data([0, 0, 0, 129, 2])
        dctControl.append(Data(repeating: 0, count: 128))
        await connection.enqueueServerBytes(Self.framebufferUpdate([
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: 0, height: 0,
                    encoding: Encoding.appleMultiVariantScreenshare.rawValue),
                dctControl
            ),
        ]))

        let autoUpdate = ClientMessage.appleAutoFramebufferUpdate(
            intervalMilliseconds: 0,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        let requestedPixelBootstrap = await Self.waitUntil {
            let sent = await connection.sentBytes()
            return Self.occurrenceCount(of: fullRequest, in: sent) == 3
                && Self.occurrenceCount(of: autoUpdate, in: sent) == 1
        }
        XCTAssertTrue(requestedPixelBootstrap)
        sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: autoUpdate, in: sent), 1)

        await connection.enqueueServerBytes(Self.framebufferUpdate([
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: width, height: height,
                    encoding: Encoding.appleMultiVariantScreenshare.rawValue),
                Data([0, 0, 0, 1, 0])
            ),
        ]))

        let enabledAutoUpdates = await Self.waitUntil {
            let sent = await connection.sentBytes()
            return Self.occurrenceCount(of: autoUpdate, in: sent) == 1
        }
        XCTAssertTrue(enabledAutoUpdates)
        let updateCount = await updateTask.value
        XCTAssertEqual(updateCount, 3)

        sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: fullRequest, in: sent), 3)
        XCTAssertEqual(Self.occurrenceCount(of: setDisplay, in: sent), 0)
        XCTAssertEqual(Self.occurrenceCount(of: autoUpdate, in: sent), 1)
        await session.disconnect()
    }

    func testAppleDCTConfigurationUsesType3ForConventionalServer() async throws {
        let connection = ScriptedRFBConnection()
        let width: UInt16 = 2
        let height: UInt16 = 1
        var script = ProtocolVersion.v3_8.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: width, height: height, name: "portable-server"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: Self.appleDCTEncodings,
            connection: connection)
        try await session.connect()

        let fullRequest = ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        let autoUpdate = ClientMessage.appleAutoFramebufferUpdate(
            intervalMilliseconds: 0,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        let sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: fullRequest, in: sent), 1)
        XCTAssertEqual(Self.occurrenceCount(of: autoUpdate, in: sent), 0)
        await session.disconnect()
    }

    func testAppleStandardOneDisplayActivatesAutoUpdatesAfterZeroSizedDCTControlBootstrap() async throws {
        let connection = ScriptedRFBConnection()
        let width: UInt16 = 2
        let height: UInt16 = 1
        let displayID: UInt32 = 7

        var displayInfo = Data()
        for value in [displayID, 0, 0, UInt32(width), UInt32(height), 1] {
            displayInfo.append(Self.uint32Bytes(value))
        }
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: width, height: height, name: "apple-scripted"))
        var dctControl = Data([0, 0, 0, 129, 2])
        dctControl.append(Data(repeating: 0, count: 128))
        script.append(Self.framebufferUpdate([
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: 0, height: 0,
                    encoding: Encoding.serverDisplayInfo.rawValue),
                displayInfo
            ),
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: 0, height: 0,
                    encoding: Encoding.appleMultiVariantScreenshare.rawValue),
                // Type 2 installs two connection-wide quantization tables.
                // Its rectangle is a zero-sized control record, as observed
                // after the server wakes a sleeping display.
                dctControl
            ),
        ]))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: Self.appleDCTEncodings,
            displayCount: 1,
            connection: connection)
        let updateTask = Task {
            var updateCount = 0
            for await event in session.events {
                guard case .framebufferUpdate = event else { continue }
                updateCount += 1
                try? await session.finishFramebufferUpdate()
                if updateCount == 2 { return updateCount }
            }
            return updateCount
        }

        try await session.connect()

        let fullRequest = ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        let autoUpdate = ClientMessage.appleAutoFramebufferUpdate(
            intervalMilliseconds: 0,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        let requestedPixelBootstrap = await Self.waitUntil {
            let sent = await connection.sentBytes()
            return Self.occurrenceCount(of: fullRequest, in: sent) == 2
                && Self.occurrenceCount(of: autoUpdate, in: sent) == 1
        }
        XCTAssertTrue(requestedPixelBootstrap)
        var sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: autoUpdate, in: sent), 1)

        await connection.enqueueServerBytes(Self.framebufferUpdate([
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: width, height: height,
                    encoding: Encoding.appleMultiVariantScreenshare.rawValue),
                Data([0, 0, 0, 1, 0])
            ),
        ]))

        let enabledAutoUpdates = await Self.waitUntil {
            let sent = await connection.sentBytes()
            return Self.occurrenceCount(of: autoUpdate, in: sent) == 1
        }
        XCTAssertTrue(enabledAutoUpdates)

        let updateCount = await updateTask.value
        XCTAssertEqual(updateCount, 2)

        sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: fullRequest, in: sent), 2)
        XCTAssertEqual(Self.occurrenceCount(of: autoUpdate, in: sent), 1)
        await session.disconnect()
    }

    func testAppleStandardPacesPausesAndRefreshesAutoUpdates() async throws {
        let connection = ScriptedRFBConnection()
        let width: UInt16 = 2
        let height: UInt16 = 1
        func record(_ type: UInt8) -> Data {
            Self.framebufferUpdate([(
                Self.rectangleHeader(
                    x: 0, y: 0, width: width, height: height,
                    encoding: Encoding.appleMultiVariantScreenshare.rawValue),
                Data([0, 0, 0, 1, type]))])
        }
        @Sendable func subscription(_ interval: Int32) -> Data {
            ClientMessage.appleAutoFramebufferUpdate(
                intervalMilliseconds: interval,
                x: 0, y: 0, width: width, height: height).serialize()
        }
        func request(incremental: Bool) -> Data {
            ClientMessage.framebufferUpdateRequest(
                incremental: incremental,
                x: 0, y: 0, width: width, height: height).serialize()
        }
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: width, height: height, name: "apple-scripted"))
        script.append(record(0))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: Self.appleDCTEncodings,
            autoUpdateIntervalMilliseconds: 200,
            displayCount: 1,
            connection: connection)
        // Credit comes back at once, as from a fast decoder.
        await session.setFramebufferUpdateSink { [weak session] _ in
            Task { try? await session?.finishDirectFramebufferUpdate() }
            return true
        }
        let beforeSubscription = try await session.setFramebufferUpdatesPaused(true)
        XCTAssertFalse(beforeSubscription)
        try await session.connect()
        let subscribed = await Self.waitUntil {
            Self.occurrenceCount(of: subscription(200), in: await connection.sentBytes()) == 1
        }
        XCTAssertTrue(subscribed)

        let paused = try await session.setFramebufferUpdatesPaused(true)
        XCTAssertTrue(paused)
        try await session.setFramebufferUpdatesPaused(true)
        var sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: subscription(-1), in: sent), 1)

        try await session.setFramebufferUpdatesPaused(false)
        sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: subscription(200), in: sent), 2)
        XCTAssertEqual(Self.occurrenceCount(of: subscription(0), in: sent), 0)

        let requestsBefore = Self.occurrenceCount(of: request(incremental: false), in: sent)
        let incrementalBefore = Self.occurrenceCount(of: request(incremental: true), in: sent)
        try await session.requestFullFramebuffer()
        await connection.enqueueServerBytes(record(0))
        let baseCame = await Self.waitUntil { await session.hasFullFramebufferBase }
        XCTAssertTrue(baseCame)
        let pendingWithoutRefinement = await session.isFullFramebufferPending
        XCTAssertTrue(pendingWithoutRefinement)
        await connection.enqueueServerBytes(record(1))
        let complete = await Self.waitUntil { await !session.isFullFramebufferPending }
        XCTAssertTrue(complete)

        for _ in 0..<5 {
            await connection.enqueueServerBytes(record(0))
            try await Task.sleep(for: .milliseconds(20))
        }
        sent = await connection.sentBytes()
        XCTAssertEqual(
            Self.occurrenceCount(of: request(incremental: false), in: sent), requestsBefore + 1)
        XCTAssertEqual(
            Self.occurrenceCount(of: request(incremental: true), in: sent), incrementalBefore,
            "A request beside the subscription ignores its interval and its pause")
        await session.disconnect()
    }

    /// macOS 27.3 sends a DisplayInfo2 at unlock and at display wake, and then
    /// no picture until the subscription is renewed.
    func testAppleStandardRenewsAutoUpdatesAtOnceAfterDisplayInfo2() async throws {
        let connection = ScriptedRFBConnection()
        let (session, decoder) = try await Self.subscribedSession(connection)
        defer { decoder.cancel() }
        func layout(_ width: UInt16, _ height: UInt16, resizes: Bool = false) -> Data {
            let display = AppleDisplayInfo(
                displayIndex: 1, originX: 0, originY: 0,
                width: UInt32(width), height: UInt32(height), flags: 1)
            return Self.layoutUpdate([display], resize: resizes ? (width, height) : nil)
        }

        let unlocked = await Self.reply(to: layout(8, 8), from: connection)
        XCTAssertEqual(unlocked, Self.subscription(150, 8, 8))
        let woken = await Self.reply(to: layout(8, 8), from: connection)
        XCTAssertEqual(woken, Self.subscription(150, 8, 8))
        let resized = await Self.reply(to: layout(16, 8, resizes: true), from: connection)
        XCTAssertEqual(resized, Self.subscription(150, 16, 8), "A new size renews once")

        try await session.setFramebufferUpdatesPaused(true)
        let paused = await Self.reply(to: layout(16, 8), from: connection)
        XCTAssertEqual(paused, Self.subscription(-1, 16, 8), "A pause stays a pause")
        await session.disconnect()
    }

    /// The size is that of the old display until the Mac answers SetDisplay.
    func testAppleStandardRenewsAutoUpdatesAfterTheAnswerToSetDisplay() async throws {
        let connection = ScriptedRFBConnection()
        let (session, decoder) = try await Self.subscribedSession(connection)
        defer { decoder.cancel() }
        let displays = [Int32(0), 8].enumerated().map { index, x in
            AppleDisplayInfo(
                displayIndex: UInt32(index + 1), originX: x, originY: 0,
                width: 8, height: 8, flags: 0)
        }
        _ = await Self.reply(to: Self.layoutUpdate([displays[0]]), from: connection)

        let added = await Self.reply(to: Self.layoutUpdate(displays), from: connection)
        XCTAssertEqual(added, Self.setDisplay(1))
        let answered = await Self.reply(to: Self.layoutUpdate(displays), from: connection)
        XCTAssertEqual(
            answered,
            Self.subscription(150, 8, 8) + ClientMessage.framebufferUpdateRequest(
                incremental: false, x: 0, y: 0, width: 8, height: 8).serialize())
        await session.disconnect()
    }

    func testQueuedSwitchSkipsIntermediateRenewalAtSameSize() async throws {
        try await checkQueuedSwitch(intermediateWidth: 8, finalWidth: 4)
    }

    func testQueuedSwitchSkipsIntermediateRenewalAfterResize() async throws {
        try await checkQueuedSwitch(intermediateWidth: 12, finalWidth: 4)
    }

    func testQueuedSwitchKeepsDeferredResizeForClassicAnswer() async throws {
        try await checkQueuedSwitch(intermediateWidth: 12, finalWidth: 12, classic: true)
    }

    func testQueuedSwitchWaitsForLateAnswerBeforeRenewing() async throws {
        try await checkQueuedSwitch(intermediateWidth: 12, finalWidth: 4, late: true)
    }

    private static func switchDisplays(
        intermediateWidth: UInt16 = 12, finalWidth: UInt16 = 4
    ) -> [AppleDisplayInfo] {
        [
            AppleDisplayInfo(displayIndex: 1, originX: 0, originY: 0,
                             width: 8, height: 8, flags: 0),
            AppleDisplayInfo(displayIndex: 2, originX: 8, originY: 0,
                             width: UInt32(intermediateWidth), height: 8, flags: 0),
            AppleDisplayInfo(displayIndex: 3, originX: 24, originY: 0,
                             width: UInt32(finalWidth), height: 8, flags: 0),
        ]
    }

    func testDeferredRefreshFailureReachesCallerAndReaderContinues() async throws {
        let connection = ScriptedRFBConnection()
        let (session, decoder) = try await Self.subscribedSession(connection)
        defer { decoder.cancel() }
        let before = await connection.sentBytes()
        let pixels = Self.framebufferUpdate([(
            Self.rectangleHeader(x: 0, y: 0, width: 1, height: 1, encoding: 0),
            Data(repeating: 0, count: 4))])
        await connection.enqueueServerBytes(pixels.dropLast(4))
        let reading = await Self.waitUntil { await connection.hasPendingRead }
        XCTAssertTrue(reading)
        await connection.failNextSend()
        let refresh = Task { try await session.requestFramebufferUpdate(incremental: false) }
        let deferred = await Self.waitUntil { await session.hasDeferredAppleRefresh }
        XCTAssertTrue(deferred)
        await connection.enqueueServerBytes(pixels.suffix(4))
        do {
            try await refresh.value
            XCTFail("The explicit caller must receive the deferred write error")
        } catch VNCProtocolError.ioError { }

        let layout = Self.layoutUpdate([Self.switchDisplays()[0]])
        let reply = await Self.reply(to: layout, from: connection)
        XCTAssertEqual(reply, Self.subscription(150, 8, 8))
        let sent = await connection.sentBytes()
        XCTAssertEqual(sent, before + reply)
        await session.disconnect()
    }

    func testDeferredRefreshEndsOnCancellationAndDisconnect() async throws {
        let connection = ScriptedRFBConnection()
        let (session, decoder) = try await Self.subscribedSession(connection)
        defer { decoder.cancel() }
        // Leave the reader waiting for the rest of the framebuffer header.
        await connection.enqueueServerBytes(Data([0]))
        let reading = await Self.waitUntil { await connection.hasPendingRead }
        XCTAssertTrue(reading)
        let cancelled = Task { try await session.requestFramebufferUpdate(incremental: false) }
        let deferred = await Self.waitUntil { await session.hasDeferredAppleRefresh }
        XCTAssertTrue(deferred)
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("Cancellation should release the waiting caller")
        } catch is CancellationError { }
        let pending = await session.hasDeferredAppleRefresh
        XCTAssertFalse(pending)

        let remaining = Task { try await session.requestFramebufferUpdate(incremental: false) }
        let queued = await Self.waitUntil { await session.hasDeferredAppleRefresh }
        XCTAssertTrue(queued)
        await session.disconnect()
        do {
            try await remaining.value
            XCTFail("Disconnect should release the waiting caller")
        } catch VNCProtocolError.connectionClosed { }
    }

    func testFailedSwitchAllowsRenewalsOnStaticDesktop() async throws {
        let displays = Self.switchDisplays()
        let connection = ScriptedRFBConnection()
        let (session, decoder) = try await Self.subscribedSession(connection, displays: displays)
        defer { decoder.cancel() }
        let before = await connection.sentBytes()
        await connection.holdSends()
        await connection.failNextSend()
        let safety = Task {
            try await Task.sleep(for: .seconds(3))
            await connection.releaseSends()
        }
        defer { safety.cancel() }
        let selection = Task { try await session.selectAppleDisplay(displays[1]) }
        let held = await Self.waitUntil { await connection.heldSendCount == 1 }
        XCTAssertTrue(held)
        let refresh = Task { try await session.requestFramebufferUpdate(incremental: false) }
        let deferred = await Self.waitUntil { await session.hasDeferredAppleRefresh }
        XCTAssertTrue(deferred)
        await connection.releaseSends()
        do {
            _ = try await selection.value
            XCTFail("The failed SetDisplay must be reported")
        } catch VNCProtocolError.ioError { }

        try await refresh.value
        let renewal = Self.subscription(150, 8, 8)
        let recovered = await connection.sentBytes()
        XCTAssertEqual(recovered, before + renewal, "Drain the renewal deferred during the write")
        try await session.requestFramebufferUpdate(incremental: false)
        let sent = await connection.sentBytes()
        XCTAssertEqual(sent, before + renewal + renewal)
        await session.disconnect()
    }

    func testReselectingAdoptedDisplayImmediatelyRequestsItsFrame() async throws {
        let displays = Self.switchDisplays()
        let connection = ScriptedRFBConnection()
        let adopted = LockedIntCounter()
        let (session, decoder) = try await Self.subscribedSession(connection, displays: displays) {
            if $0 == 2 { adopted.increment() }
        }
        defer { decoder.cancel() }
        let before = await connection.sentBytes()
        try await session.selectAppleDisplay(displays[1])
        try await session.selectAppleDisplay(displays[2])
        let timedOut = await Self.waitUntil { adopted.value == 1 }
        XCTAssertTrue(timedOut)
        let waiting = await connection.sentBytes()
        XCTAssertEqual(waiting, before + Self.setDisplay(2))

        try await session.selectAppleDisplay(displays[1])
        let sent = await connection.sentBytes()
        XCTAssertEqual(sent, waiting + Self.subscription(150, 12, 8)
            + ClientMessage.framebufferUpdateRequest(
                incremental: false, x: 0, y: 0, width: 12, height: 8).serialize())
        await session.disconnect()
    }

    func testUnansweredFinalSwitchRenewsAtTimeoutWithNewSize() async throws {
        let displays = Self.switchDisplays()
        let connection = ScriptedRFBConnection()
        let (session, decoder) = try await Self.subscribedSession(connection, displays: displays)
        defer { decoder.cancel() }
        let before = await connection.sentBytes()
        try await session.selectAppleDisplay(displays[1])
        try await session.requestFramebufferUpdate(incremental: false)
        let expected = before + Self.setDisplay(2) + Self.subscription(150, 12, 8)
            + ClientMessage.framebufferUpdateRequest(
                incremental: false, x: 0, y: 0, width: 12, height: 8).serialize()
        let renewed = await Self.waitUntil {
            await connection.sentBytes().count >= expected.count
        }
        XCTAssertTrue(renewed)
        let sent = await connection.sentBytes()
        XCTAssertEqual(sent, expected)
        await session.disconnect()
    }

    /// An echo to a type-9 for display 2 would be read after SetDisplay(3)
    /// and mistaken for its answer. Only the final display needs a picture.
    private func checkQueuedSwitch(
        intermediateWidth: UInt16, finalWidth: UInt16,
        classic: Bool = false, late: Bool = false
    ) async throws {
        let displays = Self.switchDisplays(
            intermediateWidth: intermediateWidth, finalWidth: finalWidth)
        let connection = ScriptedRFBConnection()
        let (session, decoder) = try await Self.subscribedSession(connection, displays: displays)
        defer { decoder.cancel() }
        let layout = Self.layoutUpdate(displays)
        let intermediate = Self.subscription(150, intermediateWidth, 8)
        await connection.setOnSend { $0.starts(with: intermediate) ? layout : nil }
        let before = await connection.sentBytes()
        try await session.selectAppleDisplay(displays[1])
        try await session.selectAppleDisplay(displays[2])
        if late {
            try await Task.sleep(for: TransportSession.appleDisplaySwitchAnswerTimeout + .milliseconds(200))
            let waiting = await connection.sentBytes()
            XCTAssertEqual(waiting, before + Self.setDisplay(2))
        }
        let switching = await Self.reply(to: layout, from: connection)
        XCTAssertEqual(switching, Self.setDisplay(3), "Only the queued switch should be sent")
        let sent = await connection.sentBytes()
        XCTAssertEqual(sent, before + Self.setDisplay(2) + Self.setDisplay(3))

        await connection.setOnSend(nil)
        let answer = classic ? Self.framebufferUpdate(displays.map {
            (Self.rectangleHeader(x: 0, y: 0, width: 0, height: 0,
                                  encoding: Encoding.serverDisplayInfo.rawValue),
             Self.appleDisplayInfoPayload($0))
        }) : layout
        let final = await Self.reply(to: answer, from: connection)
        let expected = Self.subscription(150, finalWidth, 8)
            + ClientMessage.framebufferUpdateRequest(
                incremental: false, x: 0, y: 0, width: finalWidth, height: 8).serialize()
        XCTAssertEqual(final, expected)
        await session.disconnect()
    }

    /// A server that answers a renewal with a DisplayInfo2 gets no endless loop.
    func testAppleStandardLimitsRenewalsAfterDisplayInfo2() async throws {
        let connection = ScriptedRFBConnection()
        let (session, decoder) = try await Self.subscribedSession(connection)
        defer { decoder.cancel() }
        let renewal = Self.subscription(150, 8, 8)
        let layout = Self.layoutUpdate([AppleDisplayInfo(
            displayIndex: 1, originX: 0, originY: 0, width: 8, height: 8, flags: 1)])
        await connection.setOnSend { $0 == renewal ? layout : nil }

        let sent = await Self.reply(to: layout, from: connection)
        XCTAssertEqual(
            Self.occurrenceCount(of: renewal, in: sent),
            TransportSession.maxAppleAutoUpdateExtraRenewals)
        await session.disconnect()
    }

    /// A Standard session at 8 x 8 whose type-9 subscription is active, and the
    /// task that acknowledges its updates.
    private static func subscribedSession(
        _ connection: ScriptedRFBConnection, displays: [AppleDisplayInfo] = [],
        onActiveDisplay: (@Sendable (UInt32) -> Void)? = nil
    ) async throws -> (TransportSession, Task<Void, Never>) {
        await connection.enqueueServerBytes(refreshScript(displays: displays))
        let session = TransportSession(
            host: "scripted.test", port: 5900, password: "",
            preferredEncodings: appleDCTEncodings,
            autoUpdateIntervalMilliseconds: 150, connection: connection)
        // Updates with a display layout arrive on the event stream.
        let decoder = Task {
            for await event in session.events {
                if case .appleActiveDisplay(let id) = event { onActiveDisplay?(id) }
                if case .framebufferUpdate = event {
                    try? await session.finishFramebufferUpdate()
                }
            }
        }
        try await session.connect()
        let first = subscription(150, 8, 8)
        let subscribed = await waitUntil {
            await connection.sentBytes().range(of: first) != nil
        }
        XCTAssertTrue(subscribed)
        return (session, decoder)
    }

    private static func setDisplay(_ displayID: UInt32) -> Data {
        Data([0x0d, 0x00, 0x00, 0x00]) + uint32Bytes(displayID)
    }

    private static func subscription(
        _ interval: Int32, _ width: UInt16, _ height: UInt16
    ) -> Data {
        ClientMessage.appleAutoFramebufferUpdate(
            intervalMilliseconds: interval,
            x: 0, y: 0, width: width, height: height).serialize()
    }

    private static func layoutUpdate(
        _ displays: [AppleDisplayInfo], resize: (width: UInt16, height: UInt16)? = nil
    ) -> Data {
        var rects = [(
            rectangleHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1105),
            appleDisplayInfo2TestPayload(displays: displays))]
        if let resize {
            rects.append((
                rectangleHeader(
                    x: 0, y: 0, width: resize.width, height: resize.height, encoding: -223),
                Data()))
        }
        return framebufferUpdate(rects)
    }

    /// Wait for the reader to consume the update and any synchronous echoes.
    private static func reply(
        to update: Data, from connection: ScriptedRFBConnection
    ) async -> Data {
        let before = await connection.sentBytes().count
        await connection.enqueueServerBytes(update)
        let drained = await waitUntil { await connection.hasPendingRead }
        XCTAssertTrue(drained)
        return Data(await connection.sentBytes().dropFirst(before))
    }

    private static func refreshScript(
        width: UInt16 = 8, height: UInt16 = 8, displays: [AppleDisplayInfo] = []
    ) -> Data {
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue, 0, 0, 0, 0])
        script.append(serverInitMessage(width: width, height: height, name: "refresh"))
        let layout = displays.map {
            (rectangleHeader(
                x: 0, y: 0, width: 0, height: 0, encoding: Encoding.serverDisplayInfo.rawValue),
             appleDisplayInfoPayload($0))
        }
        // A white type-0 tile for the real decoder, or a transport-only
        // bootstrap record for the multi-display fixture.
        let base = width == 8 && height == 8
            ? Data([0, 0, 0, 8, 0, 15, 25, 0, 0, 7, 0, 0])
            : Data([0, 0, 0, 1, 0])
        script.append(framebufferUpdate(layout + [(
            rectangleHeader(x: 0, y: 0, width: width, height: height, encoding: 1011), base)]))
        return script
    }

    func testPauseAndResumeRetryAfterFailedWrites() async throws {
        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(Self.refreshScript())
        let session = TransportSession(
            host: "scripted.test", port: 5900, password: "",
            preferredEncodings: Self.appleDCTEncodings,
            autoUpdateIntervalMilliseconds: 150, connection: connection)
        await session.setFramebufferUpdateSink { [weak session] _ in
            Task { try? await session?.finishDirectFramebufferUpdate() }
            return true
        }
        try await session.connect()
        let subscribed = await Self.waitUntil { await session.canPauseFramebufferUpdates }
        XCTAssertTrue(subscribed)
        for paused in [true, false] {
            await connection.failNextSend()
            do {
                try await session.setFramebufferUpdatesPaused(paused)
                XCTFail("The failed write must be reported")
            } catch VNCProtocolError.ioError { }
            let before = await connection.sentBytes()
            let success = try await session.setFramebufferUpdatesPaused(paused)
            XCTAssertTrue(success)
            try await session.setFramebufferUpdatesPaused(paused)
            let after = await connection.sentBytes()
            XCTAssertEqual(after, before + ClientMessage.appleAutoFramebufferUpdate(
                intervalMilliseconds: paused ? -1 : 150,
                x: 0, y: 0, width: 8, height: 8).serialize())
        }
        // Resume must follow a suspended pause even though the last committed
        // state is still "running" when the resume is submitted.
        let before = await connection.sentBytes()
        await connection.holdSends()
        let pause = Task { try await session.setFramebufferUpdatesPaused(true) }
        let held = await Self.waitUntil { await connection.heldSendCount == 1 }
        XCTAssertTrue(held)
        let release = Task {
            try await Task.sleep(for: .milliseconds(20))
            await connection.releaseSends()
        }
        let resumed = try await session.setFramebufferUpdatesPaused(false)
        try await release.value
        let paused = try await pause.value
        XCTAssertTrue(paused && resumed)
        let after = await connection.sentBytes()
        let expected = [Int32(-1), 150].reduce(into: before) { data, interval in
            data.append(ClientMessage.appleAutoFramebufferUpdate(
                intervalMilliseconds: interval, x: 0, y: 0, width: 8, height: 8).serialize())
        }
        XCTAssertEqual(after, expected)
        await session.disconnect()
    }

    func testFullRefreshFallbackRequiresEveryBaseAndDecodeCredit() {
        let display = AppleDisplayInfo(
            displayIndex: 1, originX: 0, originY: 0, width: 16, height: 8, flags: 0)
        let other = AppleDisplayInfo(
            displayIndex: 2, originX: 16, originY: 4, width: 8, height: 8, flags: 0)
        let targets = FullFramebufferRefresh.targets(
            width: 16, height: 8, displays: [display, other], screens: [])
        XCTAssertEqual(targets, [.init(minX: 0, minY: 0, maxX: 16, maxY: 8)])

        var refresh = FullFramebufferRefresh(id: UUID(), targets: targets)
        let left = FramebufferRect(
            x: 0, y: 0, width: 8, height: 8, encoding: .appleMultiVariantScreenshare)
        let right = FramebufferRect(
            x: 8, y: 0, width: 8, height: 8, encoding: .appleMultiVariantScreenshare)
        let base = Data([0, 0, 0, 1, 0])
        let refinement = Data([0, 0, 0, 1, 1])
        refresh.ingest([(left, base), (right, refinement)], outstanding: 1)
        XCTAssertFalse(refresh.hasBase)
        XCTAssertFalse(refresh.prepareSnapshot(at: .now + .seconds(3), outstanding: 1))
        refresh.ingest([(right, base)], outstanding: 2)
        refresh.acknowledge()
        XCTAssertFalse(refresh.prepareSnapshot(at: .now + .seconds(3), outstanding: 1))
        refresh.acknowledge()
        XCTAssertFalse(refresh.prepareSnapshot(at: .now, outstanding: 0))
        var moving = refresh
        XCTAssertFalse(moving.prepareSnapshot(at: .now + .seconds(3), outstanding: 1))
        moving.acknowledge()
        XCTAssertTrue(moving.prepareSnapshot(at: .now + .seconds(3), outstanding: 0))
        refresh.ingest([(left, refinement), (right, refinement)], outstanding: 1)
        XCTAssertFalse(refresh.prepareSnapshot(at: .now + .seconds(3), outstanding: 1))
        refresh.acknowledge()
        XCTAssertTrue(refresh.finished)
    }

    func testFullRefreshWaitsForBothDisplaysButNotTheGap() async throws {
        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(Self.refreshScript(width: 32, height: 16, displays: [
            AppleDisplayInfo(displayIndex: 1, originX: -16, originY: -4, width: 16, height: 16, flags: 0),
            AppleDisplayInfo(displayIndex: 2, originX: 0, originY: 0, width: 16, height: 8, flags: 0),
        ]))
        let session = TransportSession(
            host: "scripted.test", port: 5900, password: "",
            preferredEncodings: Self.appleDCTEncodings, displayCount: 2, connection: connection)
        var events = session.events.makeAsyncIterator()
        try await session.connect()
        while let event = await events.next() {
            if case .framebufferUpdate = event { break }
        }
        try await session.finishFramebufferUpdate()
        try await session.requestFullFramebuffer()
        for (x, y, height): (UInt16, UInt16, UInt16) in [(0, 0, 16), (16, 4, 8)] {
            await connection.enqueueServerBytes(Self.framebufferUpdate([(
                Self.rectangleHeader(x: x, y: y, width: 16, height: height, encoding: 0),
                Data(repeating: 0, count: 16 * Int(height) * 4))]))
            guard case .framebufferUpdate = await events.next() else {
                return XCTFail("Expected a display update")
            }
            let pending = await session.isFullFramebufferPending
            XCTAssertTrue(pending, "Wait for the decoder to return credit")
            try await session.finishFramebufferUpdate()
            let complete = await !session.isFullFramebufferPending
            XCTAssertEqual(complete, x == 16)
        }
        await session.disconnect()
    }

    func testFullRefreshNativeReceiveBoundaryIncludesTCPReadAhead() async throws {
        let fixture = try LoopbackRFBFixture(serverBytes: Data([1, 2, 3, 4]))
        defer { fixture.close() }
        let tcp = TCPConnection(
            host: "127.0.0.1", port: fixture.port,
            maxDialAttempts: 1, dialRetryBackoffNanos: 0, connectTimeoutSeconds: 3,
            socksProxyResolver: { _, _ in nil })
        try await tcp.connect()
        _ = try await tcp.read(exactly: 1)
        let boundary = await tcp.receiveProgress()
        let received = try XCTUnwrap(boundary)
        let alreadyBuffered = received()
        XCTAssertLessThanOrEqual(alreadyBuffered, 3)
        _ = try await tcp.read(exactly: 3)
        XCTAssertEqual(received(), 3, "Reading from the TCP buffer must not double count bytes")
        try fixture.sendServerBytes(Data([5, 6]))
        _ = try await tcp.read(exactly: 2)
        XCTAssertEqual(received(), 5)
        await tcp.close()
    }

    func testFullRefreshExcludesCompleteAndPartialBufferedUpdates() async throws {
        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(Self.refreshScript())
        let session = TransportSession(
            host: "scripted.test", port: 5900, password: "",
            preferredEncodings: Self.appleDCTEncodings, connection: connection)
        let received = LockedIntCounter()
        await session.setFramebufferUpdateSink { _ in received.increment(); return true }
        try await session.connect()
        let bootstrapped = await Self.waitUntil { received.value == 1 }
        XCTAssertTrue(bootstrapped)
        try await session.finishDirectFramebufferUpdate()

        let old = Self.framebufferUpdate([(
            Self.rectangleHeader(x: 0, y: 0, width: 8, height: 8, encoding: 0),
            Data(repeating: 0, count: 256))])
        // One read supplies three in-flight updates, a buffered fourth, and
        // the start of a fifth. Neither buffered message is a refresh reply.
        await connection.enqueueServerBytes(old + old + old + old + old.prefix(3))
        let blocked = await Self.waitUntil { received.value == 4 }
        XCTAssertTrue(blocked)
        try await session.requestFullFramebuffer()
        for _ in 0..<3 { try await session.finishDirectFramebufferUpdate() }
        await connection.enqueueServerBytes(old.dropFirst(3))
        let drained = await Self.waitUntil { received.value == 6 }
        XCTAssertTrue(drained)
        for _ in 0..<2 { try await session.finishDirectFramebufferUpdate() }
        let hasBase = await session.hasFullFramebufferBase
        XCTAssertFalse(hasBase)
        await connection.enqueueServerBytes(old)
        let fresh = await Self.waitUntil { received.value == 7 }
        XCTAssertTrue(fresh)
        try await session.finishDirectFramebufferUpdate()
        let pending = await session.isFullFramebufferPending
        XCTAssertFalse(pending)
        await session.disconnect()
    }

    @MainActor
    private static func connectedRefreshViewer(
        _ connection: ScriptedRFBConnection, tracing: Bool = false
    ) async throws -> VNCSession {
        await connection.enqueueServerBytes(refreshScript())
        let viewer = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .standard, enableRemoteAudio: false, enableProtocolTrace: tracing,
            transportProvider: { _, _ in connection }))
        try await viewer.connect(credentials: VNCCredentials(host: "scripted.test", password: ""))
        let subscription = ClientMessage.appleAutoFramebufferUpdate(
            intervalMilliseconds: 0, x: 0, y: 0, width: 8, height: 8).serialize()
        let ready = await waitUntil { await connection.sentBytes().range(of: subscription) != nil }
        XCTAssertTrue(ready)
        return viewer
    }

    @MainActor
    func testFullRefreshRejectsOldRefinementAndAcceptsFreshBase() async throws {
        let connection = ScriptedRFBConnection()
        let viewer = try await Self.connectedRefreshViewer(connection)
        defer { viewer.disconnect() }
        let request = ClientMessage.framebufferUpdateRequest(
            incremental: false, x: 0, y: 0, width: 8, height: 8).serialize()
        let header = Self.rectangleHeader(x: 0, y: 0, width: 8, height: 8, encoding: 1011)
        let skip = Self.framebufferUpdate([(header, Data([0, 0, 0, 4, 1, 0, 0, 0]))])
        await connection.setOnSend { $0 == request ? skip : nil }
        let stale = await viewer.refreshedImage(timeout: .milliseconds(100))
        XCTAssertNil(stale, "A skip-only refinement of the old image supplies no new base")

        let base = Self.framebufferUpdate([(header, Data([0, 0, 0, 8, 0, 15, 25, 0, 0, 7, 0, 0]))])
        await connection.setOnSend { $0 == request ? base + skip : nil }
        let fresh = await viewer.refreshedImage(timeout: .seconds(1))
        XCTAssertEqual(fresh?.width, 8)
    }

    @MainActor
    func testFullRefreshRejectsFailedDecodeOnBothDeliveryPaths() async throws {
        // Tracing sends the batch through the event stream instead of the direct sink.
        for tracing in [false, true] {
            let connection = ScriptedRFBConnection()
            let viewer = try await Self.connectedRefreshViewer(connection, tracing: tracing)
            defer { viewer.disconnect() }
            let request = ClientMessage.framebufferUpdateRequest(
                incremental: false, x: 0, y: 0, width: 8, height: 8).serialize()
            let damaged = Self.framebufferUpdate([(
                Self.rectangleHeader(x: 0, y: 0, width: 8, height: 8, encoding: Encoding.zlib.rawValue),
                Data([0, 0, 0, 4, 0xff, 0xff, 0xff, 0xff]))])
            await connection.setOnSend { $0 == request ? damaged : nil }
            let failed = await viewer.refreshedImage(timeout: .seconds(1))
            XCTAssertNil(failed, "An undecodable full frame must not return the old white image")
            let valid = Self.framebufferUpdate([(
                Self.rectangleHeader(x: 0, y: 0, width: 8, height: 8, encoding: 0),
                Data(repeating: 0, count: 256))])
            await connection.setOnSend { $0 == request ? valid : nil }
            let recovered = await viewer.refreshedImage(timeout: .seconds(1))
            XCTAssertNotNil(recovered, "The failed batch still owes the transport its credit")
        }
    }

    @MainActor
    func testFullRefreshCapturesRefinedBatchBeforeNextCoarseUpdate() async throws {
        let connection = ScriptedRFBConnection()
        let viewer = try await Self.connectedRefreshViewer(connection)
        defer { viewer.disconnect() }
        let request = ClientMessage.framebufferUpdateRequest(
            incremental: false, x: 0, y: 0, width: 8, height: 8).serialize()
        let header = Self.rectangleHeader(x: 0, y: 0, width: 8, height: 8, encoding: 1011)
        let black = Self.framebufferUpdate([(header, Data([
            0, 0, 0, 16, 0, 15, 25, 0, 0, 7, 0x30, 0, 0, 0, 0, 0, 0, 0, 0, 0]))])
        let refinement = Self.framebufferUpdate([(header, Data([0, 0, 0, 4, 1, 0, 0, 0]))])
        let white = Self.framebufferUpdate([(header, Data([0, 0, 0, 8, 0, 15, 25, 0, 0, 7, 0, 0]))])
        await connection.setOnSend { $0 == request ? black + refinement + white : nil }
        let image = await viewer.refreshedImage(timeout: .seconds(1))
        let pixels = try XCTUnwrap(image?.dataProvider?.data)
        XCTAssertEqual(CFDataGetBytePtr(pixels)?[0], 0, "The next coarse white tile arrived too early")
        let resumed = await Self.waitUntil {
            await viewer.currentStatistics()?.transport.framebufferUpdateCount == 4
        }
        XCTAssertTrue(resumed, "The white update must be released after capture")
    }

    @MainActor
    func testFullRefreshDeadlineIncludesBlockedAndQueuedWrites() async throws {
        let connection = ScriptedRFBConnection()
        let viewer = try await Self.connectedRefreshViewer(connection)
        defer { viewer.disconnect() }
        let before = await connection.sentBytes()
        await connection.holdSends()
        // A regression should fail instead of hanging the test forever.
        let safety = Task {
            try await Task.sleep(for: .seconds(2))
            await connection.releaseSends()
        }
        defer { safety.cancel() }
        for _ in 0..<2 {
            let image = await viewer.refreshedImage(timeout: .milliseconds(100))
            XCTAssertNil(image)
            let held = await connection.heldSendCount
            XCTAssertEqual(held, 1, "Return while the first send is still blocked")
        }
        let cancelled = Task { await viewer.refreshedImage(timeout: .seconds(5)) }
        await Task.yield()
        cancelled.cancel()
        let cancelledImage = await cancelled.value
        XCTAssertNil(cancelledImage)
        await connection.releaseSends()
        let paused = await viewer.setPictureUpdatesPaused(true)
        XCTAssertTrue(paused)
        let after = await connection.sentBytes()
        let request = ClientMessage.framebufferUpdateRequest(
            incremental: false, x: 0, y: 0, width: 8, height: 8).serialize()
        let pause = ClientMessage.appleAutoFramebufferUpdate(
            intervalMilliseconds: -1, x: 0, y: 0, width: 8, height: 8).serialize()
        XCTAssertEqual(after, before + request + pause, "Expired queued writes must not reach the server")
    }

    func testAppleStandardAccumulatesPartialDCTBaseCoverageBeforeAutoUpdates() async throws {
        let connection = ScriptedRFBConnection()
        let width: UInt16 = 4
        let height: UInt16 = 1

        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: width, height: height, name: "apple-partial-base"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: Self.appleDCTEncodings,
            displayCount: 2,
            connection: connection)
        let updateTask = Task {
            var updateCount = 0
            for await event in session.events {
                guard case .framebufferUpdate = event else { continue }
                updateCount += 1
                try? await session.finishFramebufferUpdate()
                if updateCount == 2 { return updateCount }
            }
            return updateCount
        }
        try await session.connect()

        let fullRequest = ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        let autoUpdate = ClientMessage.appleAutoFramebufferUpdate(
            intervalMilliseconds: 0,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        await connection.enqueueServerBytes(Self.framebufferUpdate([
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: 2, height: height,
                    encoding: Encoding.appleMultiVariantScreenshare.rawValue),
                Data([0, 0, 0, 1, 0])
            ),
        ]))

        let requestedRemainder = await Self.waitUntil {
            let sent = await connection.sentBytes()
            return Self.occurrenceCount(of: fullRequest, in: sent) == 2
        }
        XCTAssertTrue(requestedRemainder)
        var sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: autoUpdate, in: sent), 0)

        await connection.enqueueServerBytes(Self.framebufferUpdate([
            (
                Self.rectangleHeader(
                    x: 2, y: 0, width: 2, height: height,
                    encoding: Encoding.appleMultiVariantScreenshare.rawValue),
                Data([0, 0, 0, 1, 0])
            ),
        ]))

        let updateCount = await updateTask.value
        XCTAssertEqual(updateCount, 2)
        let enabledAutoUpdates = await Self.waitUntil {
            let sent = await connection.sentBytes()
            return Self.occurrenceCount(of: autoUpdate, in: sent) == 1
        }
        XCTAssertTrue(enabledAutoUpdates)
        sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: fullRequest, in: sent), 2)
        XCTAssertEqual(Self.occurrenceCount(of: autoUpdate, in: sent), 1)
        await session.disconnect()
    }

    func testAppleStandardCombinedDisplayAcceptsInitialDCTReference() async throws {
        let connection = ScriptedRFBConnection()
        let width: UInt16 = 4
        let height: UInt16 = 1

        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: width, height: height, name: "apple-combined"))
        script.append(Self.framebufferUpdate([
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: width, height: height,
                    encoding: Encoding.appleMultiVariantScreenshare.rawValue),
                Data([0, 0, 0, 1, 0])
            ),
        ]))
        await connection.enqueueServerBytes(script)

        let encodings: [Encoding] = [
            .appleMultiVariantScreenshare,
            .unknown(1105), .unknown(1104),
            .serverDisplayInfo, .raw,
        ]
        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: encodings,
            displayCount: 2,
            connection: connection)
        let updateTask = Task {
            for await event in session.events {
                guard case .framebufferUpdate = event else { continue }
                try? await session.finishFramebufferUpdate()
                return true
            }
            return false
        }

        try await session.connect()

        let globalSetDisplay = Data([
            0x0d, 0x01, 0x00, 0x00,
            0xff, 0xff, 0xff, 0xff,
        ])
        let fullRequest = ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        let autoUpdate = ClientMessage.appleAutoFramebufferUpdate(
            intervalMilliseconds: 0,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        let enabledAutoUpdates = await Self.waitUntil {
            let sent = await connection.sentBytes()
            return sent.range(of: globalSetDisplay) != nil
                && sent.suffix(autoUpdate.count) == autoUpdate
        }
        XCTAssertTrue(enabledAutoUpdates)
        let receivedUpdate = await updateTask.value
        XCTAssertTrue(receivedUpdate)

        let sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: fullRequest, in: sent), 1)
        XCTAssertEqual(Self.occurrenceCount(of: autoUpdate, in: sent), 1)
        if let displayRange = sent.range(of: globalSetDisplay),
           let fullRange = sent.range(of: fullRequest),
           let autoRange = sent.range(of: autoUpdate) {
            XCTAssertLessThan(displayRange.lowerBound, fullRange.lowerBound)
            XCTAssertLessThan(fullRange.lowerBound, autoRange.lowerBound)
        } else {
            XCTFail("Missing combined-display Apple bootstrap message")
        }

        await session.disconnect()
    }

    func testAppleDisplayInfo2EmitsDeduplicatedLoginStateChanges() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: 2, height: 1, name: "apple-login-state"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "secret",
            preferredEncodings: [.unknown(1105), .raw],
            connection: connection)
        let eventTask = Task { () -> [AppleRemoteSessionState] in
            var states: [AppleRemoteSessionState] = []
            for await event in session.events {
                switch event {
                case .appleRemoteSessionState(let state):
                    states.append(state)
                    if states.count == 3 { return states }
                case .framebufferUpdate:
                    try? await session.finishFramebufferUpdate()
                default:
                    break
                }
            }
            return states
        }
        try await session.connect()

        var updates = Data()
        for flags: UInt32 in [0, 0x10, 0x10, 0] {
            updates.append(Self.framebufferUpdate([(
                Self.rectangleHeader(
                    x: 0, y: 0, width: 0, height: 0,
                    encoding: 1105),
                Self.appleDisplayInfo2Payload(screenFlags: flags)
            )]))
        }
        await connection.enqueueServerBytes(updates)

        let states = await eventTask.value
        XCTAssertEqual(states.count, 3)
        XCTAssertFalse(states[0].requiresLogin)
        XCTAssertTrue(states[1].loginWindowActive)
        XCTAssertFalse(states[2].requiresLogin)
        await session.disconnect()
    }

    func testAppleClassicPortableFrameStillActivatesAutoUpdatesAfterFullFrame() async throws {
        let connection = ScriptedRFBConnection()
        let width: UInt16 = 2
        let height: UInt16 = 1
        let encodings: [Encoding] = [.unknown(1105), .unknown(1104), .raw]

        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: width, height: height, name: "apple-portable"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: encodings,
            displayCount: 1,
            connection: connection)
        try await session.connect()

        let fullRequest = ClientMessage.framebufferUpdateRequest(
            incremental: false,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        let autoUpdate = ClientMessage.appleAutoFramebufferUpdate(
            intervalMilliseconds: 0,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        var sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: fullRequest, in: sent), 1)
        XCTAssertEqual(Self.occurrenceCount(of: autoUpdate, in: sent), 0)

        let updateTask = Task {
            for await event in session.events {
                guard case .framebufferUpdate = event else { continue }
                try? await session.finishFramebufferUpdate()
                return true
            }
            return false
        }
        await connection.enqueueServerBytes(Self.framebufferUpdate([
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: width, height: height,
                    encoding: Encoding.raw.rawValue),
                Data(repeating: 0, count: Int(width) * Int(height) * 4)
            ),
        ]))

        let receivedUpdate = await updateTask.value
        XCTAssertTrue(receivedUpdate)
        let enabledAutoUpdates = await Self.waitUntil {
            let sent = await connection.sentBytes()
            return Self.occurrenceCount(of: autoUpdate, in: sent) == 1
        }
        XCTAssertTrue(enabledAutoUpdates)
        sent = await connection.sentBytes()
        XCTAssertEqual(Self.occurrenceCount(of: fullRequest, in: sent), 1)
        XCTAssertEqual(Self.occurrenceCount(of: autoUpdate, in: sent), 1)

        await session.disconnect()
    }

    func testConnectRefusesAppleMediaModeOverCustomTransport() async throws {
        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(ProtocolVersion.apple.wireBytes())
        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: [.appleH264, .zlib, .raw],
            connection: connection)

        do {
            try await session.connect()
            XCTFail("Expected connect() to refuse UDP media over a custom transport")
        } catch let error as VNCProtocolError {
            guard case .protocolViolation = error else {
                XCTFail("Expected protocolViolation, got \(error)")
                return
            }
        }
        // Refused before any handshake traffic.
        let sent = await connection.sentBytes()
        XCTAssertTrue(sent.isEmpty)
    }

    func testConnectAllowsAppleMediaModeOverCustomTransportWithDatagramPath() async throws {
        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(ProtocolVersion.apple.wireBytes())
        await connection.finishServerStream()
        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: [.appleH264, .zlib, .raw],
            connection: connection,
            datagramProvider: { _, _, _ in -1 })

        do {
            try await session.connect()
            XCTFail("Expected connect() to fail on server EOF")
        } catch let error as VNCProtocolError {
            // Gets past the media refusal and fails later on the closed stream.
            XCTAssertEqual(error, .connectionClosed)
        }
        let sent = await connection.sentBytes()
        XCTAssertFalse(sent.isEmpty)
    }

    func testConnectSurfacesConnectionClosedOnTruncatedHandshake() async throws {
        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(Data("RFB 0".utf8))
        await connection.finishServerStream()

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            connection: connection)
        do {
            try await session.connect()
            XCTFail("Expected connect() to fail on server EOF")
        } catch let error as VNCProtocolError {
            XCTAssertEqual(error, .connectionClosed)
        }
    }

    // MARK: - Handshake info + statistics

    func testHandshakeInfoReportsVersionSecurityAndEncryption() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_8.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: 1024, height: 768, name: "scripted"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: [.copyRect, .raw],
            connection: connection)
        try await session.connect()

        let info = await session.handshakeInfo
        XCTAssertEqual(info.serverReportedVersion, .v3_8)
        XCTAssertEqual(info.negotiatedVersion, .v3_8)
        XCTAssertEqual(info.offeredSecurityTypes, [SecurityType.none])
        XCTAssertEqual(info.selectedSecurityType, SecurityType.none)
        XCTAssertEqual(info.contentEncryption, .none)
        XCTAssertNil(info.appleServerCapabilities)
        await session.disconnect()
    }

    func testStatisticsSnapshotCountsFramebufferTraffic() async throws {
        let connection = ScriptedRFBConnection()
        var script = ProtocolVersion.v3_8.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: 1024, height: 768, name: "scripted"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: [.copyRect, .raw],
            connection: connection)
        try await session.connect()

        let initial = await session.statisticsSnapshot()
        XCTAssertEqual(initial.framebufferBytesReceived, 0)
        XCTAssertEqual(initial.framebufferUpdateCount, 0)
        XCTAssertEqual(initial.encodingUsage, [])
        XCTAssertNil(initial.recentInterval)
        XCTAssertFalse(initial.isHighPerformanceMode)

        // Update 1: one raw content rect (2x1, 8 payload bytes).
        let pixels = Data((1...8).map(UInt8.init))
        await connection.enqueueServerBytes(Self.framebufferUpdate([
            (Self.rectangleHeader(
                x: 0, y: 0, width: 2, height: 1,
                encoding: Encoding.raw.rawValue), pixels),
        ]))
        // Update 2: a copyRect content rect and a zero-sized cursor
        // pseudo-rect that must stay out of the encoding-usage map.
        await connection.enqueueServerBytes(Self.framebufferUpdate([
            (Self.rectangleHeader(
                x: 0, y: 0, width: 4, height: 4,
                encoding: Encoding.copyRect.rawValue), Data([0, 0, 0, 0])),
            (Self.rectangleHeader(
                x: 0, y: 0, width: 0, height: 0,
                encoding: Encoding.cursor.rawValue), Data()),
        ]))

        let sawBothUpdates = await Self.withTimeout(seconds: 10) {
            var updates = 0
            for await event in session.events {
                if case .framebufferUpdate = event {
                    updates += 1
                    if updates == 2 { return true }
                }
            }
            return false
        }
        XCTAssertEqual(sawBothUpdates, true)

        try await Task.sleep(for: .milliseconds(300))
        let stats = await session.statisticsSnapshot()
        XCTAssertEqual(stats.framebufferUpdateCount, 2)
        XCTAssertEqual(stats.framebufferRectCount, 3)
        // Update 1: 4 header + 12 rect header + 8 payload = 24 bytes.
        // Update 2: 4 header + (12 + 4) copyRect + (12 + 0) cursor = 32 bytes.
        XCTAssertEqual(stats.framebufferBytesReceived, 56)
        XCTAssertEqual(stats.encodingUsage, [
            EncodingUsage(encoding: .raw, rectangles: 1, bytes: 20),
            EncodingUsage(encoding: .copyRect, rectangles: 1, bytes: 16),
        ])
        XCTAssertNotNil(stats.recentInterval)
        let recentKbps = try XCTUnwrap(stats.recentBitrateKbps)
        XCTAssertGreaterThan(recentKbps, 0)
        XCTAssertNil(stats.recentPacketLossPercent)
        XCTAssertEqual(stats.mediaBytesReceived, 0)
        await session.disconnect()
    }

    // MARK: - Wire-format helpers

    private static func serverInitMessage(
        width: UInt16,
        height: UInt16,
        name: String
    ) -> Data {
        var data = Data()
        data.append(contentsOf: [UInt8(width >> 8), UInt8(width & 0xff)])
        data.append(contentsOf: [UInt8(height >> 8), UInt8(height & 0xff)])
        data.append(PixelFormat.bgra8888.wireBytes())
        let nameBytes = Data(name.utf8)
        let length = UInt32(nameBytes.count)
        data.append(contentsOf: [
            UInt8((length >> 24) & 0xff),
            UInt8((length >> 16) & 0xff),
            UInt8((length >> 8) & 0xff),
            UInt8(length & 0xff),
        ])
        data.append(nameBytes)
        return data
    }

    private static func appleServerInitMessage(
        width: UInt16,
        height: UInt16,
        name: String,
        flags: UInt8 = 0x54,
        serverCommands: [UInt8] = []
    ) -> Data {
        var field = Data([
            0x00, 0x00,              // status/reserved
            0x00, 0x00, 0x00, flags, // Apple server flags
        ])
        var bitmap = Data(repeating: 0, count: 16) // server-command bitmap
        for command in serverCommands {
            bitmap[Int(command >> 3)] |= 0x80 >> (command & 7)
        }
        field.append(bitmap)
        field.append(Data(name.utf8))

        var data = Data()
        data.append(contentsOf: [UInt8(width >> 8), UInt8(width & 0xff)])
        data.append(contentsOf: [UInt8(height >> 8), UInt8(height & 0xff)])
        data.append(PixelFormat.bgra8888.wireBytes())
        data.append(uint32Bytes(UInt32(field.count)))
        data.append(field)
        return data
    }

    private static func appleSessionActionAdvertisement(
        allowedActions: UInt32,
        machineName: String
    ) -> Data {
        var message = Data([
            0x00, 0x4a,
            0x00, 0x01,
            UInt8((allowedActions >> 24) & 0xff),
            UInt8((allowedActions >> 16) & 0xff),
            UInt8((allowedActions >> 8) & 0xff),
            UInt8(allowedActions & 0xff),
            0x00, 0x00, 0x00, 0x00,
        ])
        var name = Data(machineName.utf8.prefix(63))
        name.append(Data(repeating: 0, count: 64 - name.count))
        message.append(name)
        return message
    }

    private static func appleConsoleSessionSelectionMessage(action: UInt8 = 1) -> Data {
        var request = Data(repeating: 0, count: 74)
        request[0] = 0x00
        request[1] = 0x48
        request[2] = 0x00
        request[3] = 0x01
        request[8] = action
        let clientName = Data("rootshell".utf8)
        request.replaceSubrange(10..<(10 + clientName.count), with: clientName)
        return request
    }

    private static func rectangleHeader(
        x: UInt16,
        y: UInt16,
        width: UInt16,
        height: UInt16,
        encoding: Int32
    ) -> Data {
        var data = Data()
        for value in [x, y, width, height] {
            data.append(contentsOf: [UInt8(value >> 8), UInt8(value & 0xff)])
        }
        let raw = UInt32(bitPattern: encoding)
        data.append(contentsOf: [
            UInt8((raw >> 24) & 0xff),
            UInt8((raw >> 16) & 0xff),
            UInt8((raw >> 8) & 0xff),
            UInt8(raw & 0xff),
        ])
        return data
    }

    private static func framebufferUpdate(
        _ rects: [(header: Data, payload: Data)]
    ) -> Data {
        var data = Data([
            0,
            0,
            UInt8((rects.count >> 8) & 0xff),
            UInt8(rects.count & 0xff),
        ])
        for rect in rects {
            data.append(rect.header)
            data.append(rect.payload)
        }
        return data
    }

    private static func uint32Bytes(_ value: UInt32) -> Data {
        Data([
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ])
    }

    private static func appleDisplayInfoPayload(
        _ display: AppleDisplayInfo
    ) -> Data {
        var data = Data()
        for value in [
            display.displayIndex,
            UInt32(bitPattern: display.originX),
            UInt32(bitPattern: display.originY),
            display.width,
            display.height,
            display.flags,
        ] {
            data.append(uint32Bytes(value))
        }
        return data
    }

    private static func appleDisplayInfo2Payload(
        screenFlags: UInt32
    ) -> Data {
        var data = Data(repeating: 0, count: 20)
        data[0] = 0
        data[1] = 18
        data[2] = 0
        data[3] = 5
        data[16] = UInt8((screenFlags >> 24) & 0xff)
        data[17] = UInt8((screenFlags >> 16) & 0xff)
        data[18] = UInt8((screenFlags >> 8) & 0xff)
        data[19] = UInt8(screenFlags & 0xff)
        return data
    }

    private static func occurrenceCount(of pattern: Data, in data: Data) -> Int {
        let patternBytes = [UInt8](pattern)
        let bytes = [UInt8](data)
        guard !patternBytes.isEmpty, patternBytes.count <= bytes.count else { return 0 }

        return (0...(bytes.count - patternBytes.count)).reduce(into: 0) { count, offset in
            if bytes[offset..<(offset + patternBytes.count)].elementsEqual(patternBytes) {
                count += 1
            }
        }
    }

    private static func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @escaping @Sendable () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    func testAppleAutoUpdatePipelinesUpToThreeUpdatesThroughDirectSink() async throws {
        let connection = ScriptedRFBConnection()
        let width: UInt16 = 4
        let height: UInt16 = 1

        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: width, height: height, name: "apple-dct-pipeline"))
        // Initial full DCT type-0 frame finishes bootstrap and enables auto-updates.
        script.append(Self.framebufferUpdate([(
            Self.rectangleHeader(
                x: 0, y: 0, width: width, height: height,
                encoding: Encoding.appleMultiVariantScreenshare.rawValue),
            Data([0, 0, 0, 1, 0])
        )]))
        await connection.enqueueServerBytes(script)

        let directCounter = LockedIntCounter()
        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: Self.appleDCTEncodings,
            displayCount: 2,
            connection: connection)
        await session.setFramebufferUpdateSink { _ in
            directCounter.increment()
            return true
        }
        try await session.connect()

        // Acknowledge the bootstrap update so appleAutoUpdateActive turns on.
        let gotBootstrap = await Self.waitUntil { directCounter.value == 1 }
        XCTAssertTrue(gotBootstrap)
        try await session.finishDirectFramebufferUpdate()

        let autoUpdate = ClientMessage.appleAutoFramebufferUpdate(
            intervalMilliseconds: 0,
            x: 0, y: 0, width: width, height: height
        ).serialize()
        let autoEnabled = await Self.waitUntil {
            let sent = await connection.sentBytes()
            return Self.occurrenceCount(of: autoUpdate, in: sent) == 1
        }
        XCTAssertTrue(autoEnabled)

        // Enqueue 4 small auto-update refinement frames without acknowledging any.
        // Bounded auto-update pipelining (depth = 3) must deliver 3 immediately
        // and apply backpressure before reading the 4th.
        var burst = Data()
        for _ in 0..<4 {
            burst.append(Self.framebufferUpdate([(
                Self.rectangleHeader(
                    x: 0, y: 0, width: width, height: height,
                    encoding: Encoding.appleMultiVariantScreenshare.rawValue),
                Data([0, 0, 0, 4, 1, 0, 0, 0])
            )]))
        }
        await connection.enqueueServerBytes(burst)

        let deliveredThree = await Self.waitUntil { directCounter.value == 4 }
        XCTAssertTrue(deliveredThree)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(directCounter.value, 4, "4th in-flight auto-update must wait for credit")

        // Returning one credit releases the 4th update.
        try await session.finishDirectFramebufferUpdate()
        let deliveredFourth = await Self.waitUntil { directCounter.value == 5 }
        XCTAssertTrue(deliveredFourth)

        await session.disconnect()
    }

    func testBufferedControlReadEnforces256MiBExactReadLimitForOversizedDCTRecord() async throws {
        let connection = ScriptedRFBConnection()
        // Huge geometry (16384x4096x4x2 = 512 MiB) would exceed 256 MiB if
        // maxFramebufferPayloadBytes were not clamped to TCPConnection.maxExactReadBytes.
        let width: UInt16 = 16_384
        let height: UInt16 = 4_096

        var script = ProtocolVersion.apple.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: width, height: height, name: "oversized-dct-limit"))
        await connection.enqueueServerBytes(script)

        let session = TransportSession(
            host: "scripted.test",
            port: 5900,
            password: "",
            preferredEncodings: Self.appleDCTEncodings,
            connection: connection)
        try await session.connect()

        // Send a tiny rect followed immediately in the same read chunk by an
        // oversized 256 MiB DCT record header so `controlReadBuffer` is non-empty
        // when the oversized length is parsed.
        var burst = Data()
        burst.append(Self.framebufferUpdate([
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: 1, height: 1,
                    encoding: Encoding.appleMultiVariantScreenshare.rawValue),
                Data([0, 0, 0, 1, 0])
            ),
            (
                Self.rectangleHeader(
                    x: 0, y: 0, width: 1, height: 1,
                    encoding: Encoding.appleMultiVariantScreenshare.rawValue),
                // Declared payload length = 256 MiB (0x10_00_00_00), with 4 trailing
                // bytes buffered in the same TCP read chunk.
                Data([0x10, 0x00, 0x00, 0x00, 0xAA, 0xBB, 0xCC, 0xDD])
            ),
        ]))
        await connection.enqueueServerBytes(burst)

        let observedError: VNCProtocolError? = await Self.withTimeout(seconds: 3) {
            for await event in session.events {
                if case .error(let error) = event {
                    return error
                }
            }
            return nil
        } ?? nil

        guard case .protocolViolation(let message) = observedError else {
            XCTFail("Expected protocolViolation for oversized buffered DCT record, got \(String(describing: observedError))")
            await session.disconnect()
            return
        }
        XCTAssertTrue(message.contains("payload bytes") || message.contains("refusing"), "Unexpected error: \(message)")
        await session.disconnect()
    }

    /// Bound an event-stream wait so a protocol bug fails the test instead of
    /// hanging the suite. Returns nil on timeout.
    private static func withTimeout<Result: Sendable>(
        seconds: Int,
        _ operation: @escaping @Sendable () async -> Result
    ) async -> Result? {
        await withTaskGroup(of: Result?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

private final class LockedIntCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func increment() {
        lock.lock()
        storage += 1
        lock.unlock()
    }
}

private final class LockedResizeSettledStates: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Bool] = []

    func append(_ value: Bool) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    func snapshot() -> [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}
