import XCTest
import Observation
import CoreGraphics
import CoreImage
import CoreVideo
import RFBProtocol
@testable import RFBTransport
@testable import rootshellVNC

/// Minimal transport stub: dialing succeeds at the provider level and the
/// connection itself fails on connect, so session tests can observe provider
/// invocation without any network.
private struct StubTransportConnection: RFBConnection {
    func connect() async throws {
        throw VNCProtocolError.ioError("stub transport dial")
    }
    func read(exactly count: Int) async throws -> Data {
        throw VNCProtocolError.connectionClosed
    }
    func read(upTo maxCount: Int) async throws -> Data {
        throw VNCProtocolError.connectionClosed
    }
    func send(_ data: Data) async throws {}
    func close() async {}
    func setDisconnectHandler(
        _ handler: (@Sendable (VNCProtocolError) -> Void)?
    ) async {}

}

/// Records provider invocations across concurrency domains.
private final class ProviderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(host: String, port: UInt16)] = []

    func record(host: String, port: UInt16) {
        lock.lock()
        calls.append((host, port))
        lock.unlock()
    }

    var recorded: [(host: String, port: UInt16)] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }
}

private final class LockedLoginVisionAnalysis: @unchecked Sendable {
    private let lock = NSLock()
    private var detected = false
    private var invocations = 0

    func setDetected(_ value: Bool) {
        lock.lock()
        detected = value
        lock.unlock()
    }

    func analyze() -> AppleLoginTextAnalysis {
        lock.lock()
        invocations += 1
        let detected = detected
        lock.unlock()
        return AppleLoginTextAnalysis(
            isLoginScreen: detected,
            recognizedLineCount: detected ? 1 : 0,
            evidence: detected ? "test login" : "test desktop")
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return invocations
    }
}

/// Hold one provider or close operation across a disconnect, without sleeps.
@MainActor
private final class ConnectionGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false
    var isWaiting: Bool { continuation != nil }

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

/// Successful in-memory RFB 3.8 connection used to exercise session-level
/// reconnects without exposing or persisting credentials in the test.
private actor SuccessfulRFBConnection: RFBConnection {
    private var serverBytes: Data
    private var readOffset = 0
    private(set) var closed = false
    private(set) var dialed = false
    private var closeGate: ConnectionGate?
    private var firstReadGate: ConnectionGate?
    private var displayRequestGate: ConnectionGate?
    private var readWaiters: [CheckedContinuation<Void, Never>] = []
    private var shouldPauseClipboardUpload = false
    private var pausedClipboardUpload: CheckedContinuation<Void, Never>?

    func pauseClipboardUpload() {
        shouldPauseClipboardUpload = true
    }

    func resumeClipboardUpload() {
        shouldPauseClipboardUpload = false
        pausedClipboardUpload?.resume()
        pausedClipboardUpload = nil
    }

    private(set) var clipboardRequests: [Data] = []
    private(set) var keyAndClipboardBytes = Data()
    private(set) var sentPointerInput = false
    private var sentFramebufferUpdateRequests = 0
    private var latestFramebufferUpdateRequest: Data?
    private let recordsFramebufferUpdateRequests: Bool

    init(
        name: String,
        version: ProtocolVersion = .v3_8,
        appleCommands: [UInt8] = [],
        width: UInt16 = 1024,
        height: UInt16 = 768,
        recordsFramebufferUpdateRequests: Bool = false
    ) {
        var script = version.wireBytes()
        script.append(contentsOf: [1, SecurityType.none.rawValue])
        script.append(contentsOf: [0, 0, 0, 0])
        script.append(Self.serverInitMessage(
            width: width,
            height: height,
            name: name,
            appleCommands: appleCommands))
        self.serverBytes = script
        self.recordsFramebufferUpdateRequests =
            recordsFramebufferUpdateRequests
    }

    func connect() async throws {
        dialed = true
        if closed { throw VNCProtocolError.connectionClosed }
    }

    func pauseHandshake(firstRead: ConnectionGate, displayRequest: ConnectionGate? = nil) {
        firstReadGate = firstRead
        displayRequestGate = displayRequest
    }

    func withholdServerGreeting() {
        serverBytes.removeAll()
    }

    var hasPendingRead: Bool { !readWaiters.isEmpty }

    func read(exactly count: Int) async throws -> Data {
        if let gate = firstReadGate {
            firstReadGate = nil
            await gate.wait()
            // A live tunnel can ignore cancellation. A transport that has
            // already shut down reports cancellation after its close event.
            if closed { try Task.checkCancellation() }
        }
        while true {
            if closed { throw VNCProtocolError.connectionClosed }
            if serverBytes.count - readOffset >= count {
                return consume(count)
            }
            await withCheckedContinuation { readWaiters.append($0) }
        }
    }

    func read(upTo maxCount: Int) async throws -> Data {
        while true {
            if closed { throw VNCProtocolError.connectionClosed }
            let available = serverBytes.count - readOffset
            if available > 0 { return consume(min(available, maxCount)) }
            await withCheckedContinuation { readWaiters.append($0) }
        }
    }

    func send(_ data: Data) async throws {
        if closed { throw VNCProtocolError.connectionClosed }
        if data.first == AppleServerCapabilities.displayConfigurationCommand,
           let gate = displayRequestGate {
            displayRequestGate = nil
            await gate.wait()
        }
        if data.first == 6, shouldPauseClipboardUpload {
            await withCheckedContinuation { pausedClipboardUpload = $0 }
        }
        if data.count == 8, data.first == 11 {
            clipboardRequests.append(data)
            keyAndClipboardBytes.append(data)
        } else if data.first == 4 {
            keyAndClipboardBytes.append(data)
        }
        if data.first == 5 { sentPointerInput = true }
        if recordsFramebufferUpdateRequests, data.first == 3 {
            sentFramebufferUpdateRequests += 1
            latestFramebufferUpdateRequest = data
        }
    }

    func pauseClose(at gate: ConnectionGate) {
        closeGate = gate
    }

    func close() async {
        await closeGate?.wait()
        closed = true
        let waiters = readWaiters
        readWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func setDisconnectHandler(
        _ handler: (@Sendable (VNCProtocolError) -> Void)?
    ) async {}

    func enqueueServerBytes(_ data: Data) {
        serverBytes.append(data)
        let waiters = readWaiters
        readWaiters = []
        for waiter in waiters { waiter.resume() }
    }

    func framebufferUpdateRequestCount() -> Int {
        sentFramebufferUpdateRequests
    }

    func lastFramebufferUpdateRequest() -> Data? {
        latestFramebufferUpdateRequest
    }

    private func consume(_ count: Int) -> Data {
        let start = serverBytes.startIndex + readOffset
        let result = serverBytes.subdata(in: start..<(start + count))
        readOffset += count
        return result
    }

    private nonisolated static func serverInitMessage(
        width: UInt16,
        height: UInt16,
        name: String,
        appleCommands: [UInt8]
    ) -> Data {
        var data = Data()
        data.append(contentsOf: [UInt8(width >> 8), UInt8(width & 0xff)])
        data.append(contentsOf: [UInt8(height >> 8), UInt8(height & 0xff)])
        data.append(PixelFormat.bgra8888.wireBytes())
        var nameBytes = Data()
        if !appleCommands.isEmpty {
            nameBytes = Data(count: AppleServerCapabilities.serverInitPrefixByteCount)
            for command in appleCommands {
                nameBytes[6 + Int(command >> 3)] |= 0x80 >> (command & 7)
            }
        }
        nameBytes.append(Data(name.utf8))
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
}

private final class SuccessfulProviderRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var calls: [(host: String, port: UInt16)] = []
    private var connections: [SuccessfulRFBConnection] = []
    private let width: UInt16
    private let height: UInt16
    private let recordsFramebufferUpdateRequests: Bool

    init(
        width: UInt16 = 1024,
        height: UInt16 = 768,
        recordsFramebufferUpdateRequests: Bool = false
    ) {
        self.width = width
        self.height = height
        self.recordsFramebufferUpdateRequests =
            recordsFramebufferUpdateRequests
    }

    func makeConnection(host: String, port: UInt16) -> any RFBConnection {
        lock.lock()
        calls.append((host, port))
        let attempt = calls.count
        let connection = SuccessfulRFBConnection(
            name: "attempt-\(attempt)",
            width: width,
            height: height,
            recordsFramebufferUpdateRequests:
                recordsFramebufferUpdateRequests)
        connections.append(connection)
        lock.unlock()
        return connection
    }

    var recorded: [(host: String, port: UInt16)] {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    var createdConnections: [SuccessfulRFBConnection] {
        lock.lock()
        defer { lock.unlock() }
        return connections
    }
}

final class VNCConfigurationTransportTests: XCTestCase {

    private static let stubProvider: VNCTransportProvider = { _, _ in
        StubTransportConnection()
    }

    func testInstallingProviderClampsAdaptiveToStandard() {
        var configuration = VNCConfiguration()
        XCTAssertEqual(configuration.videoQualityMode, .adaptive)
        XCTAssertEqual(configuration.displaySizingMode, .matchClient)

        configuration.transportProvider = Self.stubProvider

        XCTAssertEqual(configuration.videoQualityMode, .standard)
        // Match Client works over the TCP channel, so the clamp keeps it.
        XCTAssertEqual(configuration.displaySizingMode, .matchClient)
    }

    func testSelectingAdaptiveRevertsWhileProviderInstalled() {
        var configuration = VNCConfiguration(videoQualityMode: .standard)
        configuration.transportProvider = Self.stubProvider

        configuration.videoQualityMode = .adaptive

        XCTAssertEqual(configuration.videoQualityMode, .standard)
    }

    func testInitClampsAdaptiveWhenProviderSupplied() {
        let configuration = VNCConfiguration(
            videoQualityMode: .adaptive,
            transportProvider: Self.stubProvider)

        XCTAssertEqual(configuration.videoQualityMode, .standard)
        XCTAssertEqual(configuration.displaySizingMode, .remoteDisplay)
    }

    func testAvailableVideoQualityModesExcludeAdaptiveOverCustomTransport() {
        var configuration = VNCConfiguration()
        XCTAssertEqual(
            configuration.availableVideoQualityModes,
            VNCConfiguration.VideoQualityMode.allCases)

        configuration.transportProvider = Self.stubProvider
        XCTAssertEqual(
            configuration.availableVideoQualityModes,
            [.standard, .fullQuality])

        // Removing the provider restores the direct-transport choices.
        configuration.transportProvider = nil
        XCTAssertEqual(
            configuration.availableVideoQualityModes,
            VNCConfiguration.VideoQualityMode.allCases)
    }

    private static let stubDatagramProvider: VNCDatagramProvider = { _, _, _ in -1 }

    @MainActor
    func testFullQualityDesktopSizeReplacesNativeDisplayRegionsAfterScaling() async throws {
        let connection = SuccessfulRFBConnection(
            name: "Mac", version: .apple,
            appleCommands: [AppleServerCapabilities.serverScalingCommand],
            width: 3456, height: 2234)
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .fullQuality, streamResolution: .half,
            displaySizingMode: .remoteDisplay, transportProvider: { _, _ in connection }))
        defer { session.disconnect() }
        try await session.connect(credentials: VNCCredentials(host: "mac.test", password: ""))

        // Apple DisplayInfo2 v5 with one physical monitor and no scale yet.
        var payload = Data(count: 78)
        payload[1] = 76
        payload[3] = 5
        payload[21] = 1
        payload[41] = 1
        payload.replaceSubrange(54..<58, with: [0x08, 0xba, 0x0d, 0x80])
        var update = Data([0, 0, 0, 1])
        update.append(Self.rectangleHeader(x: 0, y: 0, width: 0, height: 0, encoding: 1105))
        update.append(payload)
        await connection.enqueueServerBytes(update)
        let native = await waitUntil { session.remoteDisplayRegions.first?.width == 3456 }
        XCTAssertTrue(native)

        await connection.enqueueServerBytes(Self.desktopSizeFramebufferUpdate(width: 1728, height: 1117))
        let resized = await waitUntil { session.framebufferWidth == 1728 }
        XCTAssertTrue(resized)
        XCTAssertEqual(session.remoteDisplayRegions, [CGRect(x: 0, y: 0, width: 1728, height: 1117)])
        XCTAssertEqual(session.presentedFramebufferSize, CGSize(width: 1728, height: 1117))
        XCTAssertEqual(session.presentedInputOrigin, .zero)
    }

    func testHighPerformanceBandwidthDefaultsToFullAndCarriesThrough() {
        XCTAssertEqual(VNCConfiguration().highPerformanceBandwidth, .full)
        XCTAssertEqual(
            VNCConfiguration(highPerformanceBandwidth: .constrained).highPerformanceBandwidth,
            .constrained)
    }

    func testInitKeepsAdaptiveWithDatagramProvider() {
        let configuration = VNCConfiguration(
            videoQualityMode: .adaptive,
            transportProvider: Self.stubProvider,
            datagramProvider: Self.stubDatagramProvider)

        XCTAssertEqual(configuration.videoQualityMode, .adaptive)
        XCTAssertEqual(configuration.displaySizingMode, .matchClient)
        XCTAssertEqual(
            configuration.availableVideoQualityModes,
            VNCConfiguration.VideoQualityMode.allCases)
    }

    func testDatagramProviderSetFirstKeepsAdaptive() {
        var configuration = VNCConfiguration()
        configuration.datagramProvider = Self.stubDatagramProvider
        configuration.transportProvider = Self.stubProvider

        XCTAssertEqual(configuration.videoQualityMode, .adaptive)
    }

    func testRemovingDatagramProviderClampsAdaptive() {
        var configuration = VNCConfiguration(
            transportProvider: Self.stubProvider,
            datagramProvider: Self.stubDatagramProvider)

        configuration.datagramProvider = nil

        XCTAssertEqual(configuration.videoQualityMode, .standard)
        XCTAssertEqual(
            configuration.availableVideoQualityModes,
            [.standard, .fullQuality])
    }

    @MainActor
    func testSessionInvokesProviderWithCredentialsHostAndPort() async {
        let recorder = ProviderRecorder()
        var configuration = VNCConfiguration()
        configuration.transportProvider = { host, port in
            recorder.record(host: host, port: port)
            return StubTransportConnection()
        }

        let session = VNCSession(configuration: configuration)
        do {
            try await session.connect(credentials: VNCCredentials(
                host: "vnc.internal",
                port: 5901,
                password: "secret"))
            XCTFail("Expected connect to surface the stub transport failure")
        } catch let error as VNCError {
            guard case .connectionFailed = error else {
                XCTFail("Expected connectionFailed, got \(error)")
                return
            }
        } catch {
            XCTFail("Unexpected error type: \(error)")
        }

        let calls = recorder.recorded
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(calls.first?.host, "vnc.internal")
        XCTAssertEqual(calls.first?.port, 5901)
    }

    #if os(macOS) || targetEnvironment(macCatalyst)
    @MainActor
    func testNativeSessionCopyRequestsAppleClipboardWithoutDesktopView() async throws {
        let connection = SuccessfulRFBConnection(name: "Mac", version: .apple)
        var configuration = VNCConfiguration(videoQualityMode: .standard)
        configuration.transportProvider = { _, _ in connection }
        let session = VNCSession(configuration: configuration)
        let sync = VNCClipboardSynchronizer(session: session)
        defer {
            sync.invalidate()
            session.disconnect()
        }
        try await session.connect(credentials: VNCCredentials(host: "apple.test", port: 5900, password: ""))
        let connected = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(connected)
        sync.applicationDidBecomeActive()
        sync.sharedClipboardEnabled = true
        session.sendKeyEvent(downFlag: true, key: KeyboardInputHandler.keysymSuperL)
        session.sendKeyEvent(downFlag: true, key: 0x63)
        session.sendKeyEvent(downFlag: false, key: 0x63)
        await session.flushPendingInput()
        var expected = ClientMessage.keyEvent(downFlag: true, key: KeyboardInputHandler.keysymSuperL).serialize()
        expected.append(AppleClipboardProtocol.requestMessage(requestID: 0x8000_0001))
        expected.append(ClientMessage.keyEvent(downFlag: true, key: 0x63).serialize())
        expected.append(ClientMessage.keyEvent(downFlag: false, key: 0x63).serialize())
        expected.append(AppleClipboardProtocol.requestMessage(requestID: 0x8000_0002))
        let bytes = await connection.keyAndClipboardBytes
        XCTAssertEqual(bytes, expected)
    }

    @MainActor
    func testMacUserDisconnectStopsRecoveryWithOrWithoutClipboard() async throws {
        for clipboard in [false, true] {
            let connection = SuccessfulRFBConnection(name: "Mac", version: .apple)
            var configuration = VNCConfiguration(
                videoQualityMode: .standard,
                reconnectionPolicy: VNCReconnectionPolicy(isEnabled: true, maximumAttempts: 3))
            configuration.transportProvider = { _, _ in connection }
            let session = VNCSession(configuration: configuration)
            defer { session.disconnect() }
            try await session.connect(credentials: VNCCredentials(
                host: "apple.test", port: 5900, password: ""))
            let connected = await waitUntil { session.connectionState.isConnected }
            XCTAssertTrue(connected)
            session.setRemoteSharedClipboardEnabled(clipboard)
            await session.flushPendingInput()
            await connection.enqueueServerBytes(Data([0x14, 0, 0, 4, 0, 1, 0, 1]))
            let ended = await waitUntil { session.connectionState == .disconnected }
            XCTAssertTrue(ended)
            let requests = await connection.clipboardRequests
            XCTAssertTrue(requests.isEmpty)
            session.retryConnection()
            XCTAssertEqual(session.connectionState, .disconnected)
        }
    }

    @MainActor
    func testAppleChangeNoticeFetchWaitsForQueuedLocalUpload() async throws {
        let connection = SuccessfulRFBConnection(name: "Mac", version: .apple)
        var configuration = VNCConfiguration(videoQualityMode: .standard)
        configuration.transportProvider = { _, _ in connection }
        let session = VNCSession(configuration: configuration)
        defer { session.disconnect() }
        try await session.connect(credentials: VNCCredentials(host: "apple.test", port: 5900, password: ""))
        let connected = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(connected)
        session.setRemoteSharedClipboardEnabled(true)
        await session.flushPendingInput()

        var noticesDuringUpload: [Bool] = []
        let observer = session.addServerClipboardObserver { event in
            if case .requestStarted(_, true, let uploadPending) = event { noticesDuringUpload.append(uploadPending) }
        }
        defer { session.removeServerClipboardObserver(observer) }
        let notice = Data([0x14, 0, 0, 0, 0, 0, 0, 0])
        await connection.pauseClipboardUpload()
        session.sendClipboardText("new local")
        await connection.enqueueServerBytes(notice)
        let firstNotice = await waitUntil { noticesDuringUpload.count == 1 }
        XCTAssertTrue(firstNotice)
        let requestsBeforeUpload = await connection.clipboardRequests
        XCTAssertTrue(requestsBeforeUpload.isEmpty)

        await connection.resumeClipboardUpload()
        await session.flushPendingInput()
        let requestsAfterUpload = await connection.clipboardRequests
        XCTAssertEqual(requestsAfterUpload.count, 1)
        await connection.enqueueServerBytes(notice)
        let secondNotice = await waitUntil { noticesDuringUpload.count == 2 }
        XCTAssertTrue(secondNotice)
        XCTAssertEqual(noticesDuringUpload, [true, false])
    }

    @MainActor
    func testAppleManualGetPublishesBothPublicClipboardCallbacks() async throws {
        let connection = SuccessfulRFBConnection(name: "Mac", version: .apple)
        var configuration = VNCConfiguration(videoQualityMode: .standard)
        configuration.transportProvider = { _, _ in connection }
        let session = VNCSession(configuration: configuration)
        let sync = VNCClipboardSynchronizer(session: session)
        defer {
            sync.invalidate()
            session.disconnect()
        }
        try await session.connect(credentials: VNCCredentials(host: "apple.test", port: 5900, password: ""))
        let connected = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(connected)
        var texts: [String] = []
        var contents: [VNCClipboardContent] = []
        session.onServerClipboardText = { texts.append($0) }
        session.onServerClipboardContent = { contents.append($0) }
        sync.getClipboard()
        // The session still owes its host the requested data. Detaching the
        // pasteboard consumer here keeps the test off the real Mac clipboard.
        sync.invalidate()
        await session.flushPendingInput()
        let requests = await connection.clipboardRequests
        let request = try XCTUnwrap(requests.last)
        var reply = try AppleClipboardProtocol.packedTextMessage("manual")
        reply.replaceSubrange(4..<8, with: request[4..<8])
        await connection.enqueueServerBytes(reply)
        let delivered = await waitUntil { !contents.isEmpty }
        XCTAssertTrue(delivered)
        XCTAssertEqual(texts, ["manual"])
        XCTAssertEqual(contents, [.text("manual")])
    }
    #endif

    @MainActor
    func testSessionPublishesAndClearsNegotiatedContentEncryption() async throws {
        let connection = SuccessfulRFBConnection(name: "encryption-state")
        var configuration = VNCConfiguration(
            videoQualityMode: .standard,
            reconnectionPolicy: VNCReconnectionPolicy(
                isEnabled: false,
                maximumAttempts: 0))
        configuration.transportProvider = { _, _ in connection }
        let session = VNCSession(configuration: configuration)
        var encryptionAtConnected: VNCContentEncryption?
        let observerID = session.addConnectionStateObserver { state in
            if state.isConnected {
                encryptionAtConnected = session.negotiatedContentEncryption
            }
        }

        XCTAssertNil(session.negotiatedContentEncryption)
        try await session.connect(credentials: VNCCredentials(
            host: "plain.test",
            port: 5900,
            password: ""))

        // Handshake details can be published before the connected observer runs.
        let connected = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(connected)
        XCTAssertEqual(session.negotiatedContentEncryption, VNCContentEncryption.none)
        XCTAssertEqual(encryptionAtConnected, VNCContentEncryption.none)

        session.removeConnectionStateObserver(observerID)
        session.disconnect()
        XCTAssertNil(session.negotiatedContentEncryption)
    }

    @MainActor
    private func sizeLimitSession(_ connection: SuccessfulRFBConnection) -> VNCSession {
        var configuration = VNCConfiguration(
            videoQualityMode: .standard,
            reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0))
        configuration.transportProvider = { _, _ in connection }
        return VNCSession(configuration: configuration)
    }

    @MainActor
    func testOversizedServerInitFailsDuringHandshake() async throws {
        let connection = SuccessfulRFBConnection(
            name: "oversized", width: 16_385, height: 16_384,
            recordsFramebufferUpdateRequests: true)
        let session = sizeLimitSession(connection)
        defer { session.disconnect() }
        do {
            try await session.connect(credentials: VNCCredentials(
                host: "oversized.test", port: 5900, password: ""))
            XCTFail("Accepted oversized ServerInit")
        } catch VNCError.protocolError(.protocolViolation(let detail)) {
            XCTAssertTrue(detail.contains("16385x16384"))
        }
        XCTAssertFalse(session.connectionState.isConnected)
        let requests = await connection.framebufferUpdateRequestCount()
        XCTAssertEqual(requests, 0)
    }

    @MainActor
    private func assertSizeViolation(
        _ update: Data, initialSize: UInt16 = 8,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let connection = SuccessfulRFBConnection(
            name: "size-limit", width: initialSize, height: initialSize,
            recordsFramebufferUpdateRequests: true)
        let session = sizeLimitSession(connection)
        defer { session.disconnect() }
        try await session.connect(credentials: VNCCredentials(
            host: "size-limit.test", port: 5900, password: ""))
        let connected = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(connected, file: file, line: line)
        let requests = await connection.framebufferUpdateRequestCount()
        await connection.enqueueServerBytes(update)
        let disconnected = await waitUntil { session.connectionState == .disconnected }
        XCTAssertTrue(disconnected, file: file, line: line)
        guard case .protocolViolation(let detail) = session.lastError else {
            return XCTFail("Expected a protocol violation", file: file, line: line)
        }
        XCTAssertTrue(detail.contains("16385x16384"), file: file, line: line)
        XCTAssertNil(session.currentImage, file: file, line: line)
        let finalRequests = await connection.framebufferUpdateRequestCount()
        XCTAssertEqual(finalRequests, requests, file: file, line: line)
    }

    @MainActor
    func testOversizedCompressedUpdateTerminatesBeforeReadingPayload() async throws {
        // Only send enough bytes to identify the subencoding. Waiting for a
        // length or body would stall, and skipping a block loses inflater state.
        for (encoding, prefix) in [
            (Encoding.zlib, Data()), (.zrle, Data()),
            (.tight, Data([0x00])), (.tight, Data([0x90])),
        ] {
            var update = Data([0, 0, 0, 1])
            update.append(Self.rectangleHeader(
                x: 0, y: 0, width: 16_385, height: 16_384, encoding: encoding.rawValue))
            update.append(prefix)
            try await assertSizeViolation(update)
        }
    }

    @MainActor
    func testOversizedDeferredDisplayUnionTerminatesBeforeResize() async throws {
        let update = Self.appleDisplayInfoFramebufferUpdate([
            AppleDisplayInfo(displayIndex: 0, originX: 0, originY: 0,
                             width: 8192, height: 16_384, flags: 0),
            AppleDisplayInfo(displayIndex: 1, originX: 8192, originY: 0,
                             width: 8193, height: 16_384, flags: 0),
        ])
        try await assertSizeViolation(update, initialSize: 0)
    }

    @MainActor
    func testOversizedTightFillStillPresentsAndContinues() async throws {
        let connection = SuccessfulRFBConnection(name: "fill", width: 8, height: 8)
        let session = sizeLimitSession(connection)
        defer { session.disconnect() }
        try await session.connect(credentials: VNCCredentials(
            host: "fill.test", port: 5900, password: ""))
        var update = Data([0, 0, 0, 1])
        update.append(Self.rectangleHeader(
            x: 0, y: 0, width: .max, height: .max, encoding: Encoding.tight.rawValue))
        update.append(contentsOf: [0x8F, 10, 20, 30])
        await connection.enqueueServerBytes(update)
        let presented = await waitUntil { session.currentImage != nil }
        XCTAssertTrue(presented)
        XCTAssertTrue(session.connectionState.isConnected)
        XCTAssertEqual(session.currentImage?.width, 8)
    }

    @MainActor
    func testSessionRecoversAllDeferredServerInitDimensionVariants() async throws {
        let recoveredWidth: UInt16 = 16
        let recoveredHeight: UInt16 = 8

        for (initialWidth, initialHeight) in [
            (UInt16(0), UInt16(0)),
            (recoveredWidth, UInt16(0)),
            (UInt16(0), recoveredHeight),
        ] {
            let connection = SuccessfulRFBConnection(
                name: "deferred-\(initialWidth)x\(initialHeight)",
                width: initialWidth,
                height: initialHeight,
                recordsFramebufferUpdateRequests: true)
            var configuration = VNCConfiguration(
                videoQualityMode: .standard,
                reconnectionPolicy: VNCReconnectionPolicy(
                    isEnabled: false,
                    maximumAttempts: 0))
            configuration.transportProvider = { _, _ in connection }
            let session = VNCSession(configuration: configuration)

            try await session.connect(credentials: VNCCredentials(
                host: "deferred.test",
                port: 5900,
                password: ""))
            var completed = await waitUntil {
                session.connectionState.isConnected
            }
            XCTAssertTrue(completed)
            XCTAssertNil(session.currentImage)

            var requestCount = await connection
                .framebufferUpdateRequestCount()
            await connection.enqueueServerBytes(Self.desktopSizeFramebufferUpdate(
                width: recoveredWidth,
                height: recoveredHeight))
            completed = await waitForFramebufferRequest(
                after: requestCount,
                on: connection)
            XCTAssertTrue(completed)
            XCTAssertEqual(session.framebufferWidth, Int(recoveredWidth))
            XCTAssertEqual(session.framebufferHeight, Int(recoveredHeight))
            XCTAssertNil(session.currentImage)

            requestCount = await connection.framebufferUpdateRequestCount()
            await connection.enqueueServerBytes(Self.rawFramebufferUpdate(
                x: 0, y: 0,
                width: recoveredWidth, height: recoveredHeight,
                byte: 0x5a))
            completed = await waitForFramebufferRequest(
                after: requestCount,
                on: connection)
            XCTAssertTrue(completed)
            completed = await waitUntil { session.currentImage != nil }
            XCTAssertTrue(completed)
            session.disconnect()
        }
    }

    @MainActor
    func testAppleServerDisplayInfoRecoversZeroServerInit() async throws {
        let connection = SuccessfulRFBConnection(
            name: "deferred-apple",
            width: 0,
            height: 0,
            recordsFramebufferUpdateRequests: true)
        var configuration = VNCConfiguration(
            videoQualityMode: .standard,
            reconnectionPolicy: VNCReconnectionPolicy(
                isEnabled: false,
                maximumAttempts: 0))
        configuration.transportProvider = { _, _ in connection }
        let session = VNCSession(configuration: configuration)

        try await session.connect(credentials: VNCCredentials(
            host: "mac.test",
            port: 5900,
            password: ""))
        var completed = await waitUntil {
            session.connectionState.isConnected
        }
        XCTAssertTrue(completed)
        XCTAssertNil(session.currentImage)

        let requestCount = await connection.framebufferUpdateRequestCount()
        await connection.enqueueServerBytes(Self.appleDisplayInfoFramebufferUpdate([
            AppleDisplayInfo(
                displayIndex: 0,
                originX: 0,
                originY: 0,
                width: 16,
                height: 8,
                flags: 0),
            AppleDisplayInfo(
                displayIndex: 1,
                originX: 16,
                originY: 0,
                width: 16,
                height: 8,
                flags: 0),
        ]))
        completed = await waitForFramebufferRequest(
            after: requestCount,
            on: connection)
        XCTAssertTrue(completed, "DisplayInfo must restart the RFB request loop")
        completed = await waitUntil {
            session.framebufferWidth == 32 && session.framebufferHeight == 8
        }
        XCTAssertTrue(completed)
        XCTAssertNil(session.currentImage)

        await connection.enqueueServerBytes(Self.rawFramebufferUpdate(
            x: 0, y: 0, width: 32, height: 8, byte: 0x6b))
        completed = await waitUntil { session.currentImage != nil }
        XCTAssertTrue(completed)

        let resizeRequestCount = await connection.framebufferUpdateRequestCount()
        await connection.enqueueServerBytes(Self.appleDisplayInfoFramebufferUpdate([
            AppleDisplayInfo(
                displayIndex: 0,
                originX: 0,
                originY: 0,
                width: 16,
                height: 8,
                flags: 0),
        ]))
        completed = await waitForFramebufferRequest(
            after: resizeRequestCount,
            on: connection)
        XCTAssertTrue(completed)
        completed = await waitUntil {
            session.framebufferWidth == 16 && session.framebufferHeight == 8
        }
        XCTAssertTrue(completed, "A complete classic layout must evict unplugged displays")
        let latestRequest = await connection.lastFramebufferUpdateRequest()
        XCTAssertEqual(
            latestRequest,
            ClientMessage.framebufferUpdateRequest(
                incremental: true,
                x: 0, y: 0,
                width: 16, height: 8).serialize(),
            "Transport and state-machine geometry must shrink with the layout")
        session.disconnect()
    }

    @MainActor
    func testPreGeometryCursorIsReplayedAfterDesktopSize() async throws {
        let connection = SuccessfulRFBConnection(
            name: "deferred-cursor",
            width: 0,
            height: 0)
        var configuration = VNCConfiguration(
            videoQualityMode: .standard,
            reconnectionPolicy: VNCReconnectionPolicy(
                isEnabled: false,
                maximumAttempts: 0))
        configuration.transportProvider = { _, _ in connection }
        let session = VNCSession(configuration: configuration)

        try await session.connect(credentials: VNCCredentials(
            host: "cursor.test",
            port: 5900,
            password: ""))
        var completed = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(completed)

        var updates = Self.cursorFramebufferUpdate()
        updates.append(Self.desktopSizeFramebufferUpdate(width: 16, height: 8))
        await connection.enqueueServerBytes(updates)

        completed = await waitUntil {
            session.framebufferWidth == 16
                && session.framebufferHeight == 8
                && session.remoteCursor != nil
        }
        XCTAssertTrue(completed)
        session.disconnect()
    }

    @MainActor
    func testPreGeometryCompressedOverflowTerminatesStream() async throws {
        let connection = SuccessfulRFBConnection(
            name: "deferred-zlib-overflow",
            width: 0,
            height: 0)
        var configuration = VNCConfiguration(
            videoQualityMode: .standard,
            reconnectionPolicy: VNCReconnectionPolicy(
                isEnabled: false,
                maximumAttempts: 0))
        configuration.transportProvider = { _, _ in connection }
        let session = VNCSession(configuration: configuration)

        try await session.connect(credentials: VNCCredentials(
            host: "compressed-overflow.test",
            port: 5900,
            password: ""))
        var completed = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(completed)

        // The session's pre-geometry limit is 512 rectangles. Zlib uses a
        // persistent inflater, so dropping rectangle 513 and continuing would
        // permanently desynchronize every later compressed update.
        await connection.enqueueServerBytes(
            Self.emptyZlibFramebufferUpdate(rectangleCount: 513))

        completed = await waitUntil {
            guard case .protocolViolation(let detail) = session.lastError else {
                return false
            }
            return detail.contains("persistent compression state")
        }
        XCTAssertTrue(completed)
        completed = await waitUntil { session.connectionState == .disconnected }
        XCTAssertTrue(completed, "Overflow must terminate instead of returning RFB credit")
    }

    @MainActor
    func testSessionPublishesAppleLoginPromptFromDisplayInfo2() async throws {
        let connection = SuccessfulRFBConnection(name: "apple-login")
        var configuration = VNCConfiguration(
            videoQualityMode: .standard,
            promptForLoginPasswordAtLoginWindow: true,
            reconnectionPolicy: VNCReconnectionPolicy(
                isEnabled: false,
                maximumAttempts: 0))
        configuration.transportProvider = { _, _ in connection }
        let session = VNCSession(configuration: configuration)

        try await session.connect(credentials: VNCCredentials(
            host: "apple.test",
            port: 5900,
            password: "secret"))
        let connected = await waitUntil {
            session.connectionState.isConnected
        }
        XCTAssertTrue(connected)

        await connection.enqueueServerBytes(
            Self.appleLoginFramebufferUpdate(screenFlags: 0x10))
        let prompted = await waitUntil {
            session.loginPasswordPromptPending
        }
        XCTAssertTrue(prompted)
        XCTAssertTrue(session.consumeLoginPasswordPromptRequest())
        XCTAssertFalse(session.consumeLoginPasswordPromptRequest())
        session.sendLoginPassword(pressingReturn: false)
        await session.flushPendingInput()
        let clicked = await connection.sentPointerInput
        XCTAssertTrue(clicked, "A Login Window without the lock flag still needs the focus click")
        session.disconnect()
    }

    @MainActor
    func testLockScreenPasswordUsesOnlyKeysInBothSizingModes() async throws {
        try await checkLockScreenPassword(sizing: .remoteDisplay)
        try await checkLockScreenPassword(sizing: .matchClient)
    }

    @MainActor
    private func checkLockScreenPassword(sizing: VNCConfiguration.DisplaySizingMode) async throws {
        let connection = SuccessfulRFBConnection(name: "apple-lock")
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .standard,
            displaySizingMode: sizing,
            promptForLoginPasswordAtLoginWindow: true,
            reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0),
            transportProvider: { _, _ in connection }))
        defer { session.disconnect() }
        session.updateRemoteDisplaySize(viewSize: CGSize(width: 1024, height: 768), displayScale: 2)
        try await session.connect(credentials: VNCCredentials(
            host: "apple.test", port: 5900, password: "x!x"))
        let connected = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(connected)
        // Use the curtain capability on the same announcement as a receipt
        // so we can check deferral without waiting for a timeout.
        await connection.enqueueServerBytes(
            Self.appleLoginFramebufferUpdate(screenFlags: 0x08 | 0x02))
        let announced = await waitUntil { session.supportsCurtainMode }
        XCTAssertTrue(announced)
        if sizing == .matchClient {
            let target = try XCTUnwrap(session.preparedClientDisplaySize)
            let commit = try XCTUnwrap(session.videoBandRenderer.onFrameCommitted)
            func frame(width: Int) throws -> CVPixelBuffer {
                var buffer: CVPixelBuffer?
                CVPixelBufferCreate(nil, width, Int(target.pixelHeight), kCVPixelFormatType_32BGRA, nil, &buffer)
                return try XCTUnwrap(buffer)
            }
            XCTAssertFalse(session.loginPasswordPromptPending)
            try commit(frame(width: Int(target.pixelWidth) + 16), 1)
            XCTAssertFalse(session.loginPasswordPromptPending, "A retired surface cannot release the prompt")
            try commit(frame(width: Int(target.pixelWidth)), 2)
        }
        XCTAssertTrue(session.loginPasswordPromptPending)
        XCTAssertTrue(session.consumeLoginPasswordPromptRequest())

        typealias Key = KeyboardInputHandler
        var expectedDowns: [UInt32] = []
        for toolbar in [false, true] {
            for submit in [false, true] {
                session.sendLoginPassword(pressingReturn: submit, keepingFocus: toolbar)
                await session.flushPendingInput()
                expectedDowns += [
                    Key.keysymBackspace, Key.keysymSuperL, 0x61, Key.keysymBackspace,
                    0x78, 0x21, 0x78,
                ]
                if submit { expectedDowns.append(Key.keysymReturn) }
                let sent = await connection.keyAndClipboardBytes
                // Each RFB KeyEvent is eight bytes, with the keysym in network order.
                let downs = stride(from: 0, to: sent.count, by: 8).compactMap { offset -> UInt32? in
                    guard offset + 8 <= sent.count, sent[offset] == 4,
                          sent[offset + 1] == 1 else { return nil }
                    return sent[(offset + 4)..<(offset + 8)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                }
                XCTAssertEqual(downs, expectedDowns)
            }
        }
        let clicked = await connection.sentPointerInput
        XCTAssertFalse(clicked)
    }

    @MainActor
    func testMatchClientRechecksPictureWhenLockFlagClearsBeforePromptConsumption() async throws {
        let connection = SuccessfulRFBConnection(name: "apple-lock-transition")
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .standard,
            displaySizingMode: .matchClient,
            promptForLoginPasswordAtLoginWindow: true,
            reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0),
            transportProvider: { _, _ in connection }))
        defer { session.disconnect() }
        session.updateRemoteDisplaySize(viewSize: CGSize(width: 1024, height: 768), displayScale: 2)
        let analysis = LockedLoginVisionAnalysis()
        analysis.setDetected(true)
        session.appleLoginVisionAnalysisOverrideForTesting = { analysis.analyze() }
        try await session.connect(credentials: VNCCredentials(
            host: "apple.test", port: 5900, password: "x"))
        let connected = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(connected)
        XCTAssertNotNil(session.preparedClientDisplaySize)
        await connection.enqueueServerBytes(Self.appleLoginFramebufferUpdate(screenFlags: 0x08 | 0x02))
        let announced = await waitUntil { session.supportsCurtainMode }
        XCTAssertTrue(announced)
        XCTAssertFalse(session.loginPasswordPromptPending)
        session.considerAppleLoginVisionImageForTesting(Self.visionTestImage())
        XCTAssertTrue(session.loginPasswordPromptPending)
        XCTAssertEqual(analysis.count, 0)

        // The lock screen stays static. No second frame follows the flag change.
        await connection.enqueueServerBytes(Self.appleLoginFramebufferUpdate(screenFlags: 0))
        let confirmed = await waitUntil {
            analysis.count > 0 && session.loginPasswordPromptPending
        }
        XCTAssertTrue(confirmed)
        let sent = await connection.keyAndClipboardBytes
        XCTAssertTrue(sent.isEmpty)
    }

    @MainActor
    func testVisionReplaysEarlyFrameAndPreservesFocusOnSubmit() async throws {
        let connection = SuccessfulRFBConnection(name: "apple-vision-race")
        var configuration = VNCConfiguration(
            videoQualityMode: .standard,
            promptForLoginPasswordAtLoginWindow: true,
            reconnectionPolicy: VNCReconnectionPolicy(
                isEnabled: false,
                maximumAttempts: 0))
        configuration.transportProvider = { _, _ in connection }
        let session = VNCSession(configuration: configuration)
        session.appleLoginVisionAnalysisOverrideForTesting = {
            AppleLoginTextAnalysis(
                isLoginScreen: true,
                recognizedLineCount: 1,
                evidence: "test login")
        }

        try await session.connect(credentials: VNCCredentials(
            host: "apple.test",
            port: 5900,
            password: "secret"))
        let connected = await waitUntil {
            session.connectionState.isConnected
        }
        XCTAssertTrue(connected)

        session.considerAppleLoginVisionImageForTesting(Self.visionTestImage())
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(session.loginPasswordPromptPending)

        await connection.enqueueServerBytes(
            Self.appleDisplayInfoFramebufferUpdate([
                AppleDisplayInfo(
                    displayIndex: 1,
                    originX: 0,
                    originY: 0,
                    width: 1024,
                    height: 768,
                    flags: 0),
            ]))

        let prompted = await waitUntil {
            session.loginPasswordPromptPending
        }
        XCTAssertTrue(prompted)
        XCTAssertTrue(session.consumeLoginPasswordPromptRequest())
        session.sendLoginPassword()
        await session.flushPendingInput()
        let clicked = await connection.sentPointerInput
        XCTAssertFalse(clicked)
        var expected = Data()
        for case .key(let down, let key) in VNCSession.loginPasswordInputEvents(password: "secret") {
            expected.append(ClientMessage.keyEvent(downFlag: down, key: key).serialize())
        }
        let sent = await connection.keyAndClipboardBytes
        XCTAssertEqual(sent, expected, "Vision alone must never clear the current field")
        session.disconnect()
    }

    @MainActor
    func testVisionStopsAfterInitialAttemptsAreExhausted() async throws {
        let connection = SuccessfulRFBConnection(name: "apple-vision-bounded")
        var configuration = VNCConfiguration(
            videoQualityMode: .standard,
            promptForLoginPasswordAtLoginWindow: true,
            reconnectionPolicy: VNCReconnectionPolicy(
                isEnabled: false,
                maximumAttempts: 0))
        configuration.transportProvider = { _, _ in connection }
        let session = VNCSession(configuration: configuration)
        let analysis = LockedLoginVisionAnalysis()
        session.appleLoginVisionAnalysisOverrideForTesting = {
            analysis.analyze()
        }

        try await session.connect(credentials: VNCCredentials(
            host: "apple.test",
            port: 5900,
            password: "secret"))
        let connected = await waitUntil {
            session.connectionState.isConnected
        }
        XCTAssertTrue(connected)
        await connection.enqueueServerBytes(
            Self.appleDisplayInfoFramebufferUpdate([
                AppleDisplayInfo(
                    displayIndex: 1,
                    originX: 0,
                    originY: 0,
                    width: 1024,
                    height: 768,
                    flags: 0),
            ]))

        let image = Self.visionTestImage()
        session.considerAppleLoginVisionImageForTesting(image)
        let exhausted = await waitUntil(timeout: .seconds(3)) {
            analysis.count == 3
        }
        XCTAssertTrue(exhausted)
        XCTAssertFalse(session.loginPasswordPromptPending)

        analysis.setDetected(true)
        session.considerAppleLoginVisionImageForTesting(
            image,
            source: "frame after bounded scan")
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertFalse(session.loginPasswordPromptPending)
        XCTAssertEqual(
            analysis.count,
            3,
            "Vision must not continue scanning newer frames indefinitely")
        session.disconnect()
    }

    @MainActor
    func testVisionPromptsAgainAfterExplicitDisconnectAndReconnect() async throws {
        let recorder = SuccessfulProviderRecorder()
        var configuration = VNCConfiguration(
            videoQualityMode: .standard,
            promptForLoginPasswordAtLoginWindow: true,
            reconnectionPolicy: VNCReconnectionPolicy(
                isEnabled: false,
                maximumAttempts: 0))
        configuration.transportProvider = { host, port in
            recorder.makeConnection(host: host, port: port)
        }
        let session = VNCSession(configuration: configuration)
        session.appleLoginVisionAnalysisOverrideForTesting = {
            AppleLoginTextAnalysis(
                isLoginScreen: true,
                recognizedLineCount: 1,
                evidence: "test login")
        }
        let credentials = VNCCredentials(
            host: "apple.test",
            port: 5900,
            password: "secret")

        try await session.connect(credentials: credentials)
        var connected = await waitUntil {
            recorder.createdConnections.count == 1
                && session.connectionState.isConnected
        }
        XCTAssertTrue(connected)
        let firstConnection = try XCTUnwrap(
            recorder.createdConnections.first)
        await firstConnection.enqueueServerBytes(
            Self.appleDisplayInfoFramebufferUpdate([
                AppleDisplayInfo(
                    displayIndex: 1,
                    originX: 0,
                    originY: 0,
                    width: 1024,
                    height: 768,
                    flags: 0),
            ]))
        session.considerAppleLoginVisionImageForTesting(Self.visionTestImage())
        var prompted = await waitUntil {
            session.loginPasswordPromptPending
        }
        XCTAssertTrue(prompted)
        XCTAssertTrue(session.consumeLoginPasswordPromptRequest())
        session.sendLoginPassword()

        session.disconnect()
        XCTAssertEqual(session.connectionState, .disconnected)

        try await session.connect(credentials: credentials)
        connected = await waitUntil {
            recorder.createdConnections.count == 2
                && session.connectionState.isConnected
        }
        XCTAssertTrue(connected)
        let secondConnection = try XCTUnwrap(
            recorder.createdConnections.last)
        await secondConnection.enqueueServerBytes(
            Self.appleDisplayInfoFramebufferUpdate([
                AppleDisplayInfo(
                    displayIndex: 1,
                    originX: 0,
                    originY: 0,
                    width: 1024,
                    height: 768,
                    flags: 0),
            ]))
        session.considerAppleLoginVisionImageForTesting(
            Self.visionTestImage(),
            source: "second connection")

        prompted = await waitUntil(timeout: .seconds(2)) {
            session.loginPasswordPromptPending
        }
        XCTAssertTrue(
            prompted,
            "A previous connection's delivery debounce must not suppress "
                + "the next connection's login prompt")
        session.disconnect()
    }

    @MainActor
    func testSessionTracksCurtainStateFromDisplayInfo2() async throws {
        let connection = SuccessfulRFBConnection(name: "apple-curtain")
        var configuration = VNCConfiguration(
            videoQualityMode: .standard,
            reconnectionPolicy: VNCReconnectionPolicy(
                isEnabled: false,
                maximumAttempts: 0))
        configuration.transportProvider = { _, _ in connection }
        let session = VNCSession(configuration: configuration)

        try await session.connect(credentials: VNCCredentials(
            host: "apple.test",
            port: 5900,
            password: "secret"))
        let connected = await waitUntil {
            session.connectionState.isConnected
        }
        XCTAssertTrue(connected)

        // Curtain is never offered until the server says so.
        XCTAssertFalse(session.supportsCurtainMode)
        session.setCurtainMode(true, message: "ignored")

        // Offered, and the session is still drawn on the remote console.
        await connection.enqueueServerBytes(
            Self.appleLoginFramebufferUpdate(screenFlags: 0x02 | 0x04))
        let offered = await waitUntil { session.supportsCurtainMode }
        XCTAssertTrue(offered)
        XCTAssertFalse(session.isCurtained)

        // The server reports the session has left the console.
        await connection.enqueueServerBytes(
            Self.appleLoginFramebufferUpdate(screenFlags: 0x02))
        let curtained = await waitUntil { session.isCurtained }
        XCTAssertTrue(curtained)
        XCTAssertFalse(session.curtainChangeFailed)

        session.disconnect()
        XCTAssertFalse(session.supportsCurtainMode)
        XCTAssertFalse(session.isCurtained)
    }

    @MainActor
    func testBusyReplyBufferedWithServerInitDuringModeSwitch() async throws {
        let recorder = SuccessfulProviderRecorder()
        var config = VNCConfiguration(
            videoQualityMode: .standard, displaySizingMode: .matchClient,
            reconnectionPolicy: VNCReconnectionPolicy(isEnabled: false, maximumAttempts: 0))
        config.datagramProvider = { _, _, _ in
            XCTFail("A busy Mac must not open a media socket")
            throw VNCProtocolError.connectionClosed
        }
        let busy = SuccessfulRFBConnection(name: "Busy Mac", version: .apple)
        await busy.enqueueServerBytes(Data([
            0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3, 0xf2, 0, 16,
            0, 3, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1
        ]))
        config.transportProvider = { host, port in
            let connection = recorder.makeConnection(host: host, port: port)
            return recorder.recorded.count == 2 ? busy : connection
        }
        let session = VNCSession(configuration: config)
        defer { session.disconnect() }
        try await session.connect(credentials: VNCCredentials(host: "mac.test", password: ""))
        let ready = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(ready)

        config.videoQualityMode = .adaptive
        XCTAssertTrue(session.reconnect(with: config))
        let recovered = await waitUntil {
            session.connectionState.isConnected && session.serverName == "attempt-3"
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(recorder.recorded.count, 3)
        XCTAssertEqual(session.configuration.videoQualityMode, .standard)
        XCTAssertEqual(session.configuration.displaySizingMode, .matchClient)
        XCTAssertNotNil(session.highPerformanceFallbackReason)
    }

    @MainActor
    func testDisconnectFromInitialStateOrPhaseObserverCancelsBeforeDial() async throws {
        let recorder = SuccessfulProviderRecorder()
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .standard,
            transportProvider: { recorder.makeConnection(host: $0, port: $1) }))
        defer { session.disconnect() }
        // Observe .connecting from both .idle and the previous .disconnected.
        enum Point: CaseIterable { case idle, disconnected, phase }
        for point in Point.allCases {
            XCTAssertEqual(session.connectionState, point == .idle ? .idle : .disconnected)
            withObservationTracking {
                if point == .phase {
                    _ = session.connectionPhaseDescription
                } else {
                    _ = session.connectionState
                }
            } onChange: { [weak session] in
                MainActor.assumeIsolated { session?.disconnect() }
            }
            do {
                try await session.connect(credentials: VNCCredentials(host: "initial.invalid", password: ""))
                XCTFail("Expected cancellation at \(point)")
            } catch is CancellationError {}
            XCTAssertEqual(session.connectionState, .disconnected, "\(point)")
            XCTAssertNil(session.connectionPhaseDescription, "\(point)")
            XCTAssertNil(session.connectingHostLabel, "\(point)")
            XCTAssertNil(session.activeTransport, "\(point)")
            XCTAssertTrue(recorder.recorded.isEmpty, "\(point)")
        }
    }

    @MainActor
    func testDisconnectWhileWaitingForRetirementSkipsProvider() async throws {
        let recorder = SuccessfulProviderRecorder()
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .standard,
            transportProvider: { recorder.makeConnection(host: $0, port: $1) }))
        let gate = ConnectionGate()
        defer { gate.release(); session.disconnect() }
        let credentials = VNCCredentials(host: "retire.invalid", password: "")
        try await session.connect(credentials: credentials)
        let connected = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(connected)
        let first = try XCTUnwrap(recorder.createdConnections.first)
        await first.pauseClose(at: gate)
        session.disconnect()
        let closing = await waitUntil { gate.isWaiting }
        XCTAssertTrue(closing)
        let dial = Task { try await session.connect(credentials: credentials) }
        let started = await waitUntil { session.connectionState == .connecting }
        XCTAssertTrue(started)
        session.disconnect()
        gate.release()
        do {
            try await dial.value
            XCTFail("Expected cancellation while waiting for the previous transport")
        } catch is CancellationError {}
        XCTAssertEqual(recorder.recorded.count, 1)
        XCTAssertEqual(session.connectionState, .disconnected)
        XCTAssertNil(session.activeTransport)
        XCTAssertNil(session.connectingHostLabel)
    }

    @MainActor
    func testCancellingDialWhileProviderIsSuspendedClosesConnectionWithoutFailure() async {
        let gate = ConnectionGate()
        let connection = SuccessfulRFBConnection(name: "cancelled")
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .standard,
            transportProvider: { _, _ in
                await gate.wait()
                return connection
            }))
        var states: [VNCConnectionState] = []
        _ = session.addConnectionStateObserver { states.append($0) }
        let dial = Task {
            try await session.connect(credentials: VNCCredentials(host: "cancel.invalid", password: ""))
        }
        let waiting = await waitUntil { gate.isWaiting }
        XCTAssertTrue(waiting)
        dial.cancel()
        gate.release()
        do {
            try await dial.value
            XCTFail("Expected the cancelled dial to throw")
        } catch {
            XCTAssertTrue(error is CancellationError, "Unexpected error: \(error)")
        }
        let closed = await connection.closed
        let dialed = await connection.dialed
        XCTAssertTrue(closed)
        XCTAssertFalse(dialed)
        XCTAssertEqual(states, [.connecting, .disconnecting, .disconnected])
        XCTAssertEqual(session.connectionState, .disconnected)
        XCTAssertNil(session.activeTransport)
        XCTAssertNil(session.connectingHostLabel)
        XCTAssertNil(session.connectionPhaseDescription)
        XCTAssertNil(session.lastError)
    }

    @MainActor
    func testCancellingStalledHandshakeClosesTransportAndUnblocksRead() async throws {
        let connection = SuccessfulRFBConnection(name: "silent")
        await connection.withholdServerGreeting()
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .standard, transportProvider: { _, _ in connection }))
        defer { session.disconnect() }
        var states: [VNCConnectionState] = []
        _ = session.addConnectionStateObserver { states.append($0) }
        var finished = false
        let dial = Task {
            defer { finished = true }
            try await session.connect(credentials: VNCCredentials(host: "silent.invalid", password: ""))
        }
        let reading = await waitUntil { await connection.hasPendingRead }
        XCTAssertTrue(reading)
        // No server bytes or gate release. Only closing the transport wakes
        // the checked continuation, just as it does for a stalled TCP read.
        dial.cancel()
        guard await waitUntil(condition: { finished }) else {
            return XCTFail("Cancelling the dial left the handshake read suspended")
        }
        do {
            try await dial.value
            XCTFail("The cancelled handshake succeeded")
        } catch is CancellationError {}
        let closed = await connection.closed
        XCTAssertTrue(closed)
        XCTAssertEqual(states, [.connecting, .disconnecting, .disconnected])
        XCTAssertNil(session.activeTransport)
        XCTAssertNil(session.connectingHostLabel)
        XCTAssertNil(session.connectionPhaseDescription)
        XCTAssertNil(session.lastError)
    }

    @MainActor
    func testCancelledHandshakeCannotPublishBufferedServerInit() async throws {
        let firstRead = ConnectionGate()
        let displayRequest = ConnectionGate()
        let connection = SuccessfulRFBConnection(
            name: "cancelled", version: .apple,
            appleCommands: [AppleServerCapabilities.displayConfigurationCommand])
        await connection.pauseHandshake(firstRead: firstRead, displayRequest: displayRequest)
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .standard, displaySizingMode: .matchClient,
            transportProvider: { _, _ in connection }))
        defer { firstRead.release(); displayRequest.release(); session.disconnect() }
        session.updateRemoteDisplaySize(viewSize: CGSize(width: 800, height: 600), displayScale: 1)
        var states: [VNCConnectionState] = []
        _ = session.addConnectionStateObserver { states.append($0) }
        let dial = Task {
            try await session.connect(credentials: VNCCredentials(host: "handshake.invalid", password: ""))
        }
        let reading = await waitUntil { firstRead.isWaiting }
        XCTAssertTrue(reading)
        let transport = try XCTUnwrap(session.activeTransport)
        await transport.setVirtualDisplayReleaseTiming(timeout: .milliseconds(20), wakeSettle: .zero)
        firstRead.release()
        // The transport emits ServerInit before this final Standard display
        // write. Cancel here so ServerInit is already buffered at cancellation.
        let writing = await waitUntil { displayRequest.isWaiting }
        XCTAssertTrue(writing)
        XCTAssertEqual(session.serverName, "")
        dial.cancel()
        displayRequest.release()
        do {
            try await dial.value
            XCTFail("The cancelled handshake succeeded")
        } catch is CancellationError {}
        XCTAssertEqual(states, [.connecting, .disconnecting, .disconnected])
        XCTAssertNil(session.activeTransport)
        XCTAssertNil(session.connectingHostLabel)
        XCTAssertNil(session.connectionPhaseDescription)
    }

    @MainActor
    func testCancelledHandshakeClearsCredentialsAfterTransportDisconnectEvent() async throws {
        let firstRead = ConnectionGate()
        let connection = SuccessfulRFBConnection(name: "cancelled")
        await connection.pauseHandshake(firstRead: firstRead)
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .standard, transportProvider: { _, _ in connection }))
        defer { firstRead.release() }
        let dial = Task {
            try await session.connect(credentials: VNCCredentials(host: "event-first.invalid", password: ""))
        }
        let reading = await waitUntil { firstRead.isWaiting }
        XCTAssertTrue(reading)
        let transport = try XCTUnwrap(session.activeTransport)
        // Deliver the disconnect first so the cancellation handler cannot
        // win the race and clean up the credentials before this event.
        await transport.disconnect()
        let ended = await waitUntil { session.connectionState == .disconnected && session.activeTransport == nil }
        XCTAssertTrue(ended)
        dial.cancel()
        firstRead.release()
        do {
            try await dial.value
            XCTFail("The cancelled handshake succeeded")
        } catch is CancellationError {}
        XCTAssertNil(session.connectingHostLabel)
        XCTAssertNil(session.connectionPhaseDescription)
        XCTAssertEqual(session.connectionState, .disconnected)
    }

    @MainActor
    func testLateProviderResultCannotReplaceOrFailNewConnection() async throws {
        for throwOnResume in [false, true] {
            let gate = ConnectionGate()
            let old = SuccessfulRFBConnection(name: "old")
            let replacement = SuccessfulRFBConnection(name: "replacement")
            let session = VNCSession(configuration: VNCConfiguration(
                videoQualityMode: .standard,
                transportProvider: { host, _ in
                    if host == "replacement.invalid" { return replacement }
                    await gate.wait()
                    if throwOnResume { throw VNCProtocolError.connectionClosed }
                    return old
                }))
            defer { gate.release(); session.disconnect() }
            let dial = Task {
                try await session.connect(credentials: VNCCredentials(host: "old.invalid", password: ""))
            }
            let waiting = await waitUntil { gate.isWaiting }
            XCTAssertTrue(waiting)
            session.disconnect()
            try await session.connect(credentials: VNCCredentials(host: "replacement.invalid", password: ""))
            let connected = await waitUntil { session.connectionState.isConnected }
            XCTAssertTrue(connected)
            let transport = try XCTUnwrap(session.activeTransport)
            gate.release()
            do {
                try await dial.value
                XCTFail("Expected cancellation of the retired dial")
            } catch is CancellationError {}
            if !throwOnResume {
                let closed = await old.closed
                let dialed = await old.dialed
                XCTAssertTrue(closed)
                XCTAssertFalse(dialed)
            }
            XCTAssertTrue(session.activeTransport === transport)
            XCTAssertEqual(session.connectionState, .connected)
            XCTAssertEqual(session.serverName, "replacement")
            XCTAssertEqual(session.connectingHostLabel, "replacement.invalid")
            XCTAssertNil(session.lastError)
        }
    }

    @MainActor
    func testDisconnectDuringSuspensionCleanupCancelsRejoin() async throws {
        let connection = SuccessfulRFBConnection(
            name: "Mac", version: .apple,
            appleCommands: [AppleServerCapabilities.displayConfigurationCommand])
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .standard, displaySizingMode: .matchClient,
            transportProvider: { _, _ in connection }))
        defer { session.disconnect() }
        session.updateRemoteDisplaySize(viewSize: CGSize(width: 800, height: 600), displayScale: 1)
        try await session.connect(credentials: VNCCredentials(host: "suspend.invalid", password: ""))
        let connected = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(connected)
        let transport = try XCTUnwrap(session.activeTransport)
        await transport.setVirtualDisplayReleaseTiming(timeout: .milliseconds(20), wakeSettle: .zero)
        let holdsDisplay = await transport.holdsStandardVirtualDisplay
        XCTAssertTrue(holdsDisplay)
        XCTAssertTrue(session.serverUsesAppleModifierConvention)
        var states: [VNCConnectionState] = []
        _ = session.addConnectionStateObserver { states.append($0) }
        withObservationTracking {
            _ = session.serverUsesAppleModifierConvention
        } onChange: { [weak session] in
            MainActor.assumeIsolated { session?.disconnect() }
        }
        await session.leaveStandardVirtualDisplayForSuspension()
        XCTAssertEqual(states, [.disconnecting, .disconnected])
        XCTAssertEqual(session.connectionState, .disconnected)
        XCTAssertNil(session.connectingHostLabel)
        XCTAssertNil(session.activeTransport)
        XCTAssertFalse(session.rejoinAfterSuspension())
        let closed = await connection.closed
        XCTAssertTrue(closed)
    }

    @MainActor
    func testDisconnectDuringServerInitKeepsTheSessionClosed() async throws {
        let commands = [
            AppleClipboardProtocol.packedScrapMessageType,
            AppleFileTransferProtocol.uploadRequestMessageType,
            AppleFileTransferProtocol.dragOutRequestMessageType,
            AppleFileTransferProtocol.dragMessageType,
            AppleFileTransferProtocol.fileCopyMessageType,
        ]
        enum CloseAt: CaseIterable {
            case never, clipboard, clipboardRequest, clipboardControl, clipboardContent
            case encryption, capabilities, modifiers, upload, download, serverName, connected
        }
        for point in CloseAt.allCases {
            let closeEarly = point != .never
            let connection = SuccessfulRFBConnection(
                name: "Mac", version: .apple, appleCommands: commands)
            let files: VNCFileTransferController
            var states: [VNCConnectionState] = []
            var clipboardNotifications = 0
            do {
                let session = VNCSession(configuration: VNCConfiguration(
                    videoQualityMode: .standard, transportProvider: { _, _ in connection }))
                files = session.fileTransfers
                _ = session.addConnectionStateObserver { [weak session] state in
                    states.append(state)
                    // Arm after .connecting so the next state write is .connected.
                    guard state == .connecting, let session else { return }
                    withObservationTracking {
                        switch point {
                        case .never, .clipboard: break
                        case .clipboardRequest: _ = session.supportsRemoteClipboardRequest
                        case .clipboardControl: _ = session.supportsRemoteSharedClipboardControl
                        case .clipboardContent: _ = session.clipboardContentSupport
                        case .encryption: _ = session.negotiatedContentEncryption
                        case .capabilities: _ = session.serverCapabilities
                        case .modifiers: _ = session.serverUsesAppleModifierConvention
                        case .upload: _ = files.canUpload
                        case .download: _ = files.canDownload
                        case .serverName: _ = session.serverName
                        case .connected: _ = session.connectionState
                        }
                    } onChange: { [weak session] in
                        MainActor.assumeIsolated { session?.disconnect() }
                    }
                }
                _ = session.addClipboardCapabilityObserver { [weak session] in
                    clipboardNotifications += 1
                    if point == .clipboard { session?.disconnect() }
                }
                do {
                    try await session.connect(credentials: VNCCredentials(host: "test.invalid", password: ""))
                } catch is CancellationError where closeEarly {}
                let reachedState = await waitUntil {
                    states.contains(.connected) || session.connectionState == .disconnected
                }
                XCTAssertTrue(reachedState, "\(point)")
                if closeEarly {
                    XCTAssertEqual(session.connectionState, .disconnected, "\(point)")
                } else {
                    XCTAssertTrue(session.supportsRemoteClipboardRequest)
                    XCTAssertTrue(session.supportsRemoteSharedClipboardControl)
                    XCTAssertEqual(session.clipboardContentSupport, .all)
                    XCTAssertNotNil(session.negotiatedContentEncryption)
                    XCTAssertNotNil(session.serverCapabilities)
                    XCTAssertTrue(session.serverUsesAppleModifierConvention)
                    XCTAssertTrue(files.canUpload)
                    XCTAssertTrue(files.canDownload)
                    session.disconnect()
                }
                XCTAssertNil(session.activeTransport, "\(point)")
                XCTAssertFalse(session.supportsRemoteClipboardRequest, "\(point)")
                XCTAssertFalse(session.supportsRemoteSharedClipboardControl, "\(point)")
                XCTAssertEqual(session.clipboardContentSupport, .plainText, "\(point)")
                XCTAssertNil(session.negotiatedContentEncryption, "\(point)")
                XCTAssertNil(session.serverCapabilities, "\(point)")
                XCTAssertFalse(session.serverUsesAppleModifierConvention, "\(point)")
            }
            // Wait for the session to be released before checking the transfer flags.
            let finished = await waitUntil { files.session == nil }
            XCTAssertTrue(finished, "\(point)")
            let expected: [VNCConnectionState] = closeEarly
                ? [.connecting, .disconnecting, .disconnected]
                : [.connecting, .connected, .disconnecting, .disconnected]
            XCTAssertEqual(states, expected, "\(point)")
            let beforeClipboardNotice = [.clipboardRequest, .clipboardControl, .clipboardContent].contains(point)
            XCTAssertEqual(clipboardNotifications, beforeClipboardNotice ? 0 : 1, "\(point)")
            XCTAssertFalse(files.canUpload, "\(point)")
            XCTAssertFalse(files.canDownload, "\(point)")
        }
    }

    @MainActor
    func testDisconnectWhileClearingErrorStopsManualRetryBeforeDial() async throws {
        let recorder = SuccessfulProviderRecorder()
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .standard,
            transportProvider: { recorder.makeConnection(host: $0, port: $1) }))
        defer { session.disconnect() }
        session.connectionState = .failed("Connection closed")
        session.lastError = .connectionClosed
        withObservationTracking {
            _ = session.lastError
        } onChange: { [weak session] in
            MainActor.assumeIsolated { session?.disconnect() }
        }
        do {
            try await session.connect(credentials: VNCCredentials(host: "retry.invalid", password: ""))
            XCTFail("Expected the observer to cancel the retry")
        } catch is CancellationError {}
        XCTAssertTrue(recorder.recorded.isEmpty)
        XCTAssertNil(session.connectingHostLabel)
        XCTAssertNil(session.activeTransport)
        XCTAssertEqual(session.connectionState, .disconnected)
    }

    @MainActor
    func testDisconnectWhileClearingErrorDuringAutomaticReconnect() async throws {
        let recorder = SuccessfulProviderRecorder()
        let configuration = VNCConfiguration(
            videoQualityMode: .standard,
            reconnectionPolicy: VNCReconnectionPolicy(initialDelay: 0, jitter: 0),
            transportProvider: { recorder.makeConnection(host: $0, port: $1) })
        let session = VNCSession(configuration: configuration)
        defer { session.disconnect() }
        var states: [VNCConnectionState] = []
        _ = session.addConnectionStateObserver { [weak session] state in
            states.append(state)
            guard case .reconnecting = state, let session else { return }
            XCTAssertNotNil(session.lastError)
            withObservationTracking {
                _ = session.lastError
            } onChange: { [weak session] in
                MainActor.assumeIsolated { session?.disconnect() }
            }
        }

        let credentials = VNCCredentials(host: "retry.invalid", password: "")
        try await session.connect(credentials: credentials)
        let connected = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(connected)
        let first = try XCTUnwrap(recorder.createdConnections.first)
        await first.close()
        let ended = await waitUntil { states.contains(.disconnected) }
        XCTAssertTrue(ended)
        XCTAssertEqual(recorder.recorded.count, 2)
        XCTAssertEqual(states, [.connecting, .connected, .reconnecting(attempt: 1, delay: 0),
                                .disconnecting, .disconnected])
        XCTAssertEqual(session.connectionState, .disconnected)
        XCTAssertNil(session.activeTransport)

        try await session.connect(credentials: credentials)
        let reused = await waitUntil { session.connectionState.isConnected }
        XCTAssertTrue(reused)
        XCTAssertEqual(session.serverName, "attempt-3")
    }

    @MainActor
    func testReconnectAppliesConfigurationAndRetainsActiveCredentials() async throws {
        let recorder = SuccessfulProviderRecorder()
        var configuration = VNCConfiguration(
            videoQualityMode: .fullQuality,
            reconnectionPolicy: VNCReconnectionPolicy(
                isEnabled: false,
                maximumAttempts: 0))
        configuration.transportProvider = { host, port in
            recorder.makeConnection(host: host, port: port)
        }

        let session = VNCSession(configuration: configuration)
        try await session.connect(credentials: VNCCredentials(
            host: "vnc.internal",
            port: 5901,
            password: "secret"))
        let initiallyConnected = await waitUntil {
            session.connectionState.isConnected
        }
        XCTAssertTrue(initiallyConnected)

        // Model the negotiated state left by the High Performance transport
        // that the HUD is replacing with Standard mode.
        session.isHighPerformanceMode = true

        var replacement = session.configuration
        replacement.videoQualityMode = .standard
        XCTAssertTrue(session.reconnect(with: replacement))
        XCTAssertFalse(session.reconnect(with: replacement))

        let reconnected = await waitUntil {
            recorder.recorded.count == 2 && session.connectionState.isConnected
        }
        XCTAssertTrue(reconnected)
        XCTAssertEqual(session.configuration.videoQualityMode, .standard)
        XCTAssertFalse(session.isHighPerformanceMode)
        XCTAssertEqual(recorder.recorded.map(\.host), ["vnc.internal", "vnc.internal"])
        XCTAssertEqual(recorder.recorded.map(\.port), [5901, 5901])

        session.disconnect()
    }

    @MainActor
    func testStandardPictureInPictureKeepsDecodingDuringPresentationSuspension() async throws {
        let connection = SuccessfulRFBConnection(name: "PiP", width: 16, height: 8)
        var configuration = VNCConfiguration(videoQualityMode: .standard)
        configuration.transportProvider = { _, _ in connection }
        let session = VNCSession(configuration: configuration)
        try await session.connect(credentials: VNCCredentials(host: "pip.test", port: 5900, password: ""))
        defer { session.disconnect() }
        await connection.enqueueServerBytes(Self.rawFramebufferUpdate(
            x: 0, y: 0, width: 16, height: 8, byte: 0))
        let ready = await waitUntil { session.isPresentingPicture }
        XCTAssertTrue(ready)
        let inline = try XCTUnwrap(session.currentImage)
        session.suspendsDisplayPresentation = true
        let disabled = await session.nextPictureInPictureImage()
        XCTAssertNil(disabled)
        session.isPictureInPictureActive = true
        let first = await session.nextPictureInPictureImage()
        XCTAssertEqual(try redComponent(first, x: 1, y: 1), 0)
        let unchanged = await session.nextPictureInPictureImage()
        XCTAssertNil(unchanged)

        await connection.enqueueServerBytes(Self.rawFramebufferUpdate(
            x: 0, y: 0, width: 8, height: 8, byte: 255))
        var updated: CIImage?
        for _ in 0..<100 {
            updated = await session.nextPictureInPictureImage()
            if updated != nil { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(try redComponent(updated, x: 1, y: 1), 255)
        XCTAssertEqual(try redComponent(updated, x: 12, y: 1), 0)
        XCTAssertTrue(session.currentImage === inline)

        // A display selection alone must refresh a static desktop, and the
        // unselected monitor must never appear in the preview.
        let left = AppleDisplayInfo(
            displayIndex: 1, originX: 0, originY: 0, width: 8, height: 8, flags: 0)
        let right = AppleDisplayInfo(
            displayIndex: 2, originX: 8, originY: 0, width: 8, height: 8, flags: 0)
        await session.updateRemoteDisplayRegions([right, left])
        let selected = await session.nextPictureInPictureImage()
        XCTAssertEqual(selected?.extent.size, CGSize(width: 8, height: 8))
        XCTAssertEqual(try redComponent(selected, x: 1, y: 1), 0)
        await session.updateRemoteDisplayRegions([left, right])
        let switched = await session.nextPictureInPictureImage()
        XCTAssertEqual(switched?.extent.size, CGSize(width: 8, height: 8))
        XCTAssertEqual(try redComponent(switched, x: 1, y: 1), 255)

        session.isPictureInPictureActive = false
        session.reconcileDisplayPresentation()
        let resumed = await waitUntil { session.currentImage !== inline }
        XCTAssertTrue(resumed)
        XCTAssertTrue(session.connectionState.isConnected)
    }

    @MainActor
    func testHighPerformancePictureInPictureStitchesChangedBandsWithoutInlineCommits() async throws {
        let session = VNCSession(configuration: VNCConfiguration(videoQualityMode: .adaptive))
        session.isHighPerformanceMode = true
        session.connectionState = .connected
        let renderer = session.videoBandRenderer
        renderer.setScreenSize(width: 16, height: 8)
        func band(_ color: CIColor) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 16, 4, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CIContext().render(CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 4)),
                               to: pixels)
            return pixels
        }
        renderer.setBands([1: try band(.black), 2: try band(.white)])
        let commits = renderer.frameCommitCount
        session.suspendsDisplayPresentation = true
        session.isPictureInPictureActive = true
        let initial = await session.nextPictureInPictureImage()
        XCTAssertEqual(try redComponent(initial, x: 1, y: 6), 0)
        XCTAssertEqual(try redComponent(initial, x: 1, y: 1), 255)
        renderer.setBands([1: try band(.white)])
        let changed = await session.nextPictureInPictureImage()
        XCTAssertEqual(try redComponent(changed, x: 1, y: 6), 255)
        XCTAssertEqual(try redComponent(changed, x: 1, y: 1), 255)
        let unchanged = await session.nextPictureInPictureImage()
        XCTAssertNil(unchanged)
        XCTAssertEqual(renderer.frameCommitCount, commits)
        session.isPictureInPictureActive = false
        session.isPictureInPictureActive = true
        let restarted = await session.nextPictureInPictureImage()
        XCTAssertNotNil(restarted, "Restarting on a static screen needs an initial frame")
        session.isPictureInPictureActive = false
        session.reconcileDisplayPresentation()
        XCTAssertEqual(renderer.frameCommitCount, commits + 1)
    }

    private func redComponent(_ image: CIImage?, x: Int, y: Int) throws -> UInt8 {
        let frame = try XCTUnwrap(image)
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext(options: [.useSoftwareRenderer: true]).render(
            frame, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: x, y: y, width: 1, height: 1),
            format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        return pixel[0]
    }

    @MainActor
    func testReconnectWaitsForReplacementInitialFramebufferCoverage() async throws {
        let width: UInt16 = 16
        let height: UInt16 = 8
        let recorder = SuccessfulProviderRecorder(
            width: width,
            height: height,
            recordsFramebufferUpdateRequests: true)
        var configuration = VNCConfiguration(
            videoQualityMode: .standard,
            targetFrameRate: 1,
            reconnectionPolicy: VNCReconnectionPolicy(
                isEnabled: false,
                maximumAttempts: 0))
        configuration.transportProvider = { host, port in
            recorder.makeConnection(host: host, port: port)
        }

        let session = VNCSession(configuration: configuration)
        try await session.connect(credentials: VNCCredentials(
            host: "frame-generation.test",
            port: 5900,
            password: ""))
        var completed = await waitUntil {
            session.connectionState.isConnected
        }
        XCTAssertTrue(completed)
        let firstConnection = try XCTUnwrap(
            recorder.createdConnections.first)

        var requestCount = await firstConnection
            .framebufferUpdateRequestCount()
        await firstConnection.enqueueServerBytes(
            Self.dctQuantizationFramebufferUpdate())
        completed = await waitForFramebufferRequest(
            after: requestCount,
            on: firstConnection)
        XCTAssertTrue(completed)
        XCTAssertNil(session.currentImage)

        requestCount = await firstConnection.framebufferUpdateRequestCount()
        await firstConnection.enqueueServerBytes(Self.rawFramebufferUpdate(
            x: 0, y: 0,
            width: width, height: height,
            byte: 0x33))
        completed = await waitForFramebufferRequest(
            after: requestCount,
            on: firstConnection)
        XCTAssertTrue(completed)
        completed = await waitUntil { session.currentImage != nil }
        XCTAssertTrue(completed)
        let firstImage = try XCTUnwrap(session.currentImage)

        // Leave a cadence-delayed snapshot owned by the first connection.
        // It must be cancelled or generation-rejected after the reconnect.
        requestCount = await firstConnection.framebufferUpdateRequestCount()
        await firstConnection.enqueueServerBytes(Self.rawFramebufferUpdate(
            x: 0, y: 0,
            width: width, height: height,
            byte: 0x44))
        completed = await waitForFramebufferRequest(
            after: requestCount,
            on: firstConnection)
        XCTAssertTrue(completed)

        XCTAssertTrue(session.reconnect(with: session.configuration))
        completed = await waitUntil {
            recorder.createdConnections.count == 2
                && session.connectionState.isConnected
        }
        XCTAssertTrue(completed)
        let secondConnection = try XCTUnwrap(
            recorder.createdConnections.last)
        XCTAssertTrue(session.currentImage === firstImage)

        // A replacement renderer exists after ServerInit, but no pixels from
        // its generation do. Neither explicit reconciliation nor the
        // suspension edge may snapshot its zero-filled framebuffer.
        session.reconcileDisplayPresentation()
        session.suspendsDisplayPresentation = true
        session.suspendsDisplayPresentation = false
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(session.currentImage === firstImage)

        requestCount = await secondConnection.framebufferUpdateRequestCount()
        await secondConnection.enqueueServerBytes(
            Self.dctQuantizationFramebufferUpdate())
        completed = await waitForFramebufferRequest(
            after: requestCount,
            on: secondConnection)
        XCTAssertTrue(completed)

        // Half of the replacement base must neither satisfy the fresh gate nor
        // let the old connection's delayed snapshot publish the new buffer.
        requestCount = await secondConnection.framebufferUpdateRequestCount()
        await secondConnection.enqueueServerBytes(Self.rawFramebufferUpdate(
            x: 0, y: 0,
            width: width / 2, height: height,
            byte: 0x66))
        completed = await waitForFramebufferRequest(
            after: requestCount,
            on: secondConnection)
        XCTAssertTrue(completed)
        session.reconcileDisplayPresentation()
        session.suspendsDisplayPresentation = true
        session.suspendsDisplayPresentation = false
        try? await Task.sleep(for: .milliseconds(1_100))
        XCTAssertTrue(session.currentImage === firstImage)

        requestCount = await secondConnection.framebufferUpdateRequestCount()
        await secondConnection.enqueueServerBytes(Self.rawFramebufferUpdate(
            x: width / 2, y: 0,
            width: width / 2, height: height,
            byte: 0x77))
        completed = await waitForFramebufferRequest(
            after: requestCount,
            on: secondConnection)
        XCTAssertTrue(completed)
        completed = await waitUntil {
            guard let image = session.currentImage else { return false }
            return image !== firstImage
        }
        XCTAssertTrue(completed)

        session.disconnect()
    }

    private static func appleLoginFramebufferUpdate(
        screenFlags: UInt32
    ) -> Data {
        var payload = Data(repeating: 0, count: 20)
        payload[0] = 0
        payload[1] = 18
        payload[2] = 0
        payload[3] = 5
        payload[16] = UInt8((screenFlags >> 24) & 0xff)
        payload[17] = UInt8((screenFlags >> 16) & 0xff)
        payload[18] = UInt8((screenFlags >> 8) & 0xff)
        payload[19] = UInt8(screenFlags & 0xff)

        var update = Data([0, 0, 0, 1])
        update.append(contentsOf: [
            0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 4, 81,
        ])
        update.append(payload)
        return update
    }

    private static func appleDisplayInfoFramebufferUpdate(
        _ displays: [AppleDisplayInfo]
    ) -> Data {
        var update = Data([
            0, 0,
            UInt8((displays.count >> 8) & 0xff),
            UInt8(displays.count & 0xff),
        ])
        for display in displays {
            update.append(rectangleHeader(
                x: 0, y: 0, width: 0, height: 0,
                encoding: Encoding.serverDisplayInfo.rawValue))
            for value in [
                display.displayIndex,
                UInt32(bitPattern: display.originX),
                UInt32(bitPattern: display.originY),
                display.width,
                display.height,
                display.flags,
            ] {
                update.append(contentsOf: bigEndianBytes(value))
            }
        }
        return update
    }

    private static func cursorFramebufferUpdate() -> Data {
        var update = Data([0, 0, 0, 1])
        update.append(rectangleHeader(
            x: 0, y: 0, width: 1, height: 1,
            encoding: Encoding.cursor.rawValue))
        update.append(contentsOf: [0x00, 0x00, 0xff, 0xff, 0x80])
        return update
    }

    private static func dctQuantizationFramebufferUpdate() -> Data {
        var update = Data([0, 0, 0, 1])
        update.append(rectangleHeader(
            x: 0, y: 0, width: 0, height: 0,
            encoding: Encoding.appleMultiVariantScreenshare.rawValue))
        update.append(contentsOf: [0, 0, 0, 129, 2])
        update.append(Data(repeating: 0, count: 128))
        return update
    }

    private static func desktopSizeFramebufferUpdate(
        width: UInt16,
        height: UInt16
    ) -> Data {
        var update = Data([0, 0, 0, 1])
        update.append(rectangleHeader(
            x: 0, y: 0, width: width, height: height,
            encoding: Encoding.desktopSize.rawValue))
        return update
    }

    private static func rawFramebufferUpdate(
        x: UInt16,
        y: UInt16,
        width: UInt16,
        height: UInt16,
        byte: UInt8
    ) -> Data {
        var update = Data([0, 0, 0, 1])
        update.append(rectangleHeader(
            x: x, y: y, width: width, height: height,
            encoding: Encoding.raw.rawValue))
        update.append(Data(
            repeating: byte,
            count: Int(width) * Int(height) * 4))
        return update
    }

    private static func emptyZlibFramebufferUpdate(
        rectangleCount: UInt16
    ) -> Data {
        var update = Data([0, 0])
        update.append(contentsOf: bigEndianBytes(rectangleCount))
        for _ in 0..<rectangleCount {
            update.append(rectangleHeader(
                x: 0, y: 0, width: 1, height: 1,
                encoding: Encoding.zlib.rawValue))
            // A zero compressed-length is sufficient for transport framing;
            // no inflater sees it because geometry is deliberately absent.
            update.append(contentsOf: [0, 0, 0, 0])
        }
        return update
    }

    private static func rectangleHeader(
        x: UInt16,
        y: UInt16,
        width: UInt16,
        height: UInt16,
        encoding: Int32
    ) -> Data {
        let rawEncoding = UInt32(bitPattern: encoding)
        return Data([
            UInt8(x >> 8), UInt8(x & 0xff),
            UInt8(y >> 8), UInt8(y & 0xff),
            UInt8(width >> 8), UInt8(width & 0xff),
            UInt8(height >> 8), UInt8(height & 0xff),
            UInt8((rawEncoding >> 24) & 0xff),
            UInt8((rawEncoding >> 16) & 0xff),
            UInt8((rawEncoding >> 8) & 0xff),
            UInt8(rawEncoding & 0xff),
        ])
    }

    private static func bigEndianBytes<T: FixedWidthInteger>(
        _ value: T
    ) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }

    private static func visionTestImage() -> CGImage {
        let bytes = Data([0, 0, 0, 0])
        let provider = CGDataProvider(data: bytes as CFData)!
        return CGImage(
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent)!
    }

    @MainActor
    func testReconnectRejectsIdleSessionWithoutChangingConfiguration() {
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .standard))
        var replacement = session.configuration
        replacement.videoQualityMode = .fullQuality

        XCTAssertFalse(session.reconnect(with: replacement))
        XCTAssertEqual(session.configuration.videoQualityMode, .standard)
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @MainActor () async -> Bool
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await condition()
    }

    @MainActor
    private func waitForFramebufferRequest(
        after previousCount: Int,
        on connection: SuccessfulRFBConnection,
        timeout: Duration = .seconds(2)
    ) async -> Bool {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if await connection.framebufferUpdateRequestCount()
                > previousCount {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return await connection.framebufferUpdateRequestCount()
            > previousCount
    }
}
