import XCTest
import RFBProtocol
@testable import rootshellVNC

final class VNCSessionCancellationTests: XCTestCase {
    @MainActor
    func testCancellationInterruptsTCPHandshakeWithSilentServer() async throws {
        let greeting = ProtocolVersion.v3_8.wireBytes()
        let server = try LoopbackRFBFixture(serverBytes: greeting)
        defer { server.close() }
        let session = VNCSession(configuration: VNCConfiguration(videoQualityMode: .standard))
        defer { session.disconnect() }

        var finished = false
        let dial = Task {
            defer { finished = true }
            try await session.connect(credentials: VNCCredentials(
                host: "127.0.0.1", port: server.port, password: ""))
        }
        // The client has answered the greeting. Keep the socket open and
        // withhold the security types so only cancellation can end the read.
        let reply = await server.waitForClientBytes(atLeast: greeting.count)
        XCTAssertEqual(reply, greeting)
        dial.cancel()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !finished, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard finished else { return XCTFail("The stalled TCP handshake did not cancel") }
        do {
            try await dial.value
            XCTFail("The cancelled handshake succeeded")
        } catch is CancellationError {}
        XCTAssertEqual(session.connectionState, .disconnected)
        XCTAssertNil(session.activeTransport)
        XCTAssertNil(session.connectingHostLabel)
        XCTAssertNil(session.connectionPhaseDescription)
        XCTAssertNil(session.lastError)
    }
}
