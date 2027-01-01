import Foundation
import NIOCore
import NIOSSL
import NIOTransportServices
import XCTest
@testable import RFBProtocol
@testable import RFBTransport

/// Runs the production TLS upgrade against a loopback server whose self-signed
/// certificate names another host, which is what many home servers present.
final class TCPConnectionCertificateTests: XCTestCase {

    func testAcceptedCertificateForAnotherNameConnects() async throws {
        for host in ["localhost", "127.0.0.1"] {
            let requests = RequestLog()
            try await upgrade(as: host) { request in
                requests.append(request)
                return .acceptOnce
            }
            XCTAssertEqual(requests.hosts, [host])
        }
    }

    func testRejectedCertificateIsRefused() async throws {
        for host in ["localhost", "127.0.0.1"] {
            let requests = RequestLog()
            await assertRefused(as: host) { request in
                requests.append(request)
                return .reject
            }
            XCTAssertEqual(requests.hosts, [host])
        }
    }

    func testUntrustedCertificateIsRefusedWithoutAHandler() async throws {
        for host in ["localhost", "127.0.0.1"] {
            await assertRefused(as: host, handler: nil)
        }
    }

    private func assertRefused(
        as host: String,
        handler: VNCCertificateValidationHandler?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await upgrade(as: host, handler: handler)
            XCTFail("Expected TLS to be refused for \(host)", file: file, line: line)
        } catch let error as VNCProtocolError {
            guard String(describing: error).contains("CERTIFICATE_VERIFY_FAILED") else {
                return XCTFail("Unexpected error: \(error)", file: file, line: line)
            }
        } catch {
            XCTFail("Unexpected error: \(error)", file: file, line: line)
        }
    }

    /// Connects to a new loopback server and upgrades to TLS, naming it `host`.
    private func upgrade(
        as host: String,
        handler: VNCCertificateValidationHandler?
    ) async throws {
        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(try NIOSSLCertificate(
                bytes: Array(Self.certificate.utf8), format: .pem))],
            privateKey: .privateKey(try NIOSSLPrivateKey(
                bytes: Array(Self.privateKey.utf8), format: .pem)))
        configuration.minimumTLSVersion = .tlsv12
        let context = try NIOSSLContext(configuration: configuration)
        let server = try await NIOTSListenerBootstrap(group: NIOTSEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        NIOSSLServerHandler(context: context))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        let port = UInt16(try XCTUnwrap(server.localAddress?.port))
        let connection = TCPConnection(host: "127.0.0.1", port: port)

        let result: Result<Void, Error>
        do {
            try await connection.connect()
            try await connection.startTLS(configuration: RFBTLSConfiguration(
                serverHostname: host,
                serverPort: port,
                certificateValidationHandler: handler))
            result = .success(())
        } catch {
            result = .failure(error)
        }
        await connection.close()
        try await server.close()
        try result.get()
    }

    private final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var requests: [VNCCertificateValidationRequest] = []

        var hosts: [String] { lock.withLock { requests.map(\.host) } }

        func append(_ request: VNCCertificateValidationRequest) {
            lock.withLock { requests.append(request) }
        }
    }

    // A throwaway self-signed pair for "other.example", used only here.
    private static let certificate = """
        -----BEGIN CERTIFICATE-----
        MIIBfzCCASagAwIBAgIUXe+Htk1DTJL8n2ZK7QE+RUwvTvIwCgYIKoZIzj0EAwIw
        GDEWMBQGA1UEAwwNb3RoZXIuZXhhbXBsZTAgFw0yNjEyMzExNzQ4MDBaGA8yMTI2
        MTIwNzE3NDgwMFowGDEWMBQGA1UEAwwNb3RoZXIuZXhhbXBsZTBZMBMGByqGSM49
        AgEGCCqGSM49AwEHA0IABIuNZuUxpqerAy467YePCrbUkNjuALJq6Jk+bAMK7lgu
        ZlkB5VjrLCusPQwnHCRKipGsQ0m9avRmiJy0y3WO57+jTDBKMB0GA1UdDgQWBBSw
        zlvQAn7EhxpNLq7nvpx1Y5ZQqDAPBgNVHRMBAf8EBTADAQH/MBgGA1UdEQQRMA+C
        DW90aGVyLmV4YW1wbGUwCgYIKoZIzj0EAwIDRwAwRAIgePpIkEABkzM7xnxQpv+d
        dbxLlps1uZcnb+hJVmJz5kcCIEVANm3CkbZK8zVO5YfFjzC0vYX20VbNRWLN0N1X
        UW7S
        -----END CERTIFICATE-----
        """

    private static let privateKey = """
        -----BEGIN PRIVATE KEY-----
        MIGHAgEAMBMGByqGSM49AgEGCCqGSM49AwEHBG0wawIBAQQgDKll20hGvjJmzhIS
        Te/z5xtMzvbgrn5PWinYXnAaNjmhRANCAASLjWblMaanqwMuOu2Hjwq21JDY7gCy
        auiZPmwDCu5YLmZZAeVY6ywrrD0MJxwkSoqRrENJvWr0ZoictMt1jue/
        -----END PRIVATE KEY-----
        """
}
