import XCTest
import CommonCrypto
import CryptoKit
import Foundation
@testable import RFBTransport

/// Regression tests for Apple's AVC media SRTP (cipher suite 5 =
/// AES_256_CM_HMAC_SHA1_80). These vectors were generated from deterministic
/// byte sequences and contain no captured keys, packets, or media.
final class AppleSRTPContextTests: XCTestCase {

    // Synthetic 32-byte AES-256 master key + 14-byte master salt: 0x00...0x2d.
    private let keyB64 = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8gISIjJCUmJygpKissLQ=="

    // Synthetic RTP packet with sequence 0x1234, SSRC 0x11223344, a four-byte
    // header extension, and a 48-byte plaintext payload containing 0x00...0x2f.
    private let packetB64 = "kGASNAECAwQRIjNEvt4AAaChoqP5uBi2sP75CY69L33Z/+U/WzaVmrZS0yJWMzsBZefJem06t3Hqh9pN49XoRfBwPuON97n+31NigxWW"
    private let expectedB64 = "kGASNAECAwQRIjNEvt4AAaChoqMAAQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyAhIiMkJSYnKCkqKywtLi8="

    func testUnprotectDecryptsSyntheticPayloadFromCipherSuite5() throws {
        let key = Data(base64Encoded: keyB64)!
        let packet = Data(base64Encoded: packetB64)!
        let expected = Data(base64Encoded: expectedB64)!

        XCTAssertEqual(key.count, 46, "cipher suite 5 media key is 32-byte AES-256 key + 14-byte salt")

        let context = try AppleSRTPContext(mediaKey: key)
        let unprotected = try context.unprotect(packet)

        XCTAssertEqual(unprotected, expected)
        XCTAssertEqual(Array(unprotected.dropFirst(20)), Array(0x00...0x2f))
    }

    func testRejectsShortKey() {
        XCTAssertThrowsError(try AppleSRTPContext(mediaKey: Data(count: 30)))
    }

    func testCachedCTRCryptorResetsForEveryPacket() throws {
        let key = Data(base64Encoded: keyB64)!
        let packet = Data(base64Encoded: packetB64)!
        let expected = Data(base64Encoded: expectedB64)!
        let context = try AppleSRTPContext(mediaKey: key)

        for _ in 0..<128 {
            XCTAssertEqual(try context.unprotect(packet), expected)
        }
    }

    func testAuthenticationRejectsModifiedTagWithCachedContext() throws {
        let key = Data(base64Encoded: keyB64)!
        let packet = Data(base64Encoded: packetB64)!
        let context = try AppleSRTPContext(mediaKey: key)
        _ = try context.unprotect(packet)

        var modified = packet
        modified[modified.index(before: modified.endIndex)] ^= 0x01
        XCTAssertThrowsError(try context.unprotect(modified))
    }

    // MARK: - Against a plain implementation

    /// The packet above was made before the plain implementation below was
    /// written, so this is a test of that implementation and not of the
    /// context.
    func testAPlainImplementationMakesTheStoredPacket() throws {
        let key = Data(base64Encoded: keyB64)!
        let opened = Data(base64Encoded: expectedB64)!

        let made = PlainSRTP(mediaKey: key).protect(
            header: Data(opened.prefix(20)),
            payload: Data(opened.dropFirst(20)),
            rolloverCount: 0)

        XCTAssertEqual(made, Data(base64Encoded: packetB64)!)
    }

    func testPacketsOfEveryLengthAreOpened() throws {
        let key = Data(base64Encoded: keyB64)!
        let plain = PlainSRTP(mediaKey: key)
        let context = try AppleSRTPContext(mediaKey: key)

        var sequence: UInt16 = 100
        for length in Array(0...70) + [127, 128, 129, 1_187, 1_400, 9_000] {
            let header = Self.header(sequence: sequence, source: 0x0a0b0c0d)
            let payload = Self.payload(count: length, seed: UInt8(truncatingIfNeeded: length))
            let packet = plain.protect(header: header, payload: payload, rolloverCount: 0)

            XCTAssertEqual(
                try context.unprotect(packet), header + payload,
                "A payload of \(length) bytes")
            sequence += 1
        }
    }

    func testAPacketWithContributingSourcesAndAnExtensionIsOpened() throws {
        let key = Data(base64Encoded: keyB64)!
        let context = try AppleSRTPContext(mediaKey: key)
        // Two contributing sources, and an extension of three words.
        var header = Self.header(sequence: 7, source: 0x01020304)
        header[0] = 0x80 | 0x10 | 0x02
        header.append(contentsOf: [1, 1, 1, 1, 2, 2, 2, 2])
        header.append(contentsOf: [0xbe, 0xde, 0x00, 0x03])
        header.append(contentsOf: [UInt8](repeating: 0x55, count: 12))
        let payload = Self.payload(count: 300, seed: 9)

        let packet = PlainSRTP(mediaKey: key).protect(
            header: header, payload: payload, rolloverCount: 0)

        XCTAssertEqual(try context.unprotect(packet), header + payload)
    }

    /// The sequence number is sixteen bits and starts again a few times a
    /// minute. How often it has is part of what a packet is checked and
    /// deciphered with, and is not in the packet.
    func testPacketsAreOpenedAfterTheSequenceNumbersStartAgain() throws {
        let key = Data(base64Encoded: keyB64)!
        let plain = PlainSRTP(mediaKey: key)
        let context = try AppleSRTPContext(mediaKey: key)

        func assertOpened(
            _ sequence: UInt16, afterStartingAgain times: UInt32, line: UInt = #line
        ) throws {
            let header = Self.header(sequence: sequence, source: 0x99887766)
            let payload = Self.payload(count: 200, seed: UInt8(truncatingIfNeeded: sequence))
            let packet = plain.protect(header: header, payload: payload, rolloverCount: times)
            XCTAssertEqual(
                try context.unprotect(packet), header + payload,
                "Sequence number \(sequence)", line: line)
        }

        try assertOpened(0xfffd, afterStartingAgain: 0)
        try assertOpened(0xffff, afterStartingAgain: 0)
        try assertOpened(0x0000, afterStartingAgain: 1)
        try assertOpened(0x0002, afterStartingAgain: 1)
        // One from before it started again, arriving late.
        try assertOpened(0xfffe, afterStartingAgain: 0)
        try assertOpened(0x0003, afterStartingAgain: 1)
    }

    func testEachSourceIsCountedOnItsOwn() throws {
        let key = Data(base64Encoded: keyB64)!
        let plain = PlainSRTP(mediaKey: key)
        let context = try AppleSRTPContext(mediaKey: key)

        // The first source has started again, the second has not.
        let packets: [(sequence: UInt16, source: UInt32, times: UInt32)] = [
            (0xffff, 1, 0), (0x8000, 2, 0), (0x0000, 1, 1), (0x8001, 2, 0), (0x0001, 1, 1),
        ]
        for (sequence, source, times) in packets {
            let header = Self.header(sequence: sequence, source: source)
            let payload = Self.payload(count: 64, seed: UInt8(truncatingIfNeeded: sequence))
            let packet = plain.protect(header: header, payload: payload, rolloverCount: times)
            XCTAssertEqual(
                try context.unprotect(packet), header + payload,
                "Sequence number \(sequence) of source \(source)")
        }
    }

    /// A packet is usually handed over as a part of what was read from the
    /// network, which does not start where its buffer does.
    func testAPacketInsideALargerBufferIsOpened() throws {
        let key = Data(base64Encoded: keyB64)!
        let packet = Data(base64Encoded: packetB64)!
        let context = try AppleSRTPContext(mediaKey: key)

        let buffer = Data([0xaa, 0xbb, 0xcc]) + packet + Data([0xdd, 0xee])
        let part = buffer[3..<(3 + packet.count)]

        XCTAssertEqual(try context.unprotect(part), Data(base64Encoded: expectedB64)!)
    }

    func testAPacketWithAnyByteChangedIsRefused() throws {
        let key = Data(base64Encoded: keyB64)!
        let packet = Data(base64Encoded: packetB64)!
        let context = try AppleSRTPContext(mediaKey: key)

        for index in packet.indices {
            var changed = packet
            changed[index] ^= 0x04
            XCTAssertThrowsError(
                try context.unprotect(changed), "Byte \(index) was changed")
        }
        // And none of those was counted as a packet that had arrived.
        XCTAssertEqual(try context.unprotect(packet), Data(base64Encoded: expectedB64)!)
    }

    func testAPacketTooShortToHoldItsHeaderIsRefused() throws {
        let key = Data(base64Encoded: keyB64)!
        let context = try AppleSRTPContext(mediaKey: key)
        // A header that says an extension follows, and a packet that ends
        // before one could.
        var header = Self.header(sequence: 1, source: 5)
        header[0] = 0x80 | 0x10

        let packet = PlainSRTP(mediaKey: key).protect(
            header: header, payload: Data(), rolloverCount: 0)

        XCTAssertThrowsError(try context.unprotect(packet))
        XCTAssertThrowsError(try context.unprotect(Data(packet.prefix(21))))
    }

    private static func header(sequence: UInt16, source: UInt32) -> Data {
        Data([
            0x80, 100,
            UInt8(sequence >> 8), UInt8(sequence & 0xff),
            0, 1, 2, 3,
            UInt8(truncatingIfNeeded: source >> 24), UInt8(truncatingIfNeeded: source >> 16),
            UInt8(truncatingIfNeeded: source >> 8), UInt8(truncatingIfNeeded: source),
        ])
    }

    private static func payload(count: Int, seed: UInt8) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 7) &+ seed })
    }
}

/// The cipher suite as RFC 3711 writes it down: a block of the key stream at
/// a time, and nothing kept from one packet to the next. It makes the packets
/// the context is given to open.
private struct PlainSRTP {
    private let encryptionKey: Data
    private let authenticationKey: Data
    private let salt: Data

    init(mediaKey: Data) {
        let masterKey = Data(mediaKey.prefix(32))
        let masterSalt = Data(mediaKey.dropFirst(32).prefix(14))
        encryptionKey = Self.derive(masterKey, masterSalt, label: 0, length: 32)
        authenticationKey = Self.derive(masterKey, masterSalt, label: 1, length: 20)
        salt = Self.derive(masterKey, masterSalt, label: 2, length: 14)
    }

    /// The packet as it goes over the network: the header as it is, the
    /// payload enciphered, and the tag after them.
    func protect(header: Data, payload: Data, rolloverCount: UInt32) -> Data {
        let header = Data(header)
        let payload = Data(payload)
        let sequence = UInt16(header[2]) << 8 | UInt16(header[3])
        let source = header[8..<12].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let index = UInt64(rolloverCount) << 16 | UInt64(sequence)

        var packet = header
        var block = 0
        while block * 16 < payload.count {
            var counter = Data(count: 16)
            counter.replaceSubrange(0..<14, with: salt)
            for byte in 0..<4 {
                counter[4 + byte] ^= UInt8(truncatingIfNeeded: source >> (8 * UInt32(3 - byte)))
            }
            for byte in 0..<6 {
                counter[8 + byte] ^= UInt8(truncatingIfNeeded: index >> (8 * UInt64(5 - byte)))
            }
            counter[14] = UInt8(block >> 8)
            counter[15] = UInt8(block & 0xff)
            let keyStream = Self.encipher(block: counter, key: encryptionKey)
            for byte in 0..<min(16, payload.count - block * 16) {
                packet.append(payload[block * 16 + byte] ^ keyStream[byte])
            }
            block += 1
        }

        var authenticator = HMAC<Insecure.SHA1>(key: SymmetricKey(data: authenticationKey))
        authenticator.update(data: packet)
        authenticator.update(data: withUnsafeBytes(of: rolloverCount.bigEndian) { Data($0) })
        packet.append(contentsOf: authenticator.finalize().prefix(10))
        return packet
    }

    private static func derive(_ key: Data, _ salt: Data, label: UInt8, length: Int) -> Data {
        var output = Data()
        var counter = 0
        while output.count < length {
            var block = Data(count: 16)
            block.replaceSubrange(0..<14, with: salt)
            block[7] ^= label
            block[14] = UInt8(counter >> 8)
            block[15] = UInt8(counter & 0xff)
            output.append(encipher(block: block, key: key))
            counter += 1
        }
        return Data(output.prefix(length))
    }

    private static func encipher(block: Data, key: Data) -> Data {
        var output = Data(count: kCCBlockSizeAES128)
        var moved = 0
        let status = output.withUnsafeMutableBytes { outputBytes in
            key.withUnsafeBytes { keyBytes in
                block.withUnsafeBytes { blockBytes in
                    CCCrypt(
                        CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyBytes.baseAddress, key.count, nil,
                        blockBytes.baseAddress, block.count,
                        outputBytes.baseAddress, kCCBlockSizeAES128, &moved)
                }
            }
        }
        precondition(status == kCCSuccess && moved == kCCBlockSizeAES128)
        return output
    }
}
