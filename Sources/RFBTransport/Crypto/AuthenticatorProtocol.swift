import Foundation
import RFBProtocol

/// Key material or channel state established by an authentication exchange.
public struct AuthenticationResult: Sendable, Equatable {
    /// Apple DH/SRP session key material usable for the post-auth encrypted
    /// control stream when the server enables it.
    public let appleSessionKey: Data?

    /// Whole AES blocks that the login sent encrypted under `appleSessionKey`.
    /// Empty for a login that sends none, such as SRP.
    public let sentKeyBlocks: Data

    public init(appleSessionKey: Data? = nil, sentKeyBlocks: Data = Data()) {
        self.appleSessionKey = appleSessionKey
        self.sentKeyBlocks = sentKeyBlocks
    }
}

/// Protocol for VNC authentication mechanisms.
///
/// Each supported security type (VNC Auth, Apple DH, SRP) provides an
/// implementation that performs the complete authentication exchange
/// over the connection.
public protocol Authenticator: Sendable {

    /// Perform the authentication handshake over the given connection.
    ///
    /// This method should read any challenge data from the server, compute
    /// the response, and send it. It should NOT read the SecurityResult —
    /// that is handled by the transport session.
    ///
    /// - Parameter connection: The transport connection to the VNC server.
    /// - Throws: ``VNCProtocolError`` on authentication protocol errors.
    func authenticate(connection: any RFBConnection) async throws -> AuthenticationResult
}
