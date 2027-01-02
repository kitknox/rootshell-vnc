import XCTest
import BigInt
import CryptoKit
import RFBProtocol
import Security
import rootshellVNC
@testable import RFBTransport

/// Security type 36 against an in-test SRP server. The server is first pinned
/// to vectors produced by corecrypto's ccsrp client (via wayshare's
/// cross-check), so a client that authenticates against it speaks the same
/// SRP profile as Screen Sharing.
final class AppleSRPAuthenticatorTests: XCTestCase {

    func testServerMatchesCorecryptoVectors() throws {
        let server = TestSRPServer(
            salt: Data(1...8),
            x: TestSRPServer.exponent(salt: Data(1...8), stretchedPassword: Data("pass".utf8)),
            b: Data([0xab, 0x54, 0xa9, 0x8c, 0xeb, 0x1f, 0x0a, 0xd2]))
        for vector in Self.corecryptoVectors {
            let verified = try XCTUnwrap(server.verify(a: hexData(vector.a), m1: hexData(vector.m1)))
            XCTAssertEqual(verified.key, hexData(vector.k))
            XCTAssertEqual(verified.m2, hexData(vector.m2))
        }
    }

    func testAuthenticatesAndDerivesSessionKey() async throws {
        let server = try TestSRPServer(password: "secret", iterations: 1000)
        let script = ScriptedType36Server(server: server, username: "user1")
        let connection = ScriptedRFBConnection()
        await connection.setOnSend { script.respond(to: $0) }

        let result = try await AppleSRPAuthenticator(username: "user1", password: "secret")
            .authenticate(connection: connection)

        let key = try XCTUnwrap(script.sessionKey)
        XCTAssertEqual(result.appleSessionKey, Data(SHA256.hash(data: key).prefix(16)))
        XCTAssertEqual(script.clientOptions, "mda=SHA-512,replay_detection,kdf=SALTED-SHA512-PBKDF2")
    }

    func testSelectsOnlySupportedAdvertisedOptions() {
        XCTAssertEqual(AppleSRPAuthenticator.clientOptions(for: "mda=SHA-512"), "mda=SHA-512")
        XCTAssertEqual(
            AppleSRPAuthenticator.clientOptions(for: "mda=SHA-512,replay_detection,conf+int=ChaCha20-Poly1305"),
            "mda=SHA-512,replay_detection")
        XCTAssertEqual(
            AppleSRPAuthenticator.clientOptions(for: "kdf=SALTED-SHA512-PBKDF2,mda=SHA-512"),
            "mda=SHA-512,kdf=SALTED-SHA512-PBKDF2")
        XCTAssertEqual(
            AppleSRPAuthenticator.clientOptions(for: "mda=SHA-512,no_replay_detection,kdf=SALTED-SHA512-PBKDF2x"),
            "mda=SHA-512")
    }

    func testSessionSendsSelectionWithRequestAndHandlesBareRejection() async throws {
        let connection = ScriptedRFBConnection()
        let version = ProtocolVersion.apple.wireBytes()
        await connection.enqueueServerBytes(version + Data([3, 30, 33, 36]))
        await connection.setOnSend { sent in
            if sent == version { return nil }
            // screensharingd can close on a standalone type byte.
            XCTAssertEqual(sent.first, 36)
            let request = sent.dropFirst()
            XCTAssertEqual(request.count, 36)
            XCTAssertEqual(request.prefix(4), SRPWireFields.uint32(32))
            return Data([0, 0, 0, 1])
        }
        await connection.finishServerStream()
        let session = TransportSession(
            host: "mac.invalid", port: 5900, password: "secret", username: "user1",
            connection: connection, securityPolicy: .appleSRP)
        do {
            try await session.connect()
            XCTFail("Expected rejection before the challenge")
        } catch let error as VNCProtocolError {
            XCTAssertEqual(error, .authenticationFailed("The server rejected the user name"))
        }
        await session.disconnect()
    }

    func testBareRejectionInsteadOfConfirmation() async throws {
        let server = try TestSRPServer(password: "secret", iterations: 1000)
        // End the stream after SecurityResult. Any extra read throws connectionClosed.
        let sent = try await assertRejected(
            server.challengeMessage + Data([0, 0, 0, 1]), reason: "Incorrect user name or password")
        XCTAssertEqual(sent, 2)
    }

    func testRejectedProofIsAuthenticationFailure() async throws {
        let server = try TestSRPServer(password: "secret", iterations: 1000)
        let script = ScriptedType36Server(server: server, username: "user1")
        let connection = ScriptedRFBConnection()
        await connection.setOnSend { script.respond(to: $0) }

        do {
            _ = try await AppleSRPAuthenticator(username: "user1", password: "wrong")
                .authenticate(connection: connection)
            XCTFail("Expected a wrong password to fail")
        } catch let error as VNCProtocolError {
            XCTAssertEqual(error, .authenticationFailed("Incorrect user name or password"))
        }
    }

    func testMismatchedServerProofFails() async throws {
        let server = try TestSRPServer(password: "secret", iterations: 1000)
        let script = ScriptedType36Server(server: server, username: "user1", corruptM2: true)
        let connection = ScriptedRFBConnection()
        await connection.setOnSend { script.respond(to: $0) }

        do {
            _ = try await AppleSRPAuthenticator(username: "user1", password: "secret")
                .authenticate(connection: connection)
            XCTFail("Expected a forged server proof to fail")
        } catch let error as VNCProtocolError {
            XCTAssertEqual(error, .authenticationFailed("Apple SRP: server proof did not match"))
        }
    }

    func testTrustedGroupsAreTheRFC5054GroupsFrom2048Bits() {
        XCTAssertEqual(AppleSRPClient.trustedGroups.map(\.prime.bitWidth), [2048, 3072, 4096])
        XCTAssertEqual(AppleSRPClient.trustedGroups.map(\.generator), [2, 5, 5])
        XCTAssertEqual(AppleSRPClient.trustedGroups.first?.prime, TestSRPServer.modulus)
    }

    /// N=3 leaves three possible shared secrets, so a server could forge M2 from M1.
    func testWeakGroupIsRejectedBeforeAnyProofIsSent() async throws {
        let challenge = Self.challenge(
            prime: Data([3]), generator: Data([2]), serverPublicKey: Data([1]), iterations: 1)
        let sent = try await assertRejected(
            challenge,
            reason: "Apple SRP: server offered an untrusted 2-bit group")
        XCTAssertEqual(sent, 1)
    }

    func testExcessiveIterationsAreRejectedWithoutRunningPBKDF2() async throws {
        let server = try TestSRPServer(password: "secret", iterations: 1)
        let challenge = Self.challenge(
            prime: TestSRPServer.modulus.serialize(),
            generator: Data([2]),
            serverPublicKey: TestSRPServer.pad(server.publicKey),
            iterations: UInt64(UInt32.max))
        let started = ContinuousClock.now
        let sent = try await assertRejected(
            challenge,
            reason: "Apple SRP: unsupported PBKDF2 iteration count \(UInt32.max)")
        XCTAssertEqual(sent, 1)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
    }

    /// Returns how many messages the client sent before failing. The stream ends after the
    /// challenge, so a client that wrongly continues fails instead of waiting.
    private func assertRejected(_ challenge: Data, reason: String) async throws -> Int {
        let connection = ScriptedRFBConnection()
        await connection.enqueueServerBytes(challenge)
        await connection.finishServerStream()
        do {
            _ = try await AppleSRPAuthenticator(username: "user1", password: "secret")
                .authenticate(connection: connection)
            XCTFail("Expected the challenge to be rejected")
        } catch let error as VNCProtocolError {
            XCTAssertEqual(error, .authenticationFailed(reason))
        }
        var sent = await connection.sentBytes()[...]
        var messages = 0
        while sent.count >= 4 {
            let length = sent.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            sent = sent.dropFirst(4 + length)
            messages += 1
        }
        return messages
    }

    private static func challenge(
        prime: Data, generator: Data, serverPublicKey: Data, iterations: UInt64
    ) -> Data {
        var fields = Data([0])
        fields += SRPWireFields.mpi(prime)
        fields += SRPWireFields.mpi(generator)
        fields += SRPWireFields.opaque(Data(count: 16))
        fields += SRPWireFields.mpi(serverPublicKey)
        fields += SRPWireFields.uint64(iterations)
        fields += SRPWireFields.string("mda=SHA-512")
        return SRPWireFields.message(fields)
    }

    // MARK: - Fixtures

    private static let corecryptoVectors: [(a: String, m1: String, k: String, m2: String)] = [
        (
            "00d618cf7b98426dba94dd75e5fb72eb5bf566111613458702d3881a941d71fea93e3b99fbed27b19b930273c54d4a20501df11c3404cf70e4279b95fd823f699d5dd56bf4fdb0930d960c0ac7ed6d68f039e5f3e408d7ec515289e8a7cdb3c4fdafd23775797f0ea913ac65bcf2a355c4d9901613a043e88a12f387d231f0a08513a96958f84bab3ec8bb7a4e829ea1e1d7e6526a5287ade2999c554e83f86e8ff2434dc563ff780a7290b8337e9900dbb2e2254ced2f72b238ce919e176a8de51b4274c3c00b04a8f659f21b3b173c4ae066dfc9d918681f4b8bd88d6d9c7881666070da65b9341d8e6825f88ce8eea4200221469784217a022365b73d3bc6",
            "58b2652f8f13660cbd4bbb6e9a4ced5365c4157391abb14c2e3197a85cdc5043f2a7b2990c4514a3a495945ed11e04f0843b18c029480f2fa2ff2fc831d33cf2",
            "142259478ffa74a35f031cb832006aea488145181b637477ff3f1bd5d1f710c2baab260232c8b3d1e0651f4d7a1f6c5ec20a32438925ee3c8f360cee7173baaf",
            "f3167a65a72e5f93c88c23a44094827f13cc90defa8570be117e06d1a504aefa40396cb417d281e3931c89789679e28af448ed95a6bf9f646f8f00613f3b7d66"
        ),
        (
            "56f5e85883cf9718eb2514c683addbae5a20ac1546e8791a86cf14dd381b3a865462e1986f9c340d9d19942d3028e5fd303e38573cb18d26fdac427238d6dbee9616d1baee9ac62c46aa56e57d4af71aac06cf910e1fff7613dc6303ffbab7af6a96822267a50620113150688f0d7741c4d36519d149d7ef9de1c8ca974b401f0f45cc139ff1c78717172faa309b4de0179479150dcfbd498e81f141f835f02d321052e3445f1d56da4edff98467d1fec5aa2dbea06681283c44e284c080477ff9ec764ba3deececeff9998799e1164faf6f094cdcb5b40e8a0772199dd8d778781de8440edaa92c4f3e8b5e19b9e7af1b134e5e2c8cfd206c680f407eae2d47",
            "a6149f3e3c6f229fabddb0d6073943f1136328ea2fc595c0aff56bd9c5632730d253a66855c59a875011460038fca4e5077df76fd3556800187b646b2c1ee3ee",
            "336dcabc2917b31d476abf699b0ce70e2cc0132407d478c61e7d1b3dbc5114aad0b1f87e24018c31fa22d0a3aecec20c16ed7e0e179b554eb626cae5eb4f2c0e",
            "8d248c05bc0f7fe126be9a440082416d5706359d1f46e419adb890ea4d66abd3d373acdf88f0bd843aa44f098fdd499ae8d5c47f62b16e925846e9097f4df8a7"
        ),
    ]
}

/// Drives the three-message type 36 exchange from the client's sends.
private final class ScriptedType36Server: @unchecked Sendable {
    private let lock = NSLock()
    private let server: TestSRPServer
    private let username: String
    private let corruptM2: Bool
    private var step = 0
    private var _sessionKey: Data?
    private var _clientOptions: String?

    init(server: TestSRPServer, username: String, corruptM2: Bool = false) {
        self.server = server
        self.username = username
        self.corruptM2 = corruptM2
    }

    var sessionKey: Data? { lock.withLock { _sessionKey } }
    var clientOptions: String? { lock.withLock { _clientOptions } }

    func respond(to sent: Data) -> Data? {
        lock.withLock {
            step += 1
            var fields = SRPWireFields(unwrapping: sent)
            switch step {
            case 1:
                XCTAssertEqual(fields.string(), "")
                XCTAssertEqual(fields.string(), username)
                XCTAssertEqual(fields.string(), "")
                XCTAssertEqual(fields.opaque().count, 16)
                return server.challengeMessage
            case 2:
                let a = fields.mpi()
                let m1 = fields.opaque()
                _clientOptions = fields.string()
                XCTAssertEqual(fields.opaque().count, 16)
                guard let verified = server.verify(a: a, m1: m1) else {
                    return Data([0, 0, 0, 1, 0])
                }
                _sessionKey = verified.key
                var m2 = verified.m2
                if corruptM2 { m2[m2.startIndex] ^= 0xFF }
                return TestSRPServer.confirmationMessage(m2: m2)
            default:
                XCTFail("Unexpected client send after the proof")
                return nil
            }
        }
    }
}

/// The SRP mode of security type 33, with the RSA key exchange in front. The
/// layout of the request is the one that Apple's client sends.
final class MacAuthenticatorSRPTests: XCTestCase {

    func testRequiredSRPAuthenticatesAndSendsNoPlainLogin() async throws {
        let mac = try ScriptedType33SRPMac(password: "secret")
        let result = try await login(to: mac, password: "secret")
        let key = try XCTUnwrap(mac.sessionKey)
        XCTAssertEqual(result.appleSessionKey, Data(SHA256.hash(data: key).prefix(16)))
        XCTAssertEqual(mac.account, "user1")
        XCTAssertTrue(mac.options?.contains("replay_detection") == true)
        XCTAssertEqual(mac.modes, [2, 2])
    }

    @MainActor
    func testRequiredSRPRefusalReachesSessionWithoutPlainRetry() async throws {
        let mac = try ScriptedType33SRPMac(password: "other")
        let connection = ScriptedRFBConnection()
        let version = ProtocolVersion.apple.wireBytes()
        await connection.enqueueServerBytes(version + Data([3, 30, 33, 36]))
        await connection.setOnSend { sent in
            sent == version ? nil : mac.respond(to: sent)
        }
        await connection.finishServerStream()

        var configuration = VNCConfiguration(transportProvider: { _, _ in connection })
        configuration.securityPolicy = .macAuthentication
        configuration.requiresSRPForMacAuthentication = true
        let session = VNCSession(configuration: configuration)
        defer { session.disconnect() }
        do {
            try await session.connect(credentials: VNCCredentials(
                host: "mac.invalid", password: "secret", username: "user1"))
            XCTFail("Expected the Mac to refuse the proof")
        } catch VNCError.authenticationFailed(let reason) {
            XCTAssertEqual(reason, MacAuthenticator.refusedSRPLogin)
        }
        XCTAssertEqual(mac.modes, [2, 2])
    }

    @MainActor
    func testRequiredType33DeclinesOtherOfferedTypes() async throws {
        let connection = ScriptedRFBConnection()
        let version = ProtocolVersion.apple.wireBytes()
        await connection.enqueueServerBytes(version + Data([2, 30, 36]))
        await connection.finishServerStream()

        var configuration = VNCConfiguration(transportProvider: { _, _ in connection })
        configuration.securityPolicy = .macAuthentication
        configuration.requiresSRPForMacAuthentication = true
        let session = VNCSession(configuration: configuration)
        defer { session.disconnect() }
        do {
            try await session.connect(credentials: VNCCredentials(
                host: "mac.invalid", password: "secret", username: "user1"))
            XCTFail("Expected the session to require type 33")
        } catch VNCError.authenticationFailed {
            let sent = await connection.sentBytes()
            XCTAssertEqual(sent, version, "The client must stop before selecting another type")
        }
    }

    func testForgedServerProofFails() async throws {
        await assertFails(
            try ScriptedType33SRPMac(password: "secret", corruptM2: true),
            .authenticationFailed("Mac Auth SRP: server proof did not match"))
    }

    func testOnlyExactType33RefusalIsReportedAsRejectedLogin() throws {
        let refusal = Data([0, 0, 0, 2, 0, 0])
        XCTAssertNil(try AppleSRPBuffer.parseServerConfirmation(refusal))

        let message = TestSRPServer.confirmationMessage(m2: Data(count: 64))
        let confirmation = SRPWireFields.uint32(2) + SRPWireFields.uint16(message.count - 4) + message.dropFirst(4)
        var malformed = (0..<refusal.count).map { Data(refusal.prefix($0)) }
        malformed += [
            Data([0, 0, 0, 1, 0, 0]), // Different step, empty section.
            Data([0, 0, 0, 2, 0, 1]), // Missing section byte.
            refusal + Data([0]),       // Extra byte after an empty section.
            Data([0, 0, 0, 2, 0, 4, 0, 0, 0, 0]), // Missing proof and other fields.
            confirmation + Data([0]), // Trailing byte outside a valid section.
        ]
        for body in malformed {
            XCTAssertThrowsError(try AppleSRPBuffer.parseServerConfirmation(body)) { error in
                guard case VNCProtocolError.protocolViolation = error else {
                    return XCTFail("Expected a protocol violation for \(Array(body)), got \(error)")
                }
            }
        }
    }

    /// Its ciphertext did not fit into the request, which ended the process.
    func testOversizedRSAKeyFails() async throws {
        // RSAPublicKey in DER: an odd modulus of 8192 bits and 65537.
        let modulus = Data([0x02, 0x82, 0x04, 0x01, 0x00]) + Data(repeating: 0xFF, count: 1024)
        let key = Data([0x30, 0x82, 0x04, 0x0A]) + modulus + Data([0x02, 0x03, 0x01, 0x00, 0x01])
        await assertFails(
            try ScriptedType33SRPMac(password: "secret", offeredKey: key),
            .authenticationFailed("Mac Auth: the server's RSA key is too large"))
    }

    func testHugeAnswerIsNotRead() async throws {
        await assertFails(
            try ScriptedType33SRPMac(password: "secret", challenge: Data([0xFF, 0xFF, 0xFF, 0xFF])),
            .protocolViolation("Mac Auth SRP: invalid message length 4294967295"))
    }

    func testIncompleteScriptedReplyFailsAtEOF() async throws {
        await assertFails(
            try ScriptedType33SRPMac(password: "secret", challenge: Data([0, 0, 0, 7, 0])),
            .connectionClosed)
    }

    private func login(to mac: ScriptedType33SRPMac, password: String) async throws -> AuthenticationResult {
        let connection = ScriptedRFBConnection()
        await connection.setOnSend { mac.respond(to: $0) }
        // Replies are synchronous. An unexpected read must fail instead of waiting forever.
        await connection.finishServerStream()
        var authenticator = MacAuthenticator(username: "user1", password: password)
        authenticator.requiresSRP = true
        return try await authenticator.authenticate(connection: connection)
    }

    private func assertFails(
        _ mac: @autoclosure () throws -> ScriptedType33SRPMac, _ expected: VNCProtocolError,
        line: UInt = #line
    ) async {
        do {
            _ = try await login(to: mac(), password: "secret")
            XCTFail("Expected the login to fail", line: line)
        } catch {
            XCTAssertEqual(error as? VNCProtocolError, expected, line: line)
        }
    }
}

private final class ScriptedType33SRPMac: @unchecked Sendable {
    private let lock = NSLock()
    private let server: TestSRPServer
    private let privateKey: SecKey
    private let publicKey: Data
    private let corruptM2: Bool
    private let challenge: Data?
    private var _modes: [UInt8] = []
    private var _account: String?
    private var _options: String?
    private var _sessionKey: Data?

    init(password: String, offeredKey: Data? = nil, corruptM2: Bool = false, challenge: Data? = nil) throws {
        server = try TestSRPServer(password: password, iterations: 1000)
        privateKey = try XCTUnwrap(SecKeyCreateRandomKey(
            [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, nil))
        publicKey = try offeredKey ?? XCTUnwrap(
            SecKeyCopyPublicKey(privateKey).flatMap { SecKeyCopyExternalRepresentation($0, nil) }) as Data
        self.corruptM2 = corruptM2
        self.challenge = challenge
    }

    var modes: [UInt8] { lock.withLock { _modes } }
    var account: String? { lock.withLock { _account } }
    var options: String? { lock.withLock { _options } }
    var sessionKey: Data? { lock.withLock { _sessionKey } }

    func respond(to sent: Data) -> Data? {
        lock.withLock {
            let sent = Data(sent)
            if sent.first == 0x21 {
                let body = Data([0, 1]) + SRPWireFields.uint32(UInt32(publicKey.count)) + publicKey + Data([0])
                return SRPWireFields.uint32(UInt32(body.count)) + body
            }
            // u32 length, version, "RSA1", mode, u16 length, content.
            guard sent.count >= 14 else {
                XCTFail("Truncated type 33 request")
                return nil
            }
            _modes.append(sent[11])
            let length = (Int(sent[12]) << 8) | Int(sent[13])
            guard sent[11] == 2, length <= sent.count - 14 else {
                XCTFail("Expected a type 33 SRP request with a valid content length")
                return nil
            }
            let content = sent.subdata(in: 14..<14 + length)
            if _modes.count == 1 {
                guard let plain = SecKeyCreateDecryptedData(
                    privateKey, .rsaEncryptionPKCS1, content as CFData, nil) as Data? else {
                    XCTFail("The request is not encrypted to the server's key")
                    return nil
                }
                var fields = SRPWireFields(unwrapping: Data(count: 4) + plain)
                XCTAssertEqual(fields.string(), "")
                _account = fields.string()
                XCTAssertEqual(fields.string(), "")
                XCTAssertEqual(fields.opaque().count, 0)
                return challenge ?? Self.reply(step: 1, server.challengeMessage)
            }
            var fields = SRPWireFields(unwrapping: Data(count: 4) + content)
            let a = fields.mpi()
            let m1 = fields.opaque()
            _options = fields.string()
            XCTAssertEqual(fields.opaque().count, 16)
            guard let verified = server.verify(a: a, m1: m1) else {
                return Data([0, 0, 0, 6, 0, 0, 0, 2, 0, 0])
            }
            _sessionKey = verified.key
            var m2 = verified.m2
            if corruptM2 { m2[m2.startIndex] ^= 0xFF }
            return Self.reply(step: 2, TestSRPServer.confirmationMessage(m2: m2))
        }
    }

    /// The type 36 message without its outer length, behind a step and a u16 length.
    private static func reply(step: UInt32, _ message: Data) -> Data {
        let buffer = Data(message.dropFirst(4))
        let body = SRPWireFields.uint32(step) + SRPWireFields.uint16(buffer.count) + buffer
        return SRPWireFields.uint32(UInt32(body.count)) + body
    }
}
