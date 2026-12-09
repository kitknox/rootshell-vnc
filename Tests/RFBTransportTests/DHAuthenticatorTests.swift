import XCTest
import BigInt
import RFBProtocol
@testable import RFBTransport

final class DHAuthenticatorTests: XCTestCase {

    func testSessionKeyHashesLeadingZeroesAtTheNegotiatedWidth() throws {
        let key = try DHAuthenticator.deriveSessionKey(
            from: BigUInt(1),
            keyLength: 64)

        XCTAssertEqual(key, Data([
            0x0b, 0x0b, 0xa2, 0xc1, 0xfe, 0x04, 0x16, 0x43,
            0x4a, 0xbd, 0x82, 0x6d, 0xb6, 0x82, 0xfa, 0xd5,
        ]))
    }

    func testRejectsUnsupportedKeyLengthsBeforeReadingParameterBuffers() async {
        for keyLength in [UInt16(63), 513, .max] {
            await assertProtocolViolation(
                for: header(generator: 2, keyLength: keyLength))
        }
    }

    func testRejectsAnUndersizedModulusBeforeComputingTheSharedSecret() async {
        var challenge = header(generator: 2, keyLength: 64)
        challenge.append(padded(23))
        challenge.append(padded(8))
        await assertProtocolViolation(for: challenge)
    }

    func testRejectsAnInvalidGeneratorBeforeComputingTheSharedSecret() async {
        await assertProtocolViolation(for: peer.challenge(generator: 1))
    }

    func testRejectsServerPublicKeyAtModulusMinusOne() async {
        await assertProtocolViolation(
            for: peer.challenge(publicKey: peer.padded(peer.modulus - 1)))
    }

    /// 2^511 + 2^255 times itself is itself modulo 2^512 - 1, so it would be
    /// the shared secret whatever the client's private key.
    func testRejectsACompositeModulusThatFixesTheSharedSecret() async {
        var challenge = header(generator: 2, keyLength: 64)
        challenge.append(Data(repeating: 0xff, count: 64))
        challenge.append(Data((0..<64).map { $0 % 32 == 0 ? 0x80 : 0 }))
        await assertProtocolViolation(for: challenge)
    }

    func testRejectsAPrimeModulusThatIsNotSafe() async {
        await assertProtocolViolation(for: AppleDHTestPeer.primeThatIsNotSafe.challenge())
    }

    func testKnownGroupIsASafePrime() {
        let modulus = AppleDHTestPeer.rfc2409Group1.modulus
        XCTAssertTrue(DHAuthenticator.isKnownSafePrime(modulus))
        XCTAssertTrue(modulus.isPrime(rounds: 4))
        XCTAssertTrue(((modulus - 1) / 2).isPrime(rounds: 4))
        XCTAssertFalse(DHAuthenticator.isKnownSafePrime(peer.modulus))
        XCTAssertTrue(DHAuthenticator.isSafePrime(peer.modulus))
    }

    func testDerivesTheSessionKeyThePeerDerives() async throws {
        for peer in [AppleDHTestPeer.rfc2409Group1, .unlistedSafePrime] {
            let connection = ScriptedRFBConnection()
            await connection.enqueueServerBytes(peer.challenge())
            let result = try await DHAuthenticator(username: "kit", password: "secret")
                .authenticate(connection: connection)

            let response = await connection.sentBytes()
            XCTAssertEqual(result.appleSessionKey, try XCTUnwrap(peer.sessionKey(fromResponse: response)))
            let credentials = try XCTUnwrap(peer.credentials(fromResponse: response))
            XCTAssertEqual(credentials.username, "kit")
            XCTAssertEqual(credentials.password, "secret")
        }
    }

    private let peer = AppleDHTestPeer.unlistedSafePrime

    private func header(generator: UInt16, keyLength: UInt16) -> Data {
        Data([
            UInt8(generator >> 8), UInt8(generator & 0xff),
            UInt8(keyLength >> 8), UInt8(keyLength & 0xff),
        ])
    }

    private func padded(_ value: UInt8) -> Data {
        var data = Data(repeating: 0, count: 63)
        data.append(value)
        return data
    }

    private func assertProtocolViolation(for challenge: Data) async {
        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(challenge)
        await connection.finishServerStream()

        do {
            _ = try await DHAuthenticator(username: "kit", password: "secret")
                .authenticate(connection: connection)
            XCTFail("Expected invalid DH parameters to be rejected")
        } catch let error as VNCProtocolError {
            guard case .protocolViolation = error else {
                XCTFail("Expected protocolViolation, got \(error)")
                return
            }
        } catch {
            XCTFail("Expected VNCProtocolError, got \(error)")
        }
    }
}
