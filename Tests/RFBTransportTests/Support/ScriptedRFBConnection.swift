import Foundation
import RFBProtocol
import RFBTransport

/// In-memory ``RFBConnection`` for offline protocol tests.
///
/// The test enqueues the server→client byte stream with
/// ``enqueueServerBytes(_:)``; reads suspend until enough bytes exist and
/// throw `.connectionClosed` at EOF (``finishServerStream()``) or after
/// ``close()``, matching the `RFBConnection` error contract. Every client
/// send is recorded verbatim for later assertion via ``sentBytes()``, and an
/// optional ``setOnSend(_:)`` responder can script request/response exchanges.
actor ScriptedRFBConnection: RFBConnection {

    private var serverBytes = Data()
    private var readOffset = 0
    private var serverStreamEnd: VNCProtocolError?
    private var closed = false
    private var sent = Data()
    private var disconnectHandler: (@Sendable (VNCProtocolError) -> Void)?
    private var readWaiters: [CheckedContinuation<Void, Never>] = []
    private var sendsHeld = false
    private var heldFirstByte: UInt8?
    private var failsNextSend = false
    private var heldSendWaiters: [CheckedContinuation<Void, Never>] = []
    private var onSend: (@Sendable (Data) -> Data?)?
    private var onClose: (@Sendable () async -> Void)?
    private var tlsUpgradeEndpoint: (String, UInt16)?
    private var totalBytesRead = 0
    private var tlsUpgradeReadCount: Int?

    // MARK: - Test scripting

    /// Append server→client bytes and wake any suspended reads.
    func enqueueServerBytes(_ data: Data) {
        serverBytes.append(data)
        resumeReadWaiters()
    }

    /// Fail reads once the remaining buffered bytes have been consumed.
    func finishServerStream(throwing error: VNCProtocolError = .connectionClosed) {
        serverStreamEnd = error
        resumeReadWaiters()
    }

    /// Install a responder invoked for every client send; returned bytes are
    /// enqueued as the server's reply.
    func setOnSend(_ responder: (@Sendable (Data) -> Data?)?) {
        onSend = responder
    }

    /// Run once after closing the byte stream, before close() returns.
    func setOnClose(_ action: @escaping @Sendable () async -> Void) {
        onClose = action
    }

    /// Everything the client has sent, concatenated in order.
    func sentBytes() -> Data {
        sent
    }

    /// Suspend client sends until `releaseSends()`, so a test can enter the
    /// session actor while one of its writes is in flight. Select a first
    /// byte to let unrelated control traffic pass until the expected write.
    func holdSends(startingWith firstByte: UInt8? = nil) {
        heldFirstByte = firstByte
        sendsHeld = true
    }

    /// The next client send throws without delivering anything.
    func failNextSend() {
        failsNextSend = true
    }

    func releaseSends() {
        sendsHeld = false
        let waiters = heldSendWaiters
        heldSendWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    var isClosed: Bool {
        closed
    }

    var heldSendCount: Int {
        heldSendWaiters.count
    }

    var hasPendingRead: Bool {
        !readWaiters.isEmpty
    }

    func upgradedTLSEndpoint() -> (String, UInt16)? {
        tlsUpgradeEndpoint
    }

    /// How many server bytes the client had consumed when it started TLS.
    func bytesReadBeforeTLSUpgrade() -> Int? {
        tlsUpgradeReadCount
    }

    /// Simulate an out-of-band transport failure reported through the
    /// disconnect handler (a suspended socket failing, for example).
    func reportTransportFailure(_ error: VNCProtocolError) {
        disconnectHandler?(error)
    }

    // MARK: - RFBConnection

    func connect() async throws {
        if closed { throw VNCProtocolError.connectionClosed }
    }

    func read(exactly count: Int) async throws -> Data {
        while true {
            if closed { throw VNCProtocolError.connectionClosed }
            if availableByteCount >= count { return consume(count) }
            if let serverStreamEnd { throw serverStreamEnd }
            await waitForMoreBytes()
        }
    }

    func read(upTo maxCount: Int) async throws -> Data {
        while true {
            if closed { throw VNCProtocolError.connectionClosed }
            if availableByteCount > 0 {
                return consume(min(availableByteCount, maxCount))
            }
            if let serverStreamEnd { throw serverStreamEnd }
            await waitForMoreBytes()
        }
    }

    func send(_ data: Data) async throws {
        while sendsHeld && (heldFirstByte == nil || data.first == heldFirstByte) {
            await withCheckedContinuation { heldSendWaiters.append($0) }
        }
        if failsNextSend {
            failsNextSend = false
            throw VNCProtocolError.ioError("scripted send failure")
        }
        if closed { throw VNCProtocolError.connectionClosed }
        sent.append(data)
        if let response = onSend?(data) {
            enqueueServerBytes(response)
        }
    }

    func close() async {
        closed = true
        resumeReadWaiters()
        let action = onClose
        onClose = nil
        await action?()
    }

    func setDisconnectHandler(
        _ handler: (@Sendable (VNCProtocolError) -> Void)?
    ) {
        disconnectHandler = handler
    }

    func supportsTLSUpgrade() async -> Bool { true }

    func startTLS(configuration: RFBTLSConfiguration) async throws {
        tlsUpgradeEndpoint = (
            configuration.serverHostname,
            configuration.serverPort)
        tlsUpgradeReadCount = totalBytesRead
    }

    // MARK: - Internals

    private var availableByteCount: Int {
        serverBytes.count - readOffset
    }

    private func waitForMoreBytes() async {
        await withCheckedContinuation { readWaiters.append($0) }
    }

    private func resumeReadWaiters() {
        let waiters = readWaiters
        readWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    private func consume(_ count: Int) -> Data {
        let start = serverBytes.startIndex + readOffset
        let result = serverBytes.subdata(in: start..<(start + count))
        readOffset += count
        totalBytesRead += count
        if readOffset == serverBytes.count {
            serverBytes.removeAll(keepingCapacity: true)
            readOffset = 0
        }
        return result
    }
}
