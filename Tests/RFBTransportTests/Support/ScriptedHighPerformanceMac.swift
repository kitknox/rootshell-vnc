import CommonCrypto
import Darwin
import Foundation
import RFBProtocol
import XCTest
@testable import RFBTransport

/// A Mac that speaks High Performance screen sharing, for offline tests: the
/// password-only login, the AVC media negotiation and SRTP video packets.
/// The control stream is a ``ScriptedRFBConnection`` and each media port is one
/// end of a socket pair, so nothing touches the network.
///
/// The message layouts come from unified logs of Apple's viewer and server
/// (macOS 27). Keys and packets are made up by the test.
final class ScriptedHighPerformanceMac: @unchecked Sendable {
    /// The client's answer to media message 1 (client command 0x1c).
    struct MediaConfiguration {
        var receiverFlags: UInt32
        var hasAudioOffer: Bool
        /// None in a configuration that stops the stream.
        var videoOffers: [Data]
        /// Server-to-viewer SRTP key of each video stream.
        var videoKeys: [Data]

        /// Field 9 of the screen settings: 1 without HDR, 9 with HDR.
        func hdrModeBitmap(ofStream index: Int) throws -> UInt64? {
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(
                from: videoOffers[index], options: [], format: nil) as? [String: Any])
            let blob = try XCTUnwrap(plist["avcMediaStreamNegotiatorMediaBlob"] as? Data)
            // Foundation wants raw DEFLATE: drop the zlib header and checksum.
            let root = try (Data(blob.dropFirst(2).dropLast(4)) as NSData)
                .decompressed(using: .zlib) as Data
            let screen = try XCTUnwrap(Self.field(5, in: root)?.bytes)
            return Self.field(9, in: screen)?.varint
        }

        private static func field(
            _ wanted: UInt64, in data: Data
        ) -> (varint: UInt64?, bytes: Data?)? {
            var rest = [UInt8](data)[...]
            func varint() -> UInt64? {
                var value: UInt64 = 0
                var shift: UInt64 = 0
                while shift < 64, let byte = rest.popFirst() {
                    value |= UInt64(byte & 0x7f) << shift
                    if byte & 0x80 == 0 { return value }
                    shift += 7
                }
                return nil
            }
            while let key = varint(), let value = varint() {
                switch key & 7 {
                case 0:
                    if key >> 3 == wanted { return (value, nil) }
                case 2:
                    guard value <= UInt64(rest.count) else { return nil }
                    if key >> 3 == wanted { return (nil, Data(rest.prefix(Int(value)))) }
                    rest = rest.dropFirst(Int(value))
                default:
                    return nil
                }
            }
            return nil
        }
    }

    static let encodings: [Encoding] = [.appleH264, .mediaStreamOffer, .serverDisplayInfo, .raw]
    static let audioPort: UInt16 = 5900
    static let videoPort: UInt16 = 5901
    static let video2Port: UInt16 = 5902

    let connection = ScriptedRFBConnection()
    let session: TransportSession
    private let sockets: MediaSockets
    private var nextSSRC: UInt32 = 0x1000

    init(
        displayCount: Int = 1,
        requestsVirtualDisplays: Bool = true,
        bandwidth: AppleMediaBandwidthProfile = .full,
        securityTypes: [SecurityType] = [.macAuthentication, .vncAuthentication],
        serverCommands: [UInt8] = [AppleServerCapabilities.displayConfigurationCommand]
    ) async {
        let sockets = MediaSockets()
        self.sockets = sockets
        session = TransportSession(
            host: "scripted-mac.test",
            port: 5900,
            password: "password",
            preferredEncodings: Self.encodings,
            displayCount: displayCount,
            requestsVirtualDisplays: requestsVirtualDisplays,
            appleMediaBandwidthProfile: bandwidth,
            connection: connection,
            datagramProvider: { _, remotePort, _ in try sockets.open(port: remotePort) })
        await connection.enqueueServerBytes(Self.login(
            securityTypes: securityTypes, serverCommands: serverCommands))
    }

    deinit { sockets.closeAll() }

    /// For a ``VNCSession``, which makes its own transport.
    func openMediaSocket(port: UInt16) throws -> Int32 {
        try sockets.open(port: port)
    }

    // MARK: - Server side

    /// Media message 1: the ports and stream flags. The session answers with
    /// its media configuration, which this returns.
    func sendMediaMessageOne(hdr: Bool = false, displays: Int = 1) async throws -> MediaConfiguration {
        let count = await mediaConfigurations().count
        await offerMedia(hdr: hdr, displays: displays)
        let found = await mediaConfigurations(count: count + 1)
        return try XCTUnwrap(
            found.count > count ? found[count] : nil, "No media configuration from the session")
    }

    /// Media message 1 without waiting for an answer.
    func offerMedia(hdr: Bool = false, displays: Int = 1) async {
        var body = Data(repeating: 0, count: 36)
        body[1] = 1 // message 1
        body[3] = 1 // version
        Self.store(Self.audioPort, in: &body, at: 8)
        body[13] = 1 // audio flags
        Self.store(Self.videoPort, in: &body, at: 14)
        body[19] = hdr ? 0x03 : 0x01 // video flags, 0x02 = HDR
        if displays > 1 {
            Self.store(Self.video2Port, in: &body, at: 20)
            body[25] = hdr ? 0x03 : 0x01
        }
        await connection.enqueueServerBytes(Self.avcUpdate(body))
    }

    /// The stream offer that a Mac sends right after its first message 1.
    func offerStream() async {
        var offer = Data(repeating: 0, count: AppleMediaStreamOffer.wirePayloadSize)
        offer[1] = 1 // version
        offer[3] = 1 // message 1
        Self.store(Self.audioPort, in: &offer, at: 8)
        offer[13] = 1 // audio flags
        Self.store(Self.videoPort, in: &offer, at: 14)
        offer[19] = 0x01 // video flags
        var update = Data([0, 0, 0, 1])
        update.append(Data(repeating: 0, count: 8)) // empty rectangle
        update.append(contentsOf: [0x00, 0x00, 0x04, 0x4f])
        update.append(offer)
        await connection.enqueueServerBytes(update)
    }

    /// Media message 2: the server accepts the offers.
    func sendMediaMessageTwo(displays: Int = 1) async throws {
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["accepted": true], format: .binary, options: 0)
        var body = Data(repeating: 0, count: 18)
        body[1] = 2 // message 2
        body[3] = 2 // version
        for stream in 0...displays {
            Self.store(UInt16(plist.count), in: &body, at: 8 + 2 * stream)
            body.append(plist)
        }
        await connection.enqueueServerBytes(Self.avcUpdate(body))
    }

    /// The Mac's answer to a configuration without video, or to one it refuses.
    func sendMediaError(code: UInt8 = 2) async {
        await connection.enqueueServerBytes(Self.avcUpdate(
            Data([0, 3, 0, 1, 0, 0, 0, 0, 0, 0, 0, code, 0, 0, 0, 0])))
    }

    /// One encrypted video packet on every stream, from new sources. This is
    /// what tells the session that a media generation is live.
    func sendVideo(_ configuration: MediaConfiguration) throws {
        for (index, key) in configuration.videoKeys.enumerated() {
            nextSSRC += 1
            let port = index == 0 ? Self.videoPort : Self.video2Port
            try sockets.send(
                Self.protectedVideoPacket(ssrc: nextSSRC, key: key), port: port)
        }
    }

    /// A picture that really decodes, on the first video stream: 128 x 128 gray
    /// pixels, encoded by VideoToolbox.
    func sendPicture(_ configuration: MediaConfiguration) throws {
        let units = try [
            "QAEMAf//AWAAAAMAsAAAAwAAAwA8FwJA",
            "QgEBAWAAAAMAsAAAAwAAAwA8oBQgIHCPiBe5FkUv/Ln8T+iA",
            "RAHAYLBopsg=",
            "KAGvkf1g+4ZU2KRy/rCk6VM85tKAmbMMpAasjOIAABPQ",
        ].map { try XCTUnwrap(Data(base64Encoded: $0)) }
        nextSSRC += 1
        for (index, unit) in units.enumerated() {
            try sockets.send(
                Self.protectedVideoPacket(
                    ssrc: nextSSRC, key: configuration.videoKeys[0],
                    sequence: UInt16(index + 1), isLast: index == units.count - 1,
                    payload: [UInt8](unit)),
                port: Self.videoPort)
        }
    }

    /// A whole media generation: message 1, the client's offers, message 2, video.
    @discardableResult
    func runMediaGeneration(hdr: Bool = false, displays: Int = 1) async throws -> MediaConfiguration {
        let configuration = try await sendMediaMessageOne(hdr: hdr, displays: displays)
        try await sendMediaMessageTwo(displays: displays)
        try sendVideo(configuration)
        return configuration
    }

    func announce(_ displays: [AppleDisplayInfo]) async throws {
        _ = try await session.ingestAppleMediaServerControlPayload(
            appleMediaDisplayInfo2ControlTestPayload(displays: displays))
    }

    // MARK: - What the client sent

    /// Drain each video socket and report which displays received a FIR.
    func takeKeyframeRequests() -> [Int] {
        [Self.videoPort, Self.video2Port].enumerated().compactMap { index, port in
            sockets.takeFIR(port: port) ? index : nil
        }
    }

    /// Drain the media sockets and report how many reports were waiting. The
    /// eight bytes that keep a NAT open do not count.
    func takeMediaReports() -> Int {
        [Self.audioPort, Self.videoPort].reduce(0) { $0 + sockets.takeReports(port: $1) }
    }

    /// Every display request (client command 29) so far, in order.
    func displayRequests() async -> [Data] {
        let sent = [UInt8](await connection.sentBytes())
        var found: [Data] = []
        var index = 0
        while index + 12 <= sent.count {
            let size = Int(sent[index + 2]) << 8 | Int(sent[index + 3])
            let end = index + 4 + size
            if sent[index] == 29, sent[index + 1] == 0, size >= 192,
               sent[index + 4] == 0, sent[index + 5] == 1, sent[index + 6] == 0,
               (1...2).contains(sent[index + 7]), end <= sent.count {
                found.append(Data(sent[index..<end]))
                index = end
            } else {
                index += 1
            }
        }
        return found
    }

    /// Waits until the session has sent `count` display requests.
    func displayRequests(count: Int) async -> [Data] {
        await wait {
            let requests = await self.displayRequests()
            return requests.count >= count ? requests : nil
        } ?? []
    }

    /// Waits until the last display change is done.
    func displayChangeSettles() async -> Bool {
        await wait { await self.session.isAppleRemoteDisplayResizeSettled ? true : nil } ?? false
    }

    private func wait<Value>(for check: () async throws -> Value?) async rethrows -> Value? {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while ContinuousClock.now < deadline {
            if let value = try await check() { return value }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return nil
    }

    /// Waits until the session has sent `count` media configurations.
    func mediaConfigurations(count: Int) async -> [MediaConfiguration] {
        await wait {
            let configurations = await self.mediaConfigurations()
            return configurations.count >= count ? configurations : nil
        } ?? []
    }

    /// Every media configuration (client command 28) so far, in order.
    func mediaConfigurations() async -> [MediaConfiguration] {
        let sent = [UInt8](await connection.sentBytes())
        func word(_ offset: Int) -> Int { Int(sent[offset]) << 8 | Int(sent[offset + 1]) }
        var found: [MediaConfiguration] = []
        var index = 0
        while index + 0x80 <= sent.count {
            let end = index + 4 + word(index + 2)
            guard sent[index] == 0x1c, sent[index + 1] == 0, word(index + 4) == 3,
                  end >= index + 0x80, end <= sent.count else {
                index += 1
                continue
            }
            let audioLength = word(index + 10)
            var offset = index + 0x80 + audioLength
            var configuration = MediaConfiguration(
                receiverFlags: UInt32(word(index + 6)) << 16 | UInt32(word(index + 8)),
                hasAudioOffer: audioLength > 0,
                videoOffers: [],
                videoKeys: [])
            for length in [word(index + 12), word(index + 14)] where length > 0 {
                // Viewer-to-server key, server-to-viewer key, offer.
                configuration.videoKeys.append(Data(sent[offset + 46..<offset + 92]))
                configuration.videoOffers.append(Data(sent[offset + 92..<offset + 92 + length]))
                offset += 92 + length
            }
            found.append(configuration)
            index = end
        }
        return found
    }

    // MARK: - Wire format

    private static func store(_ value: UInt16, in data: inout Data, at offset: Int) {
        data[offset] = UInt8(value >> 8)
        data[offset + 1] = UInt8(value & 0xff)
    }

    /// VNC password login, ServerInit with the command list, and the session
    /// question answered with "share the screen".
    private static func login(securityTypes: [SecurityType], serverCommands: [UInt8]) -> Data {
        var data = ProtocolVersion.apple.wireBytes()
        data.append(contentsOf: [UInt8(securityTypes.count)] + securityTypes.map(\.rawValue))
        data.append(Data(repeating: 0x5a, count: 16)) // challenge
        data.append(contentsOf: [0, 0, 0, 0]) // login accepted

        var field = Data([0, 0, 0, 0, 0, 0x54])
        var commands = Data(repeating: 0, count: 16)
        for command in serverCommands {
            commands[Int(command >> 3)] |= 0x80 >> (command & 7)
        }
        field.append(commands)
        field.append(Data("Scripted Mac".utf8))
        data.append(contentsOf: [0x0b, 0x40, 0x07, 0x08]) // 2880 x 1800
        data.append(PixelFormat.bgra8888.wireBytes())
        data.append(contentsOf: [0, 0, 0, UInt8(field.count)])
        data.append(field)

        data.append(contentsOf: [0x00, 0x4a, 0x00, 0x01, 0, 0, 0, 0x0f, 0, 0, 0, 0])
        data.append(Data(repeating: 0, count: 64))
        data.append(contentsOf: [0x00, 0x50, 0x00, 0x01, 0x00, 0x00])
        data.append(Data(repeating: 0, count: 76))
        return data
    }

    /// A framebuffer update with one encoding-1010 rectangle.
    private static func avcUpdate(_ body: Data) -> Data {
        var data = Data([0, 0, 0, 1])
        data.append(Data(repeating: 0, count: 8)) // empty rectangle
        data.append(contentsOf: [0x00, 0x00, 0x03, 0xf2])
        data.append(contentsOf: [UInt8(body.count >> 8), UInt8(body.count & 0xff)])
        data.append(body)
        return data
    }

    /// SRTP as in RFC 3711 with AES_256_CM_HMAC_SHA1_80, rollover counter 0.
    private static func protectedVideoPacket(
        ssrc: UInt32, key: Data, sequence: UInt16 = 1, isLast: Bool = true,
        payload: [UInt8] = [0x02, 0x01, 0xd0, 0x80]
    ) -> Data {
        let masterKey = [UInt8](key.prefix(32))
        let masterSalt = [UInt8](key.dropFirst(32).prefix(14))
        func derive(_ label: UInt8, _ length: Int) -> [UInt8] {
            var counter = masterSalt + [0, 0]
            counter[7] ^= label
            return aesCounter([UInt8](repeating: 0, count: length), key: masterKey, counter: counter)
        }
        var counter = derive(0x02, 14) + [0, 0]
        for (index, byte) in withUnsafeBytes(of: ssrc.bigEndian, Array.init).enumerated() {
            counter[4 + index] ^= byte
        }
        counter[12] ^= UInt8(sequence >> 8)
        counter[13] ^= UInt8(sequence & 0xff)

        var packet: [UInt8] = [
            0x80, (isLast ? 0x80 : 0) | 100, UInt8(sequence >> 8), UInt8(sequence & 0xff)]
        packet += [0, 0, 0, 1] // timestamp
        packet += withUnsafeBytes(of: ssrc.bigEndian, Array.init)
        packet += aesCounter(payload, key: derive(0x00, 32), counter: counter)

        let authenticationKey = derive(0x01, 20)
        let authenticated = packet + [0, 0, 0, 0] // rollover counter
        var tag = [UInt8](repeating: 0, count: 20)
        CCHmac(
            CCHmacAlgorithm(kCCHmacAlgSHA1), authenticationKey, authenticationKey.count,
            authenticated, authenticated.count, &tag)
        return Data(packet + tag.prefix(10))
    }

    private static func aesCounter(_ input: [UInt8], key: [UInt8], counter: [UInt8]) -> [UInt8] {
        var cryptor: CCCryptorRef?
        CCCryptorCreateWithMode(
            CCOperation(kCCEncrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
            CCPadding(ccNoPadding), counter, key, key.count,
            nil, 0, 0, CCModeOptions(kCCModeOptionCTR_BE), &cryptor)
        defer { CCCryptorRelease(cryptor) }
        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        CCCryptorUpdate(cryptor, input, input.count, &output, output.count, &moved)
        return output
    }
}

/// The Mac's ends of the media socket pairs, by port.
private final class MediaSockets: @unchecked Sendable {
    private let lock = NSLock()
    private var descriptors: [UInt16: Int32] = [:]

    /// Returns the session's end. The session closes it.
    func open(port: UInt16) throws -> Int32 {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else {
            throw POSIXError(.ENOTCONN)
        }
        lock.withLock { descriptors[port] = pair[1] }
        return pair[0]
    }

    func send(_ data: Data, port: UInt16) throws {
        let descriptor = try XCTUnwrap(
            lock.withLock { descriptors[port] }, "The session did not open port \(port)")
        let sent = [UInt8](data).withUnsafeBytes {
            Darwin.send(descriptor, $0.baseAddress, $0.count, 0)
        }
        XCTAssertEqual(sent, data.count, "port \(port)")
    }

    func takeFIR(port: UInt16) -> Bool {
        guard let descriptor = lock.withLock({ descriptors[port] }) else { return false }
        // SRTCP leaves the first eight bytes clear. Ignore periodic feedback.
        var header = [UInt8](repeating: 0, count: 8)
        var found = false
        while Darwin.recv(descriptor, &header, 8, MSG_DONTWAIT) > 0 {
            if header.starts(with: [0x84, 0xce, 0, 4]) { found = true }
        }
        return found
    }

    func takeReports(port: UInt16) -> Int {
        guard let descriptor = lock.withLock({ descriptors[port] }) else { return 0 }
        var buffer = [UInt8](repeating: 0, count: 2048)
        var count = 0
        while true {
            let received = Darwin.recv(descriptor, &buffer, buffer.count, MSG_DONTWAIT)
            guard received > 0 else { return count }
            if received > 8 { count += 1 }
        }
    }

    func closeAll() {
        lock.withLock {
            descriptors.values.forEach { _ = Darwin.close($0) }
            descriptors = [:]
        }
    }
}
