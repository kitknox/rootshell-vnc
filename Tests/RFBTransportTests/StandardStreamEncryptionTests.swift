import CommonCrypto
import Foundation
import os
import RFBProtocol
@testable import rootshellVNC
import XCTest
@testable import RFBTransport

/// Standard-mode whole-stream encryption against a scripted Mac, and the
/// servers that must keep today's plain stream.
final class StandardStreamEncryptionTests: XCTestCase {

    fileprivate static let setEncryption = MessageWriter.writeAppleSetEncryption(level: 1)
    fileprivate static let decryptReceived = MessageWriter.writeAppleDecryptReceived()

    func testSetEncryptionWireBytes() {
        XCTAssertEqual(Self.setEncryption, Data([
            0x12, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        ]))
        XCTAssertEqual(Self.decryptReceived, Data([0x12, 0x00, 0x00, 0x02, 0x00, 0x01, 0x00, 0x00]))
    }

    func testFullRefreshSkipsEncryptedRecordAlreadyPartlyBuffered() async throws {
        let mac = try await EncryptedMac.start(reply: .keyOnly, answersAtOnce: false)
        let sender = try AppleComCryptionChannel(key: EncryptedMac.streamKey, iv: EncryptedMac.streamIV)
        let fill = Self.framebufferUpdate(
            encoding: Encoding.tight.rawValue, width: 1920, height: 1080, payload: Data([0x80, 1, 2, 3]))
        var old = Data()
        let next = try sender.appendFramedRecords(of: fill, firstPacketID: 0, to: &old)
        var fresh = Data()
        _ = try sender.appendFramedRecords(of: fill, firstPacketID: next, to: &fresh)

        // The key update and the start of an older encrypted record share a read.
        await mac.connection.enqueueServerBytes(mac.reply + old.prefix(5))
        try await mac.connected()
        try await mac.session.requestFullFramebuffer()
        await mac.connection.enqueueServerBytes(old.dropFirst(5))
        try await mac.waitFor(["encrypted", "update 7"])
        let hasBase = await mac.session.hasFullFramebufferBase
        XCTAssertFalse(hasBase)
        await mac.connection.enqueueServerBytes(fresh)
        try await mac.waitFor(["update 7", "update 7"])
        let received = await mac.session.hasFullFramebufferBase
        XCTAssertTrue(received)
        await mac.session.disconnect()
    }

    func testMacSwitchesBothDirectionsAfterKeyUpdate() async throws {
        let mac = try await EncryptedMac.connect()
        let encryption = await mac.session.handshakeInfo.contentEncryption
        XCTAssertEqual(encryption, .appleComCryption(cipherMode: nil, keyLength: 128, mediaSRTP: false))

        // SetEncryption leads the first update request, so no pixels can
        // leave the Mac before the key update.
        try await mac.session.requestFramebufferUpdate(incremental: true)
        let sent = await mac.connection.sentBytes()
        let setEncryption = try XCTUnwrap(sent.range(of: Self.setEncryption))
        let firstRequest = try XCTUnwrap(sent.range(of: ClientMessage.framebufferUpdateRequest(
            incremental: false, x: 0, y: 0, width: 1920, height: 1080).serialize()))
        XCTAssertLessThan(setEncryption.lowerBound, firstRequest.lowerBound)

        // Plaintext up to and including command 2; ComCryption after it.
        let plaintext = try mac.clientPlaintextAfterSwitch(sent)
        XCTAssertEqual(plaintext.first, 3, "first encrypted message is an update request")
        await mac.session.disconnect()
    }

    /// Encryption order must be wire order: a second write waits in the
    /// session, unencrypted, while the first is held in the transport.
    func testEncryptedWritesStayInEncryptionOrder() async throws {
        let mac = try await EncryptedMac.connect()
        let session = mac.session
        await mac.connection.holdSends()
        let pointer = Task { try await session.sendPointerEvent(buttonMask: 0, x: 10, y: 20) }
        let request = Task { try await session.requestFramebufferUpdate(incremental: true) }
        for _ in 0..<200 where await mac.connection.heldSendCount == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        try await Task.sleep(for: .milliseconds(50))
        let held = await mac.connection.heldSendCount
        XCTAssertEqual(held, 1, "only one write may be in the transport at a time")
        await mac.connection.releaseSends()
        try await pointer.value
        try await request.value

        let plaintext = try mac.clientPlaintextAfterSwitch(await mac.connection.sentBytes())
        XCTAssertFalse(plaintext.isEmpty)
        await session.disconnect()
    }

    /// Neither connect() nor ServerInit completes until the key update has
    /// switched the stream, so a caller's first write is already encrypted.
    func testConnectWaitsForTheKeyUpdate() async throws {
        let mac = try await EncryptedMac.start(answersAtOnce: false)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(mac.didConnect.withLock { $0 }, "connect() returned before the key")
        XCTAssertFalse(mac.events.withLock { $0 }.contains { $0.hasPrefix("serverInit") || $0 == "operational" })

        await mac.answer()
        try await mac.connected()
        try await mac.session.sendClipboardText("secret-clip")
        let sent = await mac.connection.sentBytes()
        XCTAssertNil(sent.range(of: Data("secret-clip".utf8)), "clipboard left in plaintext")
        XCTAssertNotNil(try mac.clientPlaintextAfterSwitch(sent).range(of: Data("secret-clip".utf8)))
        try await mac.waitFor(["operational", "serverInit encrypted", "encrypted", "update raw"])
        await mac.session.disconnect()
    }

    /// Events from the update that carries the key reach the app after it
    /// is connected, never before ServerInit.
    func testFirstUpdateEventsFollowServerInit() async throws {
        let mac = try await EncryptedMac.start(reply: .keyWithDisplayInfo)
        try await mac.waitFor(["serverInit encrypted", "displayInfo", "encrypted", "update raw"])
        let log = mac.events.withLock { $0 }
        let serverInit = try XCTUnwrap(log.firstIndex(of: "serverInit encrypted"))
        let displayInfo = try XCTUnwrap(log.firstIndex(of: "displayInfo"))
        XCTAssertLessThan(serverInit, displayInfo)
        await mac.session.disconnect()
    }

    /// A key rect followed by slow pixels in the same update: nothing is
    /// published until the whole update is read and the switch is in place.
    func testKeyThenSlowPixelsPublishesAfterTheSwitch() async throws {
        let mac = try await EncryptedMac.start(reply: .keyWithPixels, answersAtOnce: false)
        // Update header, key rect, raw rect header and 2 of its 8 pixel bytes.
        let partial = 4 + (12 + 36) + 12 + 2
        await mac.connection.enqueueServerBytes(mac.reply.prefix(partial))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(mac.events.withLock { $0 }.contains { $0.hasPrefix("serverInit") })
        XCTAssertFalse(mac.didConnect.withLock { $0 })

        await mac.connection.enqueueServerBytes(mac.reply.dropFirst(partial))
        try await mac.connected()
        try await mac.waitFor(["serverInit encrypted", "update 1103 raw", "encrypted", "update raw"])
        await mac.session.disconnect()
    }

    /// A key after another rect still settles the update: nothing connects
    /// until the whole update is read and the switch is in place.
    func testPixelsThenSlowKeyPublishesAfterTheSwitch() async throws {
        let mac = try await EncryptedMac.start(reply: .pixelsThenKey, answersAtOnce: false)
        // Update header, raw rect, and the key rect header plus 4 bytes.
        let partial = 4 + (12 + 8) + 12 + 4
        await mac.connection.enqueueServerBytes(mac.reply.prefix(partial))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(mac.events.withLock { $0 }.contains { $0.hasPrefix("serverInit") })
        XCTAssertFalse(mac.didConnect.withLock { $0 })

        await mac.connection.enqueueServerBytes(mac.reply.dropFirst(partial))
        try await mac.connected()
        try await mac.waitFor(["serverInit encrypted", "update raw 1103", "encrypted", "update raw"])
        await mac.session.disconnect()
    }

    /// A peer that closes before the key update fails connect(): success is
    /// only a settled connection.
    func testConnectFailsWhenThePeerClosesBeforeTheKey() async throws {
        let mac = try await EncryptedMac.start(answersAtOnce: false)
        await mac.connection.finishServerStream()
        do {
            try await mac.connecting.value
            XCTFail("connect() succeeded without a settled negotiation")
        } catch {}
    }

    /// Cancelling a connect() that waits for the key ends the half-open
    /// session and throws CancellationError.
    func testCancellingConnectEndsTheNegotiation() async throws {
        let mac = try await EncryptedMac.start(answersAtOnce: false)
        try await Task.sleep(for: .milliseconds(20))
        mac.connecting.cancel()
        do {
            try await mac.connecting.value
            XCTFail("a cancelled connect() succeeded")
        } catch is CancellationError {
        } catch {
            XCTFail("expected CancellationError, got \(error)")
        }
        // Disconnected: a write now fails instead of reaching the wire.
        do {
            try await mac.session.sendPointerEvent(buttonMask: 0, x: 1, y: 1)
            XCTFail("the session still writes after a cancelled connect()")
        } catch {}
    }

    /// A Mac whose first update carries no key declined SetEncryption: the app
    /// connects at once, unencrypted, and nothing is held back.
    func testMacThatDeclinesConnectsUnencrypted() async throws {
        let mac = try await EncryptedMac.start(reply: .plaintextPixels)
        try await mac.waitFor(["serverInit plain", "update raw"])
        try await mac.session.sendClipboardText("plain-clip")
        let sent = await mac.connection.sentBytes()
        XCTAssertNotNil(sent.range(of: Data("plain-clip".utf8)))
        XCTAssertNil(sent.range(of: Self.decryptReceived))
        let encryption = await mac.session.handshakeInfo.contentEncryption
        XCTAssertEqual(encryption, VNCContentEncryption.none)
        await mac.session.disconnect()
    }

    /// Pixels in the update that carries the key were read in plaintext, so
    /// they come before the switch is announced.
    func testPixelsBesideTheKeyArriveBeforeTheSwitch() async throws {
        let mac = try await EncryptedMac.start(reply: .keyWithPixels)
        try await mac.waitFor(["serverInit encrypted", "update 1103 raw", "encrypted", "update raw"])
        let log = mac.events.withLock { $0 }
        XCTAssertEqual(
            Array(log.filter { $0 != "operational" }.prefix(4)),
            ["serverInit encrypted", "update 1103 raw", "encrypted", "update raw"])
        await mac.session.disconnect()
    }

    /// A lost encrypted record breaks the CBC chain for good: the failed write
    /// ends the session itself, and later writes fail instead of desyncing.
    func testFailedEncryptedWriteEndsTheSession() async throws {
        let mac = try await EncryptedMac.connect()
        await mac.connection.failNextSend()
        do {
            try await mac.session.requestFramebufferUpdate(incremental: true)
            XCTFail("the scripted failure was not reported")
        } catch {}
        let afterFailure = await mac.connection.sentBytes()
        do {
            try await mac.session.sendPointerEvent(buttonMask: 0, x: 1, y: 1)
            XCTFail("a write after the failure went through")
        } catch {}
        let sent = await mac.connection.sentBytes()
        XCTAssertEqual(sent, afterFailure, "nothing reaches the wire after a failed record")
        try await mac.waitFor(["disconnected"])
    }

    func testOversizedZlibHeaderSplitAcrossComCryptionRecordsTerminatesSession() async throws {
        try await assertEncryptedSizeViolation(.zlib, useComCryption: true)
    }

    func testOversizedZRLEHeaderInLegacyCBCRecordTerminatesSession() async throws {
        try await assertEncryptedSizeViolation(.zrle, useComCryption: false)
    }

    private func assertEncryptedSizeViolation(
        _ encoding: Encoding, useComCryption: Bool
    ) async throws {
        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(Self.appleHandshake(dhAuth: true, serverCommands: []))
        let negotiated = OSAllocatedUnfairLock<Data?>(initialState: nil)
        await connection.setOnSend { data in
            negotiated.withLock { key in
                if key == nil { key = Self.dhPeer.sessionKey(fromResponse: data) }
            }
            return nil
        }
        let session = TransportSession(
            host: "127.0.0.1", port: 5900, password: "p", username: "u",
            preferredEncodings: [.appleH264, .mediaStreamOffer, encoding],
            connection: connection, datagramProvider: { _, _, _ in -1 })
        try await session.connect()
        let key = try XCTUnwrap(negotiated.withLock { $0 })
        let header = Self.framebufferUpdate(
            encoding: encoding.rawValue, width: 16_385, height: 16_384, payload: Data())
        let offer: Data
        var records = Data()
        if useComCryption {
            // Switch to ComCryption and split the header across records.
            offer = Self.keyUpdate(
                key: EncryptedMac.streamKey, iv: EncryptedMac.streamIV, sessionKey: key)
            records = try EncryptedMac.encrypted(header)
        } else {
            // A regular offer keeps the legacy AES-CBC control channel.
            offer = Data(count: AppleMediaStreamOffer.wirePayloadSize)
            let channel = try AESCBCChannel(sendKey: key, recvKey: key)
            let record = try channel.encrypt(header)
            records.append(contentsOf: [0, UInt8(record.count)])
            records.append(record)
        }
        await connection.enqueueServerBytes(Self.framebufferUpdate(
            encoding: Encoding.mediaStreamOffer.rawValue, payload: offer) + records)
        // A swallowed parse error would surface as EOF instead of a size violation.
        await connection.finishServerStream()
        var error: VNCProtocolError?
        var disconnected = false
        for await event in session.events {
            if case .error(let failure) = event { error = failure }
            if case .disconnected = event { disconnected = true }
        }
        XCTAssertTrue(disconnected)
        guard case .protocolViolation(let detail) = error else {
            return XCTFail("Expected size violation for \(encoding), got \(String(describing: error))")
        }
        XCTAssertTrue(detail.contains("16385x16384"))
    }

    func testNonAppleServerKeepsPlainStream() async throws {
        var script = ProtocolVersion.v3_8.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue, 0, 0, 0, 0])
        script.append(Self.serverInit(nameField: Data("Linux".utf8)))
        try await assertPlainStream(script)
    }

    func testAppleServerWithoutKeyExchangeKeepsPlainStream() async throws {
        try await assertPlainStream(Self.appleHandshake(dhAuth: false, serverCommands: [0x12]))
    }

    func testAppleServerWithoutSetEncryptionKeepsPlainStream() async throws {
        try await assertPlainStream(Self.appleHandshake(dhAuth: true, serverCommands: []))
    }

    // MARK: - Helpers

    private func assertPlainStream(_ script: Data) async throws {
        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(script)
        let session = TransportSession(
            host: "server.test", port: 5900, password: "p", username: "u",
            preferredEncodings: [.raw], connection: connection)
        try await session.connect()
        try await session.requestFramebufferUpdate(incremental: true)

        let sent = await connection.sentBytes()
        XCTAssertNil(sent.range(of: Self.setEncryption))
        XCTAssertNil(sent.range(of: Self.decryptReceived))
        let encryption = await session.handshakeInfo.contentEncryption
        XCTAssertEqual(encryption, VNCContentEncryption.none)
        await session.disconnect()
    }

    /// The Mac's side of type 30.
    fileprivate static let dhPeer = AppleDHTestPeer.rfc2409Group1

    fileprivate static func appleHandshake(dhAuth: Bool, serverCommands: [UInt8]) -> Data {
        var script = ProtocolVersion.apple.wireBytes()
        if dhAuth {
            script.append(contentsOf: [1, SecurityType.apple30.rawValue])
            script.append(dhPeer.challenge())
        } else {
            script.append(contentsOf: [1, SecurityType.none.rawValue])
        }
        script.append(contentsOf: [0, 0, 0, 0])

        var field = Data([0x00, 0x00, 0x00, 0x00, 0x00, 0x52])
        var bitmap = Data(repeating: 0, count: 16)
        for command in serverCommands {
            bitmap[Int(command) / 8] |= 0x80 >> (command % 8)
        }
        field.append(bitmap)
        field.append(Data("Mac".utf8))
        script.append(serverInit(nameField: field))
        return script
    }

    /// 0x44f payload: mode 1, then the stream key and IV in AES-ECB under
    /// the session key.
    fileprivate static func keyUpdate(key: Data, iv: Data, sessionKey: Data) -> Data {
        var payload = Data([0, 0, 0, 1])
        payload.append(ecbEncrypt(key + iv, key: sessionKey))
        return payload
    }

    fileprivate static func ecbEncrypt(_ data: Data, key: Data) -> Data {
        var output = Data(count: data.count)
        var moved = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionECBMode), keyBytes.baseAddress, key.count, nil,
                            input.baseAddress, data.count, out.baseAddress, data.count, &moved)
                }
            }
        }
        precondition(status == kCCSuccess && moved == data.count)
        return output
    }

    fileprivate static func framebufferUpdate(
        encoding: Int32, width: UInt16 = 0, height: UInt16 = 0, payload: Data
    ) -> Data {
        var data = Data([0, 0, 0, 1, 0, 0, 0, 0])
        data.append(contentsOf: [UInt8(width >> 8), UInt8(width & 0xFF),
                                 UInt8(height >> 8), UInt8(height & 0xFF)])
        let raw = UInt32(bitPattern: encoding)
        data.append(contentsOf: [UInt8(raw >> 24), UInt8((raw >> 16) & 0xFF),
                                 UInt8((raw >> 8) & 0xFF), UInt8(raw & 0xFF)])
        data.append(payload)
        return data
    }

    fileprivate static func serverInit(nameField: Data) -> Data {
        var data = Data([0x07, 0x80, 0x04, 0x38]) // 1920x1080
        data.append(PixelFormat.bgra8888.wireBytes())
        AppleClipboardProtocol.appendUInt32BE(UInt32(nameField.count), to: &data)
        data.append(nameField)
        return data
    }
}

/// A scripted Mac. It answers the SetEncryption burst (only when the burst
/// advertises 1103, for the key replies) at once or on `answer()`.
private struct EncryptedMac {
    enum Reply {
        case keyOnly
        /// Key update, then one raw update split across two encrypted records.
        case keyUpdate
        /// Key update and a raw rect in one plaintext update, then an
        /// encrypted raw update.
        case keyWithPixels
        /// The key and a ServerDisplayInfo rect in one update, then an
        /// encrypted raw update.
        case keyWithDisplayInfo
        /// A raw rect, then the key, in one plaintext update, then an
        /// encrypted raw update.
        case pixelsThenKey
        /// A Mac that is not encrypting: one plaintext raw update.
        case plaintextPixels
    }

    static let streamKey = Data((0..<16).map { UInt8($0 &* 7 &+ 1) })
    static let streamIV = Data((0..<16).map { UInt8($0 &* 11 &+ 3) })
    static let pixels = Data([1, 2, 3, 4, 5, 6, 7, 8])

    let session: TransportSession
    let connection: ScriptedRFBConnection
    /// "serverInit encrypted|plain", "update <encodings>", "encrypted" and
    /// "disconnected", in arrival order.
    let events: OSAllocatedUnfairLock<[String]>
    /// The bytes `answer()` sends.
    let reply: Data
    let connecting: Task<Void, Error>
    /// Set when connect() returns.
    let didConnect: OSAllocatedUnfairLock<Bool>

    /// Connected, switched, and the first encrypted update decoded.
    static func connect() async throws -> EncryptedMac {
        let mac = try await start()
        try await mac.waitFor(["encrypted", "update raw"])
        return mac
    }

    static func start(reply kind: Reply = .keyUpdate, answersAtOnce: Bool = true) async throws -> EncryptedMac {
        typealias Tests = StandardStreamEncryptionTests
        let pixelRect = rect(encoding: 0, width: 2, height: 1, payload: pixels)
        let encryptedUpdate = try encrypted(update(pixelRect))
        // The key update is sealed under the session key, which the Mac
        // has only once the client's public key arrives.
        let replyUnder: @Sendable (Data) -> Data = { sessionKey in
            let keyRect = rect(
                encoding: 1103,
                payload: Tests.keyUpdate(key: streamKey, iv: streamIV, sessionKey: sessionKey))
            switch kind {
            case .keyOnly: return update(keyRect)
            case .keyUpdate: return update(keyRect) + encryptedUpdate
            case .keyWithPixels: return update(keyRect, pixelRect) + encryptedUpdate
            case .pixelsThenKey: return update(pixelRect, keyRect) + encryptedUpdate
            case .keyWithDisplayInfo:
                var display = Data(count: 24) // index 0 at 0,0, 1920x1080
                display[14] = 0x07; display[15] = 0x80; display[18] = 0x04; display[19] = 0x38
                return update(keyRect, rect(encoding: -300, payload: display)) + encryptedUpdate
            case .plaintextPixels: return update(pixelRect)
            }
        }

        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(Tests.appleHandshake(dhAuth: true, serverCommands: [0x12]))
        let needsAdvertisement = kind != .plaintextPixels
        let answered = OSAllocatedUnfairLock(initialState: false)
        let sessionKey = OSAllocatedUnfairLock<Data?>(initialState: nil)
        await connection.setOnSend { data in
            guard let key = sessionKey.withLock({ $0 }) else {
                sessionKey.withLock { $0 = Tests.dhPeer.sessionKey(fromResponse: data) }
                return nil
            }
            guard answersAtOnce,
                  data.range(of: Tests.setEncryption) != nil,
                  !needsAdvertisement || advertisedEncodings(inBurst: data).contains(1103),
                  answered.withLock({ done in defer { done = true }; return !done }) else {
                return nil
            }
            return replyUnder(key)
        }

        let session = TransportSession(
            host: "mac.test", port: 5900, password: "p", username: "u",
            preferredEncodings: [.raw], connection: connection)
        let events = OSAllocatedUnfairLock(initialState: [String]())
        Task {
            for await event in session.events {
                switch event {
                case .serverInit:
                    let encrypted = await session.handshakeInfo.contentEncryption != .none
                    events.withLock { $0.append(encrypted ? "serverInit encrypted" : "serverInit plain") }
                case .standardStreamEncrypted:
                    events.withLock { $0.append("encrypted") }
                case .disconnected:
                    events.withLock { $0.append("disconnected") }
                case .stateChanged(let state) where state == .operational:
                    events.withLock { $0.append("operational") }
                case .displayInfo:
                    events.withLock { $0.append("displayInfo") }
                case .framebufferUpdate(let rects):
                    let names = rects.map { $0.0.encoding == .raw ? "raw" : "\($0.0.encoding.rawValue)" }
                    events.withLock { $0.append("update " + names.joined(separator: " ")) }
                    // The credit releases the next update request.
                    try? await session.finishFramebufferUpdate()
                default:
                    continue
                }
            }
        }
        // connect() returns once encryption is settled, so a held reply
        // keeps it waiting.
        let didConnect = OSAllocatedUnfairLock(initialState: false)
        let connecting = Task {
            try await session.connect()
            didConnect.withLock { $0 = true }
        }
        // Up to 2 s for the client's half of the key exchange.
        for _ in 0..<400 where sessionKey.withLock({ $0 }) == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        let key = try XCTUnwrap(sessionKey.withLock { $0 }, "the client never answered type 30")
        let mac = EncryptedMac(
            session: session, connection: connection, events: events,
            reply: replyUnder(key), connecting: connecting, didConnect: didConnect)
        if answersAtOnce { try await mac.connected() }
        return mac
    }

    func answer() async {
        await connection.enqueueServerBytes(reply)
    }

    /// Waits up to 2 s for connect() to return.
    func connected() async throws {
        for _ in 0..<400 where !didConnect.withLock({ $0 }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        if !didConnect.withLock({ $0 }) {
            // Bounded: a missing key reply fails the test instead of hanging.
            await connection.close()
            XCTFail("connect() never returned; events \(events.withLock { $0 })")
        }
        try await connecting.value
    }

    /// Waits up to 2 s for `expected` to appear, in order, in the event log.
    func waitFor(_ expected: [String]) async throws {
        for _ in 0..<400 {
            let log = events.withLock { $0 }
            var remaining = expected[...]
            for entry in log where entry == remaining.first { remaining = remaining.dropFirst() }
            if remaining.isEmpty { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("events \(events.withLock { $0 }) never showed \(expected)")
    }

    /// Everything the client sent after command 2, decrypted as the Mac would.
    func clientPlaintextAfterSwitch(_ sent: Data) throws -> Data {
        let switchPoint = try XCTUnwrap(sent.range(of: StandardStreamEncryptionTests.decryptReceived))
        let encrypted = Data(sent[switchPoint.upperBound...])
        let macReceives = try AppleComCryptionChannel(key: Self.streamKey, iv: Self.streamIV)
        var offset = 0
        var packetID: UInt32 = 0
        var plaintext = Data()
        _ = try macReceives.decryptFramedRecords(
            in: encrypted, offset: &offset, expectedPacketID: &packetID, appendingTo: &plaintext)
        XCTAssertEqual(offset, encrypted.count, "everything after command 2 is whole records")
        return plaintext
    }

    fileprivate static func rect(encoding: Int32, width: UInt16 = 0, height: UInt16 = 0, payload: Data) -> Data {
        // framebufferUpdate builds a one-rect update; drop its 4-byte header.
        StandardStreamEncryptionTests.framebufferUpdate(
            encoding: encoding, width: width, height: height, payload: payload).dropFirst(4)
    }

    fileprivate static func update(_ rects: Data...) -> Data {
        var data = Data([0, 0, 0, UInt8(rects.count)])
        rects.forEach { data.append($0) }
        return data
    }

    /// The update split across two records, packet IDs 0 and 1.
    fileprivate static func encrypted(_ update: Data) throws -> Data {
        let macSends = try AppleComCryptionChannel(key: streamKey, iv: streamIV)
        var records = Data()
        let next = try macSends.appendFramedRecords(of: update.prefix(9), firstPacketID: 0, to: &records)
        _ = try macSends.appendFramedRecords(of: update.dropFirst(9), firstPacketID: next, to: &records)
        return records
    }

    /// The burst opens with SetPixelFormat (20 bytes), then SetEncodings.
    private static func advertisedEncodings(inBurst data: Data) -> [Int32] {
        let bytes = [UInt8](data)
        let start = bytes.first == 0 ? 20 : 0
        guard bytes.count >= start + 4, bytes[start] == 2 else { return [] }
        let count = Int(bytes[start + 2]) << 8 | Int(bytes[start + 3])
        guard bytes.count >= start + 4 + count * 4 else { return [] }
        return (0..<count).map { index in
            let at = start + 4 + index * 4
            return Int32(bitPattern: UInt32(bytes[at]) << 24 | UInt32(bytes[at + 1]) << 16
                | UInt32(bytes[at + 2]) << 8 | UInt32(bytes[at + 3]))
        }
    }
}

/// Somebody between the viewer and a Mac, who knows the Mac's public key, sees
/// all that the viewer sends and writes what it reads, but has no session key.
final class StreamEncryptionAttackTests: XCTestCase {
    private typealias Script = StandardStreamEncryptionTests

    private static let pixelUpdate = EncryptedMac.update(
        EncryptedMac.rect(encoding: 0, width: 2, height: 1, payload: EncryptedMac.pixels))
    private static let replay = "the server sent an encryption key that somebody else can know"

    // MARK: - Keys that are not the Mac's

    /// A long user name fills the first block of the login, which is then known.
    func testReplayedLoginBlockIsNoStreamKey() async throws {
        for place in ["key", "iv"] {
            let wire = await Wire(username: "a-long-user-name") { key, login in
                let known = login.prefix(16)
                let other = Script.ecbEncrypt(EncryptedMac.streamKey, key: key)
                return Self.wrappedKeyUpdate(place == "key" ? known + other : other + known)
            }
            await wire.assertConnectRefused(Self.replay)
            let encryption = await wire.session.handshakeInfo.contentEncryption
            XCTAssertEqual(encryption, VNCContentEncryption.none)
        }
    }

    func testEqualKeyAndIVAreNoStreamKey() async throws {
        let wire = await Wire { _, _ in Self.wrappedKeyUpdate(Data(repeating: 0x5a, count: 32)) }
        await wire.assertConnectRefused(Self.replay)
    }

    /// The media path unwraps the same payload. High Performance sends 0x10
    /// input under the session key until its offer comes.
    func testReplayedInputBlockIsNoMediaStreamKey() async throws {
        for place in ["pointer", "key", "login", "equal"] {
            let wire = await Wire(
                commands: [AppleEncryptedInput.messageType], username: "a-long-user-name",
                encodings: [.appleH264, .mediaStreamOffer, .raw])
            try await wire.connect()
            let before = await wire.connection.sentBytes().count
            if place == "pointer" {
                try await wire.session.sendPointerEvent(buttonMask: 0, x: 10, y: 20)
            } else {
                try await wire.session.sendKeyEvent(downFlag: true, key: 0x61)
            }
            let input = Data(await wire.connection.sentBytes().dropFirst(before))
            XCTAssertEqual(input.prefix(2), Data([AppleEncryptedInput.messageType, 0]))
            XCTAssertEqual(input.count, 18)
            let block = place == "login"
                ? Data(try XCTUnwrap(wire.login.withLock { $0 }).prefix(16)) : Data(input.dropFirst(2))
            let other = place == "equal" ? block : Data(repeating: 0x5a, count: 16)
            await wire.connection.enqueueServerBytes(Self.wrappedKeyUpdate(block + other))
            try await wire.waitFor("refused: " + Self.replay)
            try await wire.waitFor("disconnected")
            let encryption = await wire.session.handshakeInfo.contentEncryption
            XCTAssertEqual(encryption, VNCContentEncryption.none)
        }
    }

    func testFirstKeyAfterTheNegotiationIsRefused() async throws {
        // The session goes on in plaintext when no key comes.
        let wire = await Wire { _, _ in Self.pixelUpdate }
        try await wire.connect()
        let key = try XCTUnwrap(wire.sessionKey)
        await wire.connection.enqueueServerBytes(EncryptedMac.update(EncryptedMac.rect(
            encoding: 1103, payload: Script.keyUpdate(
                key: EncryptedMac.streamKey, iv: EncryptedMac.streamIV, sessionKey: key))))
        try await wire.waitFor("refused: the server sent an encryption key that was not asked for")
        let sent = await wire.connection.sentBytes()
        XCTAssertNil(sent.range(of: Script.decryptReceived))
    }

    /// The Mac renews the key when a virtual display is released.
    func testLaterKeyInsideTheEncryptedStreamIsTaken() async throws {
        let newKey = Data(repeating: 7, count: 16)
        let newIV = Data(repeating: 9, count: 16)
        let wire = await Wire { key, _ in
            let first = EncryptedMac.update(EncryptedMac.rect(encoding: 1103, payload: Script.keyUpdate(
                key: EncryptedMac.streamKey, iv: EncryptedMac.streamIV, sessionKey: key)))
            let second = EncryptedMac.update(EncryptedMac.rect(encoding: 1103, payload: Script.keyUpdate(
                key: newKey, iv: newIV, sessionKey: key)))
            return first + Self.records(second, key: EncryptedMac.streamKey, iv: EncryptedMac.streamIV)
                + Self.records(Self.pixelUpdate, key: newKey, iv: newIV)
        }
        try await wire.connect()
        try await wire.waitFor("update raw")
        await wire.session.disconnect()
    }

    // MARK: - Media that was not asked for

    func testStandardSessionRefusesAMediaOffer() async throws {
        let refusal = "refused: the server started a media stream that was not asked for"
        for encoding: Int32 in [1103, 1010] {
            // As if SetEncryption was removed from the capabilities.
            let wire = await Wire(commands: [AppleEncryptedInput.messageType])
            try await wire.connect()
            let key = try XCTUnwrap(wire.sessionKey)
            let offer = encoding == 1103
                ? Script.keyUpdate(key: EncryptedMac.streamKey, iv: EncryptedMac.streamIV, sessionKey: key)
                : Self.mediaMessageOne
            await wire.connection.enqueueServerBytes(EncryptedMac.update(
                EncryptedMac.rect(encoding: encoding, payload: offer)))
            try await wire.waitFor(refusal)
            XCTAssertFalse(wire.events.withLock { $0 }.contains("media"))
        }
    }

    /// Beside the genuine key, in the last update that is still plaintext.
    func testMediaBesideTheKeyIsRefused() async throws {
        let wire = await Wire { key, _ in
            EncryptedMac.update(
                EncryptedMac.rect(encoding: 1103, payload: Script.keyUpdate(
                    key: EncryptedMac.streamKey, iv: EncryptedMac.streamIV, sessionKey: key)),
                EncryptedMac.rect(encoding: 1010, payload: Self.mediaMessageOne))
        }
        await wire.assertConnectRefused("the server started a media stream that was not asked for")
        XCTAssertFalse(wire.events.withLock { $0 }.contains("media"))
    }

    // MARK: - A server without the session key

    /// It can make up a wrapped key, but no record that passes the check. Both
    /// directions use one key and IV, so it could send the viewer's own back.
    func testTheViewersOwnRecordsAreRefused() async throws {
        let wire = await Wire { _, _ in
            Self.wrappedKeyUpdate(Data((0..<32).map { UInt8($0 + 1) }))
        }
        try await wire.connect()
        try await wire.session.sendPointerEvent(buttonMask: 0, x: 1, y: 1)
        let sent = await wire.connection.sentBytes()
        let start = try XCTUnwrap(sent.range(of: Script.decryptReceived)).upperBound
        XCTAssertGreaterThan(sent.count, start)
        await wire.connection.enqueueServerBytes(Data(sent[start...]))
        try await wire.waitFor("refused: the server sent this viewer's own encrypted data back")
    }

    func testHighPerformanceRefusesOwnFirstRecordOnCurrentAndPreviousChannels() async throws {
        for rekey in [false, true] {
            let wire = await Wire(commands: [], encodings: [.appleH264, .mediaStreamOffer, .raw])
            try await wire.connect()
            let sessionKey = try XCTUnwrap(wire.sessionKey)
            let first = EncryptedMac.rect(encoding: 1103, payload: Script.keyUpdate(
                key: EncryptedMac.streamKey, iv: EncryptedMac.streamIV, sessionKey: sessionKey))
            let second = EncryptedMac.rect(encoding: 1103, payload: Script.keyUpdate(
                key: Data(repeating: 7, count: 16), iv: Data(repeating: 9, count: 16),
                sessionKey: sessionKey))

            // The answer is plaintext. Loop back the first encrypted write
            // after it. Two offers in the same update move that channel to
            // the previous slot before the media reader gets the record.
            let answer = AppleMediaStreamAnswer(streamID: 1, accepted: true).wireBytes()
            let writes = OSAllocatedUnfairLock(initialState: 0)
            await wire.connection.setOnSend { data in
                writes.withLock { count in
                    if count == 0 && data != answer { return nil }
                    count += 1
                    return count == 2 ? data : nil
                }
            }
            await wire.connection.enqueueServerBytes(
                rekey ? EncryptedMac.update(first, second) : EncryptedMac.update(first))
            try await wire.waitFor("refused: the server sent this viewer's own encrypted data back")
            try await wire.waitFor("disconnected")
        }
    }

    // MARK: - Reconnect

    @MainActor
    func testMediaRecoveryDeclinedWhileRefusedTransportIsClosing() async throws {
        try await assertMediaRecoveryDeclined(bandwidth: .full)
        try await assertMediaRecoveryDeclined(bandwidth: .constrained)
    }

    @MainActor
    private func assertMediaRecoveryDeclined(bandwidth: AppleMediaBandwidthProfile) async throws {
        let connection = await Wire(commands: []).connection
        let refusal = VNCProtocolError.encryptionRefused("test refusal")
        let dials = OSAllocatedUnfairLock(initialState: 0)
        var configuration = VNCConfiguration(
            videoQualityMode: .adaptive,
            reconnectionPolicy: VNCReconnectionPolicy(maximumAttempts: 1, initialDelay: 0))
        configuration.highPerformanceBandwidth = bandwidth
        configuration.datagramProvider = { _, _, _ in throw VNCProtocolError.connectionClosed }
        configuration.transportProvider = { _, _ in
            guard dials.withLock({ $0 += 1; return $0 }) == 1 else {
                throw VNCProtocolError.ioError("unexpected redial")
            }
            return connection
        }
        let session = VNCSession(configuration: configuration)
        defer { session.disconnect() }
        try await session.connect(credentials: VNCCredentials(
            host: "mac.test", port: 5900, password: "p", username: "u"))
        for _ in 0..<1000 where !session.connectionState.isConnected {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(session.connectionState.isConnected)
        XCTAssertEqual(session.configuration.videoQualityMode, .adaptive)

        // Hold close() until the event consumer sees the refusal. The read
        // task is cancelled during teardown, so wait in an independent task.
        await connection.setOnClose { [weak session] in
            await Task { @MainActor in
                guard let session else { return XCTFail("lost session") }
                for _ in 0..<1000 where session.lastError != refusal {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                XCTAssertEqual(session.lastError, refusal)
                XCTAssertFalse(session.connectionState.isConnected)
                session.forceMediaBootstrapReconnect(reason: "watchdog during close")
                XCTAssertFalse(session.stepDownHighPerformance(reason: "media unavailable"))
            }.value
        }
        await connection.finishServerStream(throwing: refusal)
        for _ in 0..<1000 {
            if case .failed = session.connectionState { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(dials.withLock { $0 }, 1)
        XCTAssertEqual(session.configuration.highPerformanceBandwidth, bandwidth)
        XCTAssertEqual(session.configuration.videoQualityMode, .adaptive)
        XCTAssertNil(session.highPerformanceFallbackReason)
        XCTAssertEqual(session.connectionState, .failed(refusal.localizedDescription))
    }

    @MainActor
    func testRefusalSurvivesPendingWriteFailingDuringClose() async throws {
        try await assertEstablishedSessionRefusal(
            policy: VNCReconnectionPolicy(maximumAttempts: 1, initialDelay: 0),
            pendingWrite: true)
    }

    @MainActor
    func testRefusalIsReportedWithRecoveryDisabledOrNoAttempts() async throws {
        try await assertEstablishedSessionRefusal(policy: VNCReconnectionPolicy(isEnabled: false))
        try await assertEstablishedSessionRefusal(policy: VNCReconnectionPolicy(maximumAttempts: 0))
    }

    @MainActor
    private func assertEstablishedSessionRefusal(
        policy: VNCReconnectionPolicy, pendingWrite: Bool = false, line: UInt = #line
    ) async throws {
        let wire = await Wire { key, _ in try! Self.keyThenPixels(key) }
        let connection = wire.connection
        let refusal = VNCProtocolError.encryptionRefused("test refusal")
        let dials = OSAllocatedUnfairLock(initialState: 0)
        var configuration = VNCConfiguration(
            enableHighPerformanceMode: false, videoQualityMode: .standard,
            reconnectionPolicy: policy)
        configuration.transportProvider = { _, _ in
            guard dials.withLock({ $0 += 1; return $0 }) == 1 else {
                throw VNCProtocolError.ioError("unexpected redial")
            }
            return connection
        }
        let session = VNCSession(configuration: configuration)
        defer { session.disconnect() }
        try await session.connect(credentials: VNCCredentials(
            host: "mac.test", port: 5900, password: "p", username: "u"))
        for _ in 0..<1000 where !session.connectionState.isConnected {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(session.connectionState.isConnected, line: line)
        if pendingWrite {
            // Let the read loop finish its initial update requests before
            // holding writes, or it could block on a send instead of reading.
            for _ in 0..<1000 {
                if await connection.hasPendingRead { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            guard await connection.hasPendingRead else {
                return XCTFail("read loop never reached the next read", line: line)
            }
            // Complete the failed write between the read error and .disconnected.
            // Waiting for the input pump makes the ordering deterministic.
            await connection.setOnClose { [weak connection, weak session] in
                await connection?.releaseSends()
                await session?.flushPendingInput()
            }
            await connection.holdSends()
            session.sendKeyEvent(downFlag: true, key: 0x61)
            for _ in 0..<1000 {
                if await connection.heldSendCount > 0 { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let held = await connection.heldSendCount
            XCTAssertEqual(held, 1, line: line)
        }
        await connection.finishServerStream(throwing: refusal)
        for _ in 0..<1000 {
            if case .failed = session.connectionState { break }
            if session.connectionState == .disconnected { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(dials.withLock { $0 }, 1, line: line)
        XCTAssertEqual(session.lastError, refusal, line: line)
        XCTAssertEqual(session.getDiagnostics().lastError, refusal, line: line)
        XCTAssertEqual(session.connectionState, .failed(refusal.localizedDescription), line: line)
    }

    @MainActor
    func testARefusalIsNotDialedAgain() async throws {
        let good = await Wire { key, _ in try! Self.keyThenPixels(key) }
        let forged = await Wire { _, _ in Self.wrappedKeyUpdate(Data(repeating: 0x5a, count: 32)) }
        let dials = OSAllocatedUnfairLock(initialState: 0)
        var configuration = VNCConfiguration(
            enableHighPerformanceMode: false, videoQualityMode: .standard,
            reconnectionPolicy: VNCReconnectionPolicy(maximumAttempts: 3, initialDelay: 0.01))
        configuration.transportProvider = { _, _ in
            dials.withLock { $0 += 1; return $0 } == 1 ? good.connection : forged.connection
        }
        let session = VNCSession(configuration: configuration)
        try await session.connect(credentials: VNCCredentials(
            host: "mac.test", port: 5900, password: "p", username: "u"))
        // connect() returns before the session has read the event for it.
        for _ in 0..<1000 where !session.connectionState.isConnected {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(session.connectionState.isConnected)

        await good.connection.finishServerStream()
        for _ in 0..<1000 {
            if case .failed = session.connectionState { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let refusal = VNCProtocolError.encryptionRefused(Self.replay)
        XCTAssertEqual(session.connectionState, .failed(refusal.localizedDescription))
        XCTAssertEqual(session.lastError, refusal)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(dials.withLock { $0 }, 2)
        session.disconnect()
    }

    // MARK: - Recorded blocks

    func testSentBlocksAreBoundedAndNoneIsForgotten() {
        func block(_ number: Int) -> Data {
            withUnsafeBytes(of: UInt64(number).bigEndian) { Data(count: 8) + Data($0) }
        }
        var sent = AppleSentKeyBlocks()
        for number in 0..<AppleSentKeyBlocks.limit { sent.record(block(number)) }
        sent.record(block(0))
        XCTAssertFalse(sent.isFull)
        XCTAssertTrue(sent.mayContain(block(0)))
        XCTAssertFalse(sent.mayContain(block(AppleSentKeyBlocks.limit)))
        sent.record(block(AppleSentKeyBlocks.limit))
        XCTAssertTrue(sent.isFull)
        XCTAssertTrue(sent.mayContain(block(0)))
        XCTAssertTrue(sent.mayContain(Data(repeating: 0xff, count: 16)), "every key is refused from here on")
    }

    /// Type 33 sends the RSA-wrapped session key and 128 bytes under it.
    func testMacAuthenticationReportsItsCredentialBlocks() async throws {
        let privateKey = try XCTUnwrap(SecKeyCreateRandomKey([
            kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048,
        ] as CFDictionary, nil))
        let der = try XCTUnwrap(SecKeyCopyExternalRepresentation(
            try XCTUnwrap(SecKeyCopyPublicKey(privateKey)), nil)) as Data
        func length(_ count: Int) -> Data { Data([0, 0, UInt8(count >> 8), UInt8(count & 0xff)]) }
        let body = Data([0, 1]) + length(der.count) + der + Data([0])
        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(length(body.count) + body + Data(count: 4))
        let result = try await MacAuthenticator(username: "u", password: "p").authenticate(connection: connection)
        let sent = await connection.sentBytes()
        XCTAssertEqual(result.sentKeyBlocks.count, 128)
        XCTAssertNotNil(sent.range(of: result.sentKeyBlocks))
    }

    // MARK: - Helpers

    private static let mediaMessageOne: Data = {
        var message = Data(count: 38)
        message[1] = 36 // length
        message[3] = 1 // version
        message[5] = 1 // message 1
        return message
    }()

    private static func wrappedKeyUpdate(_ wrapped: Data) -> Data {
        EncryptedMac.update(EncryptedMac.rect(encoding: 1103, payload: Data([0, 0, 0, 1]) + wrapped))
    }

    private static func keyThenPixels(_ sessionKey: Data) throws -> Data {
        try EncryptedMac.update(EncryptedMac.rect(encoding: 1103, payload: Script.keyUpdate(
            key: EncryptedMac.streamKey, iv: EncryptedMac.streamIV, sessionKey: sessionKey)))
            + EncryptedMac.encrypted(pixelUpdate)
    }

    private static func records(_ message: Data, key: Data, iv: Data) -> Data {
        var records = Data()
        _ = try! AppleComCryptionChannel(key: key, iv: iv)
            .appendFramedRecords(of: message, firstPacketID: 0, to: &records)
        return records
    }

    /// A type 30 login, then `reply` once the viewer asks for encryption.
    private struct Wire: Sendable {
        let session: TransportSession
        let connection = ScriptedRFBConnection()
        /// The viewer's login message.
        let login = OSAllocatedUnfairLock<Data?>(initialState: nil)
        let events = OSAllocatedUnfairLock(initialState: [String]())

        var sessionKey: Data? {
            login.withLock { $0 }.flatMap { Script.dhPeer.sessionKey(fromResponse: $0) }
        }

        init(
            commands: [UInt8] = [0x12], username: String = "u",
            encodings: [Encoding] = [.raw],
            reply: (@Sendable (_ sessionKey: Data, _ login: Data) -> Data)? = nil
        ) async {
            let login = login
            let answered = OSAllocatedUnfairLock(initialState: false)
            await connection.enqueueServerBytes(Script.appleHandshake(dhAuth: true, serverCommands: commands))
            await connection.setOnSend { data in
                guard let sent = login.withLock({ $0 }) else {
                    if Script.dhPeer.sessionKey(fromResponse: data) != nil { login.withLock { $0 = data } }
                    return nil
                }
                guard let reply, data.range(of: Script.setEncryption) != nil,
                      answered.withLock({ done in defer { done = true }; return !done }) else { return nil }
                return reply(Script.dhPeer.sessionKey(fromResponse: sent)!, sent)
            }
            session = TransportSession(
                host: "mac.test", port: 5900, password: "p", username: username,
                preferredEncodings: encodings, connection: connection,
                // These control-channel tests never need a real UDP socket.
                datagramProvider: { _, _, _ in throw VNCProtocolError.connectionClosed })
        }

        func connect() async throws {
            let session = session, events = events
            Task {
                for await event in session.events {
                    let name: String? = switch event {
                    case .serverInit: "serverInit"
                    case .stateChanged(.operational): "operational"
                    case .mediaStreamOffer, .appleMediaUDPStarted, .appleMediaUnavailable: "media"
                    case .error(.encryptionRefused(let detail)): "refused: " + detail
                    case .disconnected: "disconnected"
                    case .bell: "bell"
                    case .clipboardContent, .appleClipboardReply: "clipboard"
                    case .framebufferUpdate(let rects):
                        "update " + rects.map { $0.0.encoding == .raw ? "raw" : "\($0.0.encoding.rawValue)" }
                            .joined(separator: " ")
                    default: nil
                    }
                    if let name { events.withLock { $0.append(name) } }
                    if case .framebufferUpdate = event { try? await session.finishFramebufferUpdate() }
                }
            }
            try await session.connect()
        }

        func assertConnectRefused(_ detail: String, line: UInt = #line) async {
            do {
                // Bounded: a missing refusal fails the test instead of hanging.
                let limit = Task { [connection] in
                    try await Task.sleep(for: .seconds(3))
                    await connection.finishServerStream()
                }
                defer { limit.cancel() }
                try await connect()
                XCTFail("connect() succeeded", line: line)
                await session.disconnect()
            } catch {
                XCTAssertEqual(error as? VNCProtocolError, .encryptionRefused(detail), line: line)
            }
        }

        func waitFor(_ event: String, line: UInt = #line) async throws {
            for _ in 0..<600 {
                if events.withLock({ $0.contains(event) }) { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTFail("events \(events.withLock { $0 }) never showed \(event)", line: line)
        }
    }
}
