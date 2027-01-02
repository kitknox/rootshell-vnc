import Foundation
import RFBProtocol
import Security
import Synchronization

/// Login-window and console state published by Apple's DisplayInfo2 extension.
public struct AppleRemoteSessionState: Sendable, Equatable {
    /// The macOS Login Window is the active server session.
    public let loginWindowActive: Bool

    /// The server is showing the Login Window as a lock screen.
    public let loginWindowLockScreenActive: Bool

    /// The server will accept curtain mode commands. This tracks the remote
    /// account's rights and console state, so it can change mid-session.
    public let curtainToggleAvailable: Bool

    /// The remote session is being drawn on the Mac's physical display.
    public let onConsole: Bool

    /// Whether the remote Mac is currently waiting at either login surface.
    public var requiresLogin: Bool {
        loginWindowActive || loginWindowLockScreenActive
    }

    /// Curtain mode is active: the session left the console, so the Mac's own
    /// display shows a lock screen instead of this session's content.
    public var curtained: Bool {
        !onConsole
    }

    public init(
        loginWindowActive: Bool,
        loginWindowLockScreenActive: Bool,
        curtainToggleAvailable: Bool = false,
        onConsole: Bool = true
    ) {
        self.loginWindowActive = loginWindowActive
        self.loginWindowLockScreenActive = loginWindowLockScreenActive
        self.curtainToggleAvailable = curtainToggleAvailable
        self.onConsole = onConsole
    }
}

/// One RTCP Sender Report mapping a remote RTP source onto the server's shared
/// NTP media clock. Audio and video use different RTP epochs and rates; this
/// mapping is the common clock needed for synchronized presentation.
public struct AppleMediaSenderClockMapping: Sendable, Equatable {
    public let remoteSSRC: UInt32
    public let ntpTimestamp: UInt64
    public let rtpTimestamp: UInt32

    public init(
        remoteSSRC: UInt32,
        ntpTimestamp: UInt64,
        rtpTimestamp: UInt32
    ) {
        self.remoteSSRC = remoteSSRC
        self.ntpTimestamp = ntpTimestamp
        self.rtpTimestamp = rtpTimestamp
    }
}

/// Decode the session-wide flags in Apple's DisplayInfo2 (encoding 1105).
/// The RFB payload includes a two-byte length prefix, so the structure's
/// version and screen-flags fields begin at byte offsets 2 and 16.
struct AppleDisplayInfo2SessionMetadata: Equatable {
    let version: UInt16
    let screenFlagsBigEndian: UInt32
    let screenFlagsLittleEndian: UInt32
    let hasLengthPrefix: Bool

    var state: AppleRemoteSessionState {
        // DisplayInfo2's geometry fields are network ordered, but macOS
        // releases have emitted screenFlags in both byte orders. Since this is
        // a bitset whose defined values occupy the low byte, checking both
        // interpretations is unambiguous and avoids rejecting either form.
        let flags = screenFlagsBigEndian | screenFlagsLittleEndian
        return AppleRemoteSessionState(
            loginWindowActive: flags & 0x10 != 0,
            loginWindowLockScreenActive: flags & 0x08 != 0,
            curtainToggleAvailable: flags & 0x02 != 0,
            onConsole: flags & 0x04 != 0)
    }
}

func appleDisplayInfo2SessionMetadata(
    _ payload: Data
) -> AppleDisplayInfo2SessionMetadata? {
    guard payload.count >= 18 else { return nil }
    let start = payload.startIndex
    func uint16BE(at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= payload.count else { return nil }
        return UInt16(payload[start + offset]) << 8
            | UInt16(payload[start + offset + 1])
    }
    func uint16LE(at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= payload.count else { return nil }
        return UInt16(payload[start + offset])
            | UInt16(payload[start + offset + 1]) << 8
    }
    func uint32BE(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= payload.count else { return nil }
        return UInt32(payload[start + offset]) << 24
            | UInt32(payload[start + offset + 1]) << 16
            | UInt32(payload[start + offset + 2]) << 8
            | UInt32(payload[start + offset + 3])
    }
    func uint32LE(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= payload.count else { return nil }
        return UInt32(payload[start + offset])
            | UInt32(payload[start + offset + 1]) << 8
            | UInt32(payload[start + offset + 2]) << 16
            | UInt32(payload[start + offset + 3]) << 24
    }
    func version(at offset: Int) -> UInt16? {
        if let value = uint16BE(at: offset), (4...16).contains(value) {
            return value
        }
        if let value = uint16LE(at: offset), (4...16).contains(value) {
            return value
        }
        return nil
    }

    let header: (version: UInt16, flagsOffset: Int, prefixed: Bool)
    if let value = version(at: 2), payload.count >= 20 {
        header = (value, 16, true)
    } else if let value = version(at: 0) {
        header = (value, 14, false)
    } else {
        return nil
    }
    guard let flagsBE = uint32BE(at: header.flagsOffset),
          let flagsLE = uint32LE(at: header.flagsOffset) else { return nil }
    return AppleDisplayInfo2SessionMetadata(
        version: header.version,
        screenFlagsBigEndian: flagsBE,
        screenFlagsLittleEndian: flagsLE,
        hasLengthPrefix: header.prefixed)
}

func appleDisplayInfo2RemoteSessionState(
    _ payload: Data
) -> AppleRemoteSessionState? {
    appleDisplayInfo2SessionMetadata(payload)?.state
}

/// Decode the stable display records in Apple's DisplayInfo2 (encoding 1105).
/// The payload includes its two-byte length prefix. Version 5 stores the
/// display count at byte 20 and places each 56-byte record's UInt32 display ID
/// at byte 38. Rectangles are `(minY, minX, maxY, maxX)`; the second rectangle
/// is in framebuffer pixels and is therefore used for rendering and input.
func appleDisplayInfo2Records(_ payload: Data) -> [AppleDisplayInfo] {
    guard payload.count >= 40 else { return [] }
    let start = payload.startIndex
    func uint16(at offset: Int) -> UInt16 {
        UInt16(payload[start + offset]) << 8
            | UInt16(payload[start + offset + 1])
    }
    func uint32(at offset: Int) -> UInt32 {
        UInt32(payload[start + offset]) << 24
            | UInt32(payload[start + offset + 1]) << 16
            | UInt32(payload[start + offset + 2]) << 8
            | UInt32(payload[start + offset + 3])
    }
    // The Mac lists up to 25 active displays today. The payload bounds the
    // count, so a larger list is read without a fixed limit.
    let count = min(Int(uint16(at: 20)), (payload.count - 22 + 55) / 56)
    guard count > 0 else { return [] }

    return (0..<count).compactMap { index in
        // The two-byte payload length precedes a 20-byte desktop header.
        // Each 56-byte display record stores its UInt32 display ID at +16
        // and its absolute pixel bounds at +28.
        let recordOffset = 22 + index * 56
        let boundsOffset = recordOffset + 28
        guard recordOffset + 39 < payload.count else { return nil }
        let id = uint32(at: recordOffset + 16)
        let minY = Int(uint16(at: boundsOffset))
        let minX = Int(uint16(at: boundsOffset + 2))
        let maxY = Int(uint16(at: boundsOffset + 4))
        let maxX = Int(uint16(at: boundsOffset + 6))
        guard maxX > minX, maxY > minY else { return nil }
        let flags = uint32(at: recordOffset + 36)
        return AppleDisplayInfo(
            displayIndex: id,
            originX: Int32(minX),
            originY: Int32(minY),
            width: UInt32(maxX - minX),
            height: UInt32(maxY - minY),
            flags: flags)
    }
}

/// Events emitted by the transport session for consumption by the UI layer.
public enum SessionEvent: Sendable {
    /// The connection state has changed.
    case stateChanged(ConnectionState)

    /// A framebuffer update with rectangle headers and associated pixel data.
    case framebufferUpdate([(FramebufferRect, Data)])

    /// The server rang the bell.
    case bell

    /// The server's clipboard changed.
    case clipboardContent(ClipboardContent)
    /// Identifies an ordinary get. For a change notice the viewer queues the fetch with its input.
    case appleClipboardRequestStarted(id: UInt32, changeNotice: Bool)
    /// A complete packed reply. Nil means there was no usable representation.
    case appleClipboardReply(UInt32, ClipboardContent?)

    /// ExtendedClipboard caps arrived, changing ``TransportSession/clipboardContentSupport``
    /// and the remote-clipboard request flags.
    case clipboardCapabilitiesChanged

    /// The handshake completed and the server sent its init message.
    case serverInit(ServerInit)

    /// A protocol error occurred.
    case error(VNCProtocolError)

    /// Apple encryption info pseudo-encoding received.
    case encryptionInfo(AppleEncryptionInfo)

    /// A Standard session switched the whole control stream to encryption:
    /// every update after the one that carried the key is encrypted, and
    /// `handshakeInfo.contentEncryption` now reports it.
    case standardStreamEncrypted

    /// The Mac closed the separate session this connection
    /// logged in to, as it does when that session logs out.
    case appleSeparateSessionEnded

    /// The user at the Mac explicitly disconnected this viewer.
    case appleUserClosedConnection

    /// Apple display info pseudo-encoding received.
    case displayInfo(AppleDisplayInfo)

    /// One complete Apple display-layout snapshot. Classic ServerDisplayInfo
    /// records are accumulated for the enclosing framebuffer update first.
    case appleDisplayLayout([AppleDisplayInfo])

    /// A one-display Standard session now shows this Apple display. Comes
    /// before the update that resizes to it and before the layout event of
    /// the same update.
    case appleActiveDisplay(UInt32)

    /// Apple Login Window and lock-screen state changed.
    case appleRemoteSessionState(AppleRemoteSessionState)

    /// Standard RFB multi-screen layout received.
    case desktopLayout(ExtendedDesktopSizePayload)

    /// Apple media stream offer pseudo-encoding received.
    case mediaStreamOffer(AppleMediaStreamOffer)

    /// A UDP datagram from Apple's accelerated media stream path.
    case udpDatagram(Data)

    /// An RTP-shaped packet recovered from Apple's TCP media stream fallback.
    case appleMediaRTPPacket(Data)

    /// The Apple media UDP receive socket was opened.
    case appleMediaUDPStarted(localPort: UInt16)

    /// The Mac already has a High Performance viewer. A lower bitrate
    /// cannot free the slot, so the viewer should use Standard directly.
    case appleMediaInUse

    /// High Performance media is failing on this path; the control channel
    /// is still healthy. Sustained loss repeats every two lossy windows.
    case appleMediaUnavailable(reason: String)

    /// A TCP control stream chunk observed after accepting Apple's media stream.
    case appleMediaControlRecord(encryptedLength: Int, encryptedPrefix: Data, plaintextPrefix: Data?, decryptError: String?)

    /// An upload drag was dropped into this folder on the Mac.
    case appleUploadRequest(AppleFileTransferProtocol.UploadRequest)

    /// The files being dragged on the Mac, after a drag-out request.
    case appleDragOutReply(AppleFileTransferProtocol.DragOutReply)

    /// One file-transfer stream message.
    case appleFileCopy(AppleFileTransferProtocol.ServerMessage)

    /// The connection was closed.
    case disconnected
}

/// How a client-sized remote display request was handled by the transport.
public enum RemoteDisplayResizeDisposition: Sendable, Equatable {
    /// Apple's negotiated virtual-display command was sent.
    case appleVirtualDisplay
    /// Standard RFB SetDesktopSize was sent after capability announcement.
    case standardSetDesktopSize
    /// The request is retained until the server announces support.
    case waitingForServerSupport
}

private struct PendingRemoteDisplaySize: Sendable, Equatable {
    let pixelWidth: UInt16
    let pixelHeight: UInt16
    let pointWidth: UInt16
    let pointHeight: UInt16
    /// HDR virtual display (mode flag 0x1). A change of this value alone is a
    /// new request, so turning HDR on or off reuses the resize queueing.
    var hdr = false
}

/// Resolve the number of Apple media receiver streams without ever asking for
/// a display the server did not offer. Kept outside the actor so the negotiation
/// rule can be verified without a live VNC server.
func selectedAppleMediaDisplayCount(
    offered: Int?,
    requested: Int
) -> Int {
    min(max(1, offered ?? 1), min(2, max(1, requested)))
}

/// A basic key or pointer message eligible for single-write batching.
public enum ClientInputEvent: Sendable, Equatable {
    case key(downFlag: Bool, key: UInt32)
    case pointer(buttonMask: UInt8, x: UInt16, y: UInt16)
}

/// An actor that manages the full lifecycle of a VNC connection.
///
/// `TransportSession` owns an ``RFBConnection`` for network I/O (a direct
/// `TCPConnection` by default, or a host-injected tunnel), a
/// `ConnectionStateMachine` for protocol logic, and drives the RFB handshake
/// by reading from the connection, feeding events to the state machine, and
/// executing the resulting actions.
///
/// Consumers observe the session through the `events` `AsyncStream`.
/// Opens a connected datagram socket to `host:remotePort` from `localPort`.
/// The returned descriptor is owned and closed by the media channel.
public typealias AppleMediaDatagramProvider =
    @Sendable (_ host: String, _ remotePort: UInt16, _ localPort: UInt16) async throws -> Int32

public actor TransportSession {

    // MARK: - Properties

    private let tcp: any RFBConnection
    /// Whether the connection was injected by the host instead of the default
    /// direct TCP path. Apple's High Performance media mode needs UDP
    /// reachability and is refused over a custom transport without a datagram path.
    private let usesCustomTransport: Bool
    /// Host-supplied UDP media path for custom transports.
    private let datagramProvider: AppleMediaDatagramProvider?
    private var stateMachine: ConnectionStateMachine
    /// Address used to establish direct TCP.
    private let dialHost: String
    /// Remote used for Apple UDP media. This normally becomes the concrete TCP
    /// peer. Tailscale names stay as hostnames so iOS Network Extension routing
    /// retains the endpoint identity used to establish the cellular VPN path.
    private var appleMediaRemoteHost: String
    /// When media keeps a Tailscale hostname, constrain its lookup to TCP's
    /// selected family so DNS route setup cannot split TCP and UDP.
    private var appleMediaRemoteAddressFamily: PosixUDPAddressFamily?
    /// Original endpoint identity used for TLS certificate validation, even
    /// when UDP media targets the TCP connection's resolved numeric peer.
    private let tlsIdentityHost: String
    private let port: UInt16
    private let password: String
    private let username: String?
    /// Share the screen or open a separate session when another user owns it.
    private let appleSessionPreference: AppleSessionPreference
    /// This connection logged in to a separate session. The Mac
    /// closes the connection without a message when that session logs out.
    private var joinedSeparateSession = false
    /// Optional reconnect-time profile choice. A server that declines the
    /// conventional one-picture profile is retried with its native compound
    /// capability without changing the application-wide negotiation policy.
    private let appleMediaTilesPerFrameOverride: UInt64?
    private let certificateValidationHandler: VNCCertificateValidationHandler?
    /// Environment-backed diagnostics and experiment switches are launch-time
    /// configuration. Materializing ProcessInfo.environment copies and bridges
    /// the complete process environment, so never do it on the RTP hot path.
    private nonisolated let runtimeEnvironment: [String: String]
    private nonisolated let appleMediaDecodedRTPDumpPath: String?
    private nonisolated let appleMediaDecodedRTPDumpIncludesTimestamps: Bool
    private nonisolated let appleMediaUDPDatagramDumpPath: String?
    private nonisolated let appleMediaOutgoingRTCPDumpPath: String?
    private let rctlEnabled: Bool
    private let rateControlEnabled: Bool
    private var continuation: SessionEventGate?
    /// Single ordered handoff for all decrypted media RTP. It buffers startup
    /// packets until the decoder sink is ready and drains them atomically, so
    /// the former AsyncStream/direct-path boundary cannot reorder the IRAP burst.
    private var appleMediaPacketHandoff = AppleMediaPacketHandoff()
    /// Ordered notification for a fresh AVC media generation. The app installs
    /// this beside the RTP sink so its decoder reset is queued before any RTP
    /// from the new keys/SSRC can overtake it.
    private var appleMediaGenerationSink: (@Sendable (UInt64, Int) -> Void)?
    private var appleMediaSenderClockSink:
        (@Sendable (AppleMediaSenderClockMapping) -> Void)?
    private var appleRemoteDisplaySizeSink: (@Sendable (UInt16, UInt16) -> Void)?
    package typealias VirtualDisplayRequest = (
        generation: UInt64, width: UInt16, height: UInt16, mediaGeneration: UInt64
    )
    /// Reserve a unique number before the write suspends. A failed write
    /// restores the prior active generation without recycling the number.
    private var nextDisplayRequestGeneration: UInt64 = 0
    private var displayRequestGeneration: UInt64 = 0
    /// Coalesce against this request while it waits behind other control
    /// traffic. It has no effect on incoming geometry until its write starts.
    private var queuedVirtualDisplay: PendingRemoteDisplaySize?
    private var changingVirtualDisplay: Bool {
        queuedVirtualDisplay != nil || appleDisplayReconfigurationGeneration != nil
    }
    /// A reply can precede send completion. Keep the serialized write visible
    /// for matching that reply without treating a failed write as sent.
    private nonisolated let displayRequests = Mutex<(
        sent: VirtualDisplayRequest?, writing: VirtualDisplayRequest?
    )>((nil, nil))
    package nonisolated var latestVirtualDisplayRequest: VirtualDisplayRequest? {
        displayRequests.withLock { $0.sent }
    }
    package nonisolated var activeVirtualDisplayRequest: VirtualDisplayRequest? {
        displayRequests.withLock { $0.writing ?? $0.sent }
    }
    /// A requested size that no sink has seen yet. The request can go out while
    /// the session still prepares the video stream, before it sets the sink.
    private var unreportedAppleRemoteDisplaySize: VirtualDisplayRequest?
    private var appleRemoteDisplayResizeSettledSink:
        (@Sendable (Bool) -> Void)?
    private var activeAppleMediaTilesPerFrame = Int(
        AppleMediaVideoMode.negotiatedTilesPerFrame)
    /// Physical or virtual screen geometry announced by Apple's encrypted
    /// DisplayInfo2 control record, in the server's display order.
    private var appleMediaDisplayInfos: [AppleDisplayInfo] = []
    /// Classic Apple display records arrive one rectangle at a time. Retain
    /// them while a zero-sized ServerInit is waiting for a usable union so the
    /// state machine and request loop advance with the same geometry as the
    /// session renderer.
    private var deferredAppleDisplayLayoutByID: [UInt32: AppleDisplayInfo] = [:]
    /// Remains true for classic servers whose initial 0-sized ServerInit makes
    /// complete ServerDisplayInfo batches authoritative for later topology
    /// changes. DesktopSize or requested virtual geometry supersedes it.
    private var usesDeferredAppleDisplayLayout = false
    /// Aggregate surface of the capture graph currently being negotiated.
    /// Initial media setup uses every physical display announced by
    /// DisplayInfo2. Command 29 replaces that graph with the requested virtual
    /// display surface, so its area must replace—not accumulate with—the
    /// physical workload for the following media generation.
    private var appleMediaActiveCaptureLumaSamples = 0
    /// Per-SSRC packet jitter buffer. UDP reordering is repaired here before an
    /// HEVC fragmentation unit reaches the decoder.
    private var appleMediaRTPReorderBuffer = AppleMediaRTPReorderBuffer()
    private var appleMediaRTPReorderFlushTask: Task<Void, Never>?
    private var appleMediaRTPReorderScheduledDeadlineNanos: UInt64?
    private var readTask: Task<Void, Never>?
    private var handshakeComplete = false
    private var isDisconnecting = false
    private var terminalDisconnectHandled = false
    private var framebufferRequestSentNanos: UInt64 = 0

    /// Cumulative standard-path framebuffer traffic (headers + payloads) and
    /// per-encoding content-rectangle breakdown, for `statisticsSnapshot()`.
    private var framebufferBytesReceived: UInt64 = 0
    private var framebufferUpdateCount: UInt64 = 0
    private var framebufferRectCount: UInt64 = 0
    private var framebufferEncodingTraffic: [Encoding: (rectangles: UInt64, bytes: UInt64)] = [:]
    /// Previous `statisticsSnapshot()` sample for the recent-rate window.
    /// Updated at most every quarter second, so two concurrent pollers would
    /// share (and shorten) each other's windows — there is one sheet.
    private var statsPreviousSample: (nanos: UInt64, bytes: UInt64, packets: UInt64, lost: UInt64)?
    /// Server's EncryptionInfo record, retained for `handshakeInfo`.
    private var lastAppleEncryptionInfo: AppleEncryptionInfo?

    /// Updates yielded to the consumer but not yet acknowledged via
    /// finishFramebufferUpdate(). Bounds the undecoded backlog: persistent
    /// Zlib/ZRLE streams mean updates can never be dropped, so backpressure
    /// comes from withholding the next request instead.
    private var unacknowledgedUpdates = 0
    /// Set when an update finished reading while the pipeline was full; the
    /// deferred incremental request goes out on the next acknowledgement.
    private var deferredUpdateRequest = false
    /// Whether this connection negotiated Apple's adaptive DCT encoding.
    private let appleDCTRequested: Bool
    private let appleClassicAutoUpdateRequested: Bool

    /// Whether the server was asked to draw the pointer into the picture. The
    /// client then advertises no cursor pseudo-encoding, so every list this
    /// session builds has to leave them out too, not just the configured one.
    private let serverRendersCursor: Bool
    /// Last DisplayInfo2 session state emitted to the UI layer. Apple can send
    /// this metadata with every layout/control refresh, so suppress identical
    /// events at the transport boundary.
    private var lastAppleRemoteSessionState: AppleRemoteSessionState?
    /// A type-2 quantization update commonly precedes the initial DCT image.
    /// It makes the decoder ready for the type-9 stream; the activation path
    /// follows that subscription with one explicit full-frame request.
    private var awaitingAppleDCTBootstrap: Bool
    private var appleDCTInitialUncoveredRegions: [AppleDCTCoverageRegion] = []
    private var receivedAppleDCTRecord = false
    private var pendingAppleDCTAutoUpdateActivation = false
    private var pendingAppleDCTInitialFullFrameRequest = false
    private var pendingAppleClassicAutoUpdateActivation = false
    private var appleAutoUpdateActive = false
    /// macOS 27.3 stops sending pictures after DisplayInfo2 even at an
    /// unchanged size (unlock or wake). Only these extra renewals are capped.
    private enum AppleAutoUpdateRenewal {
        case layout, refresh, required
    }
    private var pendingAppleAutoUpdateRenewal: AppleAutoUpdateRenewal?
    /// Explicit and periodic refreshes keep their own error handling even
    /// when a framebuffer read or display switch delays the write.
    private var appleRefreshWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    var hasDeferredAppleRefresh: Bool { !appleRefreshWaiters.isEmpty }
    /// Renewals for a DisplayInfo2 since the last periodic one. The limit
    /// keeps a server that answers each with a DisplayInfo2 out of a loop.
    private var appleAutoUpdateExtraRenewals = 0
    static let maxAppleAutoUpdateExtraRenewals = 10
    private var appleAutoUpdateRefreshTask: Task<Void, Never>?
    /// The shortest time between two updates that the server is asked for in
    /// the type-9 subscription of Standard mode; 0 is as fast as it can.
    private let autoUpdateIntervalMilliseconds: Int32
    /// While true, the type-9 subscription tells the server to send nothing.
    private var framebufferUpdatesPaused = false
    private var subscriptionIntervalMilliseconds: Int32 {
        framebufferUpdatesPaused ? -1 : autoUpdateIntervalMilliseconds
    }
    private var fullRefresh: FullFramebufferRefresh?
    // Prefixes of the two read-ahead buffers already received when the
    // request reached the wire. Counts survive buffer compaction.
    private var preRefreshPlaintext = 0
    private var preRefreshCiphertext = 0
    private var nativeReceiveProgress: (@Sendable () -> UInt64)?
    /// Auto-update delivery applies bounded pipeline backpressure: allowing a
    /// small in-flight window overlaps socket reads/framing of band N+1 with
    /// DCT decoding of band N while still giving macOS's quality controller an
    /// honest TCP backpressure signal whenever decoding or memory falls behind.
    /// Classic type-3 request-driven RFB and DCT bootstrap remain at 1 credit.
    private var framebufferCreditWaiter: CheckedContinuation<Void, Never>?
    private let maxUnacknowledgedUpdates = 1
    private let maxAutoUpdateUnacknowledgedUpdates = 3
    private let maxAutoUpdateUnacknowledgedBytes = 4 * 1024 * 1024
    private var unacknowledgedUpdateBytesQueue: [Int] = []
    private var unacknowledgedUpdateBytes = 0
    /// Number of framebuffer updates currently in flight through `events`
    /// (`AsyncStream`). Direct sink delivery is paused while non-zero so a
    /// direct batch can never overtake an earlier AsyncStream batch.
    private var pendingAsyncStreamFramebufferUpdates = 0
    /// Post-handshake actor-local read buffer so multi-field RFB messages
    /// avoid repeated actor hops into `TCPConnection` when bytes are already
    /// available. Strictly unused during handshake so STARTTLS boundaries
    /// stay exact.
    private var controlReadBuffer = Data()
    private var controlReadOffset = 0
    private static let controlReadChunkSize = 64 * 1024
    private static let controlReadCompactionThreshold = 64 * 1024
    /// Standard-mode whole-stream encryption (SetEncryption level 1). Once
    /// set, control-channel bytes in both directions travel as length-framed
    /// ComCryption records below the RFB parser.
    private var standardStreamChannel: AppleComCryptionChannel?
    private var standardStreamCiphertext = Data()
    private var standardStreamCiphertextOffset = 0
    private var standardStreamServerPacketID: UInt32 = 0
    private var standardStreamClientPacketID: UInt32 = 0
    private var standardStreamPlaintextPrefix: Data?
    private var requestedStandardStreamEncryption = false
    private var controlSendInFlight = false
    private var controlSendWaiters: [CheckedContinuation<Void, Never>] = []
    var queuedControlSendCount: Int { controlSendWaiters.count }
    /// ServerInit, held back from the app until the first update after the
    /// SetEncryption burst settles whether the stream is encrypted.
    private var deferredServerInit: ServerInit?
    private var streamKeyNegotiationWaiter: CheckedContinuation<Void, Error>?
    private var disconnectRequested = false
    private var encryptedWriteFailure: VNCProtocolError?
    private var announcesStandardStreamEncryption = false
    /// Stream key and IV from the 0x44f update; installed once it ends.
    private var pendingStandardStreamKey: (key: Data, iv: Data)?
    /// Optional direct off-MainActor consumer for framebuffer updates.
    /// Returning `false` falls back to `continuation?.yield(.framebufferUpdate)`.
    private var framebufferUpdateSink: (@Sendable ([(FramebufferRect, Data)]) -> Bool)?
    /// Cached AES-128-ECB cryptor for Apple command 0x10 encrypted input.
    private var appleEncryptedInputCipher: AppleEncryptedInputCipher?
    private var udpReadTasks: [Task<Void, Never>] = []
    private var udpKeepaliveTasks: [Task<Void, Never>] = []
    private var udpChannels: [PosixUDPChannel] = []
    private let log = VNCLogger(category: "TransportSession")
    /// The profile requested Apple's accelerated media mode. It becomes active
    /// only after the server proves it is an Apple RFB 3.889 endpoint.
    private let requestedAppleMediaStream: Bool
    private var requestAppleMediaStream = false
    /// Legacy direct-transport switch for disabling adaptive rate control. The
    /// public Full Quality mode never enters the lossy media path at all.
    private var appleMediaNetworkProfile: AppleMediaNetworkProfile = .unknown
    /// Fixed per connection: a live stream answers a new media request with a
    /// re-key, not a new offer, so changing it takes a reconnect.
    public let appleMediaBandwidthProfile: AppleMediaBandwidthProfile
    // NOTE (2026-07-12): do NOT scale the initial advertised capacity by
    // framebuffer area. The server ignores the RCTL estimate while sending its
    // bootstrap IRAP, but the reduced value still leaks into
    // keyframe-recovery readiness and the ramp origin — at 5K it slowed and
    // destabilized the bootstrap the scaling was meant to protect.
    private var sentAppleMediaStreamConfiguration = false
    private var sentAppleMediaServerConfiguration = false
    private var sentAppleMediaPostAcceptEncodings = false
    private var sentAppleMediaPostAcceptViewerInfo = false
    private var sentAppleMediaPostAnswerViewerInfo = false
    private var sentAppleMediaReconfigurationRequest = false
    private var sentAppleMediaInitialSetDisplay = false
    /// Geometry of the one physical display a Standard-mode SetDisplay just
    /// selected. Apple encodes only that display afterwards, at its own size
    /// and origin, without sending DesktopSize, so the update that announced
    /// it carries a synthesized resize to the selected display's dimensions.
    private var pendingSelectedDisplayResize: FramebufferRect?
    /// The physical display the user chose for a one-display
    /// session. Nil, or an ID the server does not announce, means the first
    /// announced display.
    private var preferredAppleDisplayID: UInt32?
    /// The one SetDisplay of a running session that the server has not
    /// answered yet. An answer is a display layout, which does not name the
    /// display asked for, so a second request waits until this one settles.
    private var appleDisplaySwitch: AppleDisplaySwitch?
    /// The display a one-display Standard session shows, as the transport
    /// last chose or adopted it. The preference can differ: a switch is on
    /// its way, or the chosen display is not attached.
    private var activeAppleDisplayID: UInt32?
    /// The physical displays the Mac last announced on the RFB stream.
    private var knownAppleDisplayLayout: [AppleDisplayInfo] = []
    /// Set from a FramebufferUpdate header until the update is handed on.
    private var readingFramebufferUpdate = false
    /// The answer timeout passed while an update was being read: adopt the
    /// switch once that update is handed on, so it keeps the old geometry.
    private var unansweredAppleDisplaySwitchDue = false
    /// The answer to a switch no longer listed its display: ask for one
    /// that is there once the update is handed on.
    private var replacesGoneAppleDisplay = false
    /// The Mac announced one display, so no SetDisplay was sent.
    private var followsSoleAppleDisplay = false
    /// Counts SetDisplay requests, so a late fallback for an old
    /// one does nothing.
    private var appleDisplaySwitchGeneration: UInt64 = 0
    private var sentAppleMediaAutoFrameUpdate = false
    private var appleMediaGenerationTracker = AppleMediaNegotiationGenerationTracker()
    private(set) var appleMediaRequests = AppleMediaRequestQueue()
    /// Where ``stopAppleMedia(generation:)`` and ``resumeAppleMedia()`` stand.
    package enum AppleMediaPause: Sendable {
        case off
        /// The Mac was asked to stop. Its answer may still be on the way.
        case stopped
        /// The new configuration is not answered yet.
        case resuming
        /// It is answered, but no whole picture has decoded.
        case awaitingPicture
    }
    package private(set) var appleMediaPause = AppleMediaPause.off
    /// A stop may still be waiting for the control writer. A resume can
    /// withdraw it until the writer commits the no-video configuration.
    private var pendingAppleMediaStop: UInt64?
    private var latestMediaPauseRequest: UInt64 = 0
    /// The newest message 1 we answered. A resume answers it again.
    private var lastAppleMediaMessageOne: Data?
    /// The newest one that came during a pause. The resume answers it instead.
    private(set) var heldAppleMediaMessageOne: Data?
    /// The Mac answered a stop as if it asked for a stream.
    package private(set) var appleMediaIgnoredStop = false
    // The next display write can change the requested tile count before
    // the current media generation has been replaced.
    private var negotiatedMediaTilesPerFrame = 1
    private var acceptedAppleMediaStream = false
    private var drainedAppleMediaControlBytes = 0
    private var appleMediaControlBuffer = Data()
    private var appleDecryptedRFBBuffer = Data()
    /// A partially received framebuffer update is reparsed from byte zero.
    /// Snapshot both values before a display request can change geometry.
    private var decryptedUpdate: (requestGeneration: UInt64, budget: FramebufferUpdateBudget)?

    // MARK: Liveness accounting
    //
    // These exist to answer one question after an unexplained mid-session
    // drop: was the control channel starved, or was it busy right up to the
    // moment it died? In High Performance mode video and rate control are UDP
    // and what stays on TCP is request/response, so an idle remote desktop
    // produces a long control-channel silence that is entirely normal, and is
    // exactly the condition TCP keepalive acts on.

    /// Uptime nanoseconds when the handshake completed.
    private var connectionEstablishedNanos: UInt64 = 0
    /// Uptime nanoseconds when the read loop last received control-channel
    /// bytes. Zero until the first post-handshake read completes.
    private var lastControlChannelByteNanos: UInt64 = 0
    /// Total bytes the read loop has taken off the control channel.
    private var controlChannelBytesReceived: UInt64 = 0
    /// Uptime nanoseconds of the last control-channel write, and the running
    /// byte total. Keepalive only arms once both directions are quiet.
    private var lastControlChannelSendNanos: UInt64 = 0
    private var controlChannelBytesSent: UInt64 = 0
    private var emittedAppleMediaControlDiagnostics = 0
    private var latestAppleMediaControlDiagnostic: String?
    private var appleSessionKey: Data?
    /// What this viewer sent under `appleSessionKey`, never a key of the Mac's.
    private var appleSentKeyBlocks = AppleSentKeyBlocks()
    private var appleEncryptedControlChannel: AESCBCChannel?
    private var appleMediaComCryptionChannel: AppleComCryptionChannel?
    private var applePreviousMediaComCryptionChannel: AppleComCryptionChannel?
    private var applePreviousMediaServerPacketID: UInt32 = 0
    private var appleMediaServerPacketID: UInt32 = 0
    private var appleMediaClientPacketID: UInt32 = 0

    /// Password-only VNC authentication proves access without producing the
    /// Apple session key used by the encrypted media control channel. In that
    /// case the server keeps using ordinary plaintext RFB framing after media
    /// acceptance. Apple DH/SRP authentication installs one of these channels
    /// and switches the read loop to length-framed encrypted records.
    private var hasEncryptedAppleMediaControl: Bool {
        appleMediaComCryptionChannel != nil || appleEncryptedControlChannel != nil
    }
    /// Media began at encoding-1010 message 1 with no 1103 offer, so the
    /// control stream stays plaintext even when auth produced a session key.
    private var appleMediaEnteredThroughMessageOne = false
    private var pendingAppleMediaRTPStream: PendingAppleMediaRTPStream?
    private var confirmedAppleMediaRTPStream: ConfirmedAppleMediaRTPStream?
    private var appleMediaSRTPKeys: AppleMediaSRTPKeys?
    /// SRTP receive contexts for every server-to-viewer key (audio, video,
    /// video2). Incoming datagrams are matched to a context by SSRC.
    private var appleMediaSRTPContexts: [AppleSRTPContext] = []
    private var appleMediaSRTPContextBySSRC: [UInt32: AppleSRTPContext] = [:]
    /// Keeps a receive context, and with it each source's rollover counter,
    /// when the SRTP state is rebuilt with an unchanged key.
    private var appleMediaSRTPReceiveContexts = AppleMediaSRTPReceiveContextStore()
    /// Off-actor SRTP batch decryptor used by the UDP receive task so high-rate
    /// HEVC decryption does not contend with input sends on this actor.
    private nonisolated let appleMediaSRTPDecryptor = AppleMediaSRTPDecryptor()
    private var appleMediaSRTPDecryptorGeneration: UInt64 = 0
    private struct AppleMediaFeedbackRoute {
        let receiveContext: AppleSRTPContext
        let sendRTCPContext: AppleSRTCPContext
        let receiveRTCPContext: AppleSRTCPContext
        let localSSRC: UInt32
        let streamIndex: Int
    }

    /// Each negotiated display has independent SRTP/SRTCP keys and its own
    /// receiver SSRC. Remember the receive context that authenticated an
    /// incoming source so feedback uses that display's matching send context.
    private var appleMediaFeedbackRoutes: [AppleMediaFeedbackRoute] = []
    private var appleMediaFeedbackRouteByRemoteSSRC: [UInt32: AppleMediaFeedbackRoute] = [:]
    /// Audio uses its own SRTP keys and sends the native one-second RR+SDES
    /// heartbeat on the audio socket. It must not be mixed into the 20 Hz
    /// screen-video RCTL route.
    private var appleMediaAudioFeedbackRoute: AppleMediaFeedbackRoute?
    private var appleMediaAudioLocalSSRC: UInt32 = 0
    private var appleMediaAudioRemoteSSRC: UInt32?
    private var appleMediaAudioChannel: PosixUDPChannel?
    private var appleMediaAudioRTCPTask: Task<Void, Never>?
    private var appleMediaVideoLocalSSRCs: [UInt32] = []
    /// Audio, video-one, and video-two offer lengths returned by the most
    /// recent native AVC message two. Kept as a live-probe diagnostic so a
    /// rejected second offer is distinguishable from RTP routing failure.
    private var appleMediaAnswerStreamLengths: [Int] = []
    /// Primary receiver SSRC retained as a plaintext/debugging fallback.
    private var appleMediaLocalSSRC: UInt32 = 0
    /// Video SSRCs seen on the media path and the channel each arrived on, so
    /// keyframe requests go back on the right connected socket.
    private var appleMediaVideoSSRCChannels: [UInt32: PosixUDPChannel] = [:]
    /// Native primes each new compound-video generation with one RR +
    /// empty-CNAME SDES report for every dependent tile source. The base source
    /// is covered by RCTL; the other three SSRCs need their own reception
    /// bootstrap before the encoder starts ordinary inter prediction.
    private var appleMediaSentBootstrapVideoReceiverReport = false
    /// Apple carries tile-subframe completion in its RTP media-control
    /// extension rather than the ordinary RTP marker bit.
    private var appleMediaLTRFrameCompletionTracker =
        AppleMediaLTRFrameCompletionTracker()
    private var appleMediaLTRAcknowledgementsSinceDiagnostic = 0
    private var appleMediaKeyframeTargets = AppleMediaKeyframeTargets()
    /// Most recent native frame-loss report for each source. This lets the
    /// decoder confirm that its gated source corresponds to observed RTP loss.
    private var appleMediaLastFrameLossFeedback: [UInt32: AppleMediaFrameLossFeedback] = [:]
    private var appleMediaMostRecentFrameLossSSRC: UInt32?
    /// RTP-shaped datagrams no configured SRTP key could authenticate (dropped).
    private var appleMediaUnprotectFailures: UInt64 = 0
    /// True once the session is known to be encrypted (ComCryption configured),
    /// i.e. SRTP keys WILL arrive on the control channel.
    private var appleMediaExpectsSRTP = false
    /// Media datagrams that arrived before the SRTP keys did (bounded ring),
    /// replayed in order the moment the contexts are configured.
    private var appleMediaPreKeyDatagrams: [(Data, PosixUDPChannel)] = []
    private var appleKeyframeRequestTask: Task<Void, Never>?
    /// Per-SSRC reception stats for Receiver Reports sent back through the
    /// matching display feedback route.
    private var appleMediaReceptionStats: [UInt32: AppleMediaReceptionStats] = [:]
    /// Sender Report timing is scoped to its remote SSRC. Audio and every
    /// video source have independent RTCP timelines and must never
    /// acknowledge one another's reports.
    private var appleMediaSenderReports:
        [UInt32: AppleMediaSenderReportTiming] = [:]
    /// Low-precision form of the standard RTP timestamp echoed by RCTL.
    /// This is unrelated to the RTP media-control extension and RTCP LSR.
    private var appleMediaLastRTPEchoTimestampQ10: UInt16 = 0
    private var appleRCTLPreviousRTPTimestamp: UInt32?
    /// Arrival time of the echoed frame's first packet and the packets received
    /// before it. Native reports hold time and count from these.
    private var appleRCTLEchoArrivalNanos: UInt64 = 0
    private var appleRCTLEchoPacketCount: UInt32 = 0
    private var appleMediaReceiveBandwidthEstimator = AppleMediaReceiveBandwidthEstimator()
    private var appleMediaQualityWindowStartNanos: UInt64 = 0
    private var appleMediaQualityWindowReceived = 0
    private var appleMediaQualityWindowLost = 0
    private var appleMediaConsecutiveLossyWindows = 0
    private var appleMediaInUse = false
    private var reportedAppleMediaUnavailable = false
    private var appleRCTLTotalPacketsReceived: UInt32 = 0
    private var appleRCTLAudioPacketsReceived: UInt32 = 0
    private var appleRCTLTotalBytesReceived: UInt64 = 0
    /// RTCP APP "RCTL" rate-control feedback (drives the server's adaptive
    /// encoder bitrate). This profile sends it at approximately 20 Hz; without
    /// it the server encodes at a constant maximum bitrate. The burst-loss
    /// accumulator resets after each report; the receive count is cumulative.
    private var appleRCTLFeedbackTask: Task<Void, Never>?
    private var appleRCTLPacketsInterval: Int = 0
    private var appleRCTLLostInterval: Int = 0
    private var appleRCTLBurstLostInterval: Int = 0
    private var appleRCTLLastDiagnosticNanos: UInt64 = 0
    private var appleMediaIngressPacketsSinceDiagnostic = 0
    private var appleMediaIngressProcessingNanosSinceDiagnostic: UInt64 = 0
    private var appleMediaIngressMaximumBatchSinceDiagnostic = 0
    /// Receiver-side capacity estimator used to populate RCTL. Apple's
    /// feedback-only screen receiver sends RCTL by itself.
    private var appleMediaRateController: AppleMediaRateController?
    private var appleRTCPReportTask: Task<Void, Never>?

    private struct AppleMediaReceptionStats {
        var baseSeq: UInt32 = 0
        var maxSeq: UInt16 = 0
        var cycles: UInt32 = 0
        var received: UInt32 = 0
        var expectedPrior: UInt32 = 0
        /// Loss is not reported to the sender until the reorder window has
        /// expired. Computing RR loss from the newest sequence seen turns an
        /// ordinary out-of-order burst into hundreds of packets of apparent
        /// loss while those packets are still queued locally.
        var confirmedLost: UInt32 = 0
        var confirmedLostPrior: UInt32 = 0
        var recentSequences = BoundedRTPSequenceHistory(capacity: 256)
        var initialized = false
    }
    private var appleMediaDisplayCount: Int = 1
    /// User-selected upper bound shared by Apple display selection, HEVC
    /// receiver negotiation, and virtual display configuration.
    private let requestedDisplayCount: Int
    /// Viewer refresh-rate preference. Apple's media-configuration flags only
    /// advertise the 60-fps receiver capability when this is at least 60;
    /// explicitly configured lower-rate paths leave those bits clear.
    private let requestedFrameRate: Int
    private let requiresSRPForMacAuthentication: Bool
    /// Whether the selected mode asks Apple to create client-sized virtual
    /// displays. Physical "All Displays" is one combined receiver; multiple
    /// independent receivers belong to this virtual-display path.
    private let requestsVirtualDisplays: Bool
    private let requestedStreamResolution: AppleStreamResolution
    private var streamScaling = AppleStreamScaling()
    private var streamScalingConfigurationDeferred = false
    private var streamScaleTimeout: Task<Void, Never>?
    /// HDR bit of each video stream in the server's latest message 1. The
    /// native viewer only adds the HDR capability option to a stream's video
    /// negotiator when its bit is present.
    private var appleMediaHDRStreams: [Bool] = []
    private var appleMediaUDPBindings: [AppleMediaUDPBinding] = []
    private let appleMediaControlBufferLimit = 64 * 1024

    /// Memory backstop on the post-decrypt RFB reassembly buffer.
    ///
    /// This is deliberately derived from what the protocol actually permits
    /// rather than picked as a round number, because messages are allowed to
    /// span encrypted records: a partially reassembled message is normal, and
    /// discarding one below its legal maximum corrupts a valid session. The
    /// two largest legal messages are a packed clipboard scrap (capped at
    /// ``AppleClipboardProtocol/maximumClipboardSize``) and a framebuffer
    /// update (bounded by the same payload budget as the ordinary reader).
    /// One extra MiB covers the update header and all UInt16.max rect headers.
    ///
    /// Exceeding this therefore means the drain has genuinely stopped
    /// consuming, and dropping the buffer is the only way to make progress.
    /// The precise wedge detector is the unframeable-encoding branch in
    /// ``drainAppleDecryptedFramebufferUpdate``; this only bounds memory.
    private var appleDecryptedRFBBufferLimit: Int {
        let updateLimit = decryptedUpdate?.budget.limit ?? framebufferUpdateBudget.limit
        return max(AppleClipboardProtocol.maximumClipboardSize, updateLimit) + 1024 * 1024
    }

    private struct AppleMediaUDPBinding: Equatable {
        let localPort: UInt16?
        let remotePort: UInt16
    }

    private struct AppleMediaRTPHeader {
        let payloadType: UInt8
        let sequenceNumber: UInt16
        let timestamp: UInt32
        let ssrc: UInt32
        let marker: Bool
    }

    private struct PendingAppleMediaRTPStream {
        let payloadType: UInt8
        let ssrc: UInt32
        var lastSequenceNumber: UInt16
        var packets: [Data]
    }

    private struct ConfirmedAppleMediaRTPStream {
        let payloadType: UInt8
        let ssrc: UInt32
        var lastSequenceNumber: UInt16
    }

    private struct AppleMediaSRTPKeys {
        let audioViewerToServer: Data
        let audioServerToViewer: Data
        let videoViewerToServer: Data
        let videoServerToViewer: Data
        let video2ViewerToServer: Data?
        let video2ServerToViewer: Data?
    }

    /// The current framebuffer width (set after ServerInit).
    private var fbWidth: UInt16 = 0
    /// The current framebuffer height (set after ServerInit).
    private var fbHeight: UInt16 = 0
    /// The negotiated pixel format.
    private var pixelFormat: PixelFormat = .bgra8888
    /// Structured command support advertised by an Apple RFB 3.889 server.
    /// This remains nil for regular RFB servers, which therefore use standard
    /// wheel-button input.
    private var appleServerCapabilities: AppleServerCapabilities?
    private var lastPointerMessageNanos: UInt64 = 0
    /// Key for encrypted input events: the session key, then the High
    /// Performance stream key once ComCryption starts.
    private var appleInputEncryptionKey: Data?
    /// File data yielded to the session and not yet written.
    private var outstandingFileTransferBytes = 0
    private var fileTransferCreditWaiter: CheckedContinuation<Void, Never>?
    static let maximumOutstandingFileTransferBytes = 8 * 1024 * 1024
    private var appleClipboardRequestID: UInt32 = 0
    private var reportsAppleClipboardReplies = false

    /// The viewer consumes correlated replies. Direct transport clients keep
    /// receiving ordinary clipboardContent events.
    package func connectReportingAppleClipboardReplies() async throws {
        reportsAppleClipboardReplies = true
        try await connect()
    }

    package func requestAppleClipboard(id: UInt32) async throws {
        try await sendClientPayload(AppleClipboardProtocol.requestMessage(requestID: id))
    }

    private var sharedClipboardEnabled = false
    /// A negative cut-text length means ExtendedClipboard only after a
    /// SetEncodings carrying the pseudo-encoding.
    private var advertisedExtendedClipboard = false
    /// Set once the server's ExtendedClipboard caps arrive.
    private var extendedClipboard: ExtendedClipboardState?

    private struct ExtendedClipboardState {
        var serverFormats: ExtendedClipboardProtocol.Formats
        var serverActions: ExtendedClipboardProtocol.Actions
        var serverMaximumSizes: [UInt32: UInt32]
        var announcedFormats: ExtendedClipboardProtocol.Formats?
        /// Our latest clipboard, kept to answer the server's request or peek.
        var outgoing: [UInt32: Data] = [:]

        var acceptedFormats: ExtendedClipboardProtocol.Formats {
            serverFormats.intersection(ExtendedClipboardProtocol.clientFormats)
        }
    }
    /// A regular RFB server may receive SetDesktopSize only after it sends an
    /// ExtendedDesktopSize rectangle. Retain that screen identity and any
    /// early client-size request until the announcement arrives.
    private var standardDesktopLayout: ExtendedDesktopSizePayload?
    private var pendingRemoteDisplaySize: PendingRemoteDisplaySize?
    private var lastSentRemoteDisplaySize: PendingRemoteDisplaySize?
    /// The viewer asked for an HDR virtual display. Off at connect: HDR is
    /// turned on in the session, as in Apple's viewer.
    private var virtualDisplayHDR = false
    /// Standard-mode command 29 not yet answered by DisplayInfo2. The Mac
    /// applies display changes one at a time, so newer sizes queue behind it.
    private var awaitedStandardVirtualDisplay: PendingRemoteDisplaySize?
    private var standardVirtualDisplayTimeoutTask: Task<Void, Never>?
    /// How long a written command 29 may go unanswered. Armed only after the
    /// write completes, so a backed-up connection never overlaps two.
    private(set) var standardVirtualDisplayTimeout = Duration.seconds(5)
    /// Command 29 reached the Mac, so a virtual display may exist.
    private var sentAppleVirtualDisplay = false
    private var virtualDisplayReleaseRequested = false
    private var virtualDisplayReleaseSettled = false
    private var virtualDisplayReleaseWaiter: CheckedContinuation<Void, Never>?
    /// The Mac wakes its display before answering, which takes close to 2 s.
    private(set) var virtualDisplayReleaseTimeout = Duration.seconds(4)
    /// How long the Mac gets to wake its display when nothing answers.
    private(set) var virtualDisplayWakeSettle = Duration.milliseconds(400)
    /// Absolute control held across command 29 so the Mac's post-change input
    /// window drops nothing; released once every queued change has settled.
    private var absoluteControlActive = false
    private var absoluteControlGeneration: UInt64 = 0
    private var absoluteControlReleaseTask: Task<Void, Never>?
    private var absoluteControlDeadlineNanos: UInt64 = 0
    /// Covers the Mac's 2 s window, which starts at or before DisplayInfo2.
    private(set) var absoluteControlReleaseDelay = Duration.seconds(3)
    /// Bounds the Mac's local input lockout when a change never settles.
    private(set) var absoluteControlMaximumHold = Duration.seconds(20)
    /// The Mac pushes no full frame after a later display change, so the next
    /// request after an adopted virtual-display resize is non-incremental.
    private var fullFramebufferRequestPending = false
    /// Command 29 starts a complete AVC generation. Sending another command
    /// before every expected RTP source from that generation is live makes the
    /// server retire its capture graph mid-startup. Keep only the newest drag
    /// size queued until the current generation proves ready.
    private var appleDisplayReconfigurationGeneration: UInt64?
    /// Stable virtual-display capability envelope. Changing these maxima in
    /// the same command that installs a mode can renegotiate the backing scale;
    /// requests wider than the old 3840 value intermittently
    /// landed on a 1× surface even though the mode explicitly described 2×.
    private let appleVirtualDisplayMaximumPixelWidth: UInt32 = 8_192
    private let appleVirtualDisplayMaximumPixelHeight: UInt32 = 8_192
    /// A staged virtual-display replacement must wait until the initial Apple
    /// media graph emits video. Message 2 only completes control negotiation;
    /// replacing the display before the first RTP packet can retire the
    /// physical capture graph before it has installed a source.
    private var completedInitialAppleMediaNegotiation = false
    /// Catalyst replaces ConnectionView with the live desktop immediately
    /// after the first source arrives. Those two views can report slightly
    /// different viewport sizes a few milliseconds apart. Native Screen
    /// Sharing installs one virtual display; sending both sizes makes the
    /// server build and retire two complete four-band HEVC generations. Give
    /// the live view's request a short opportunity to replace the staged size
    /// before issuing the first display command.
    private static let initialVirtualDisplayCoalescingDelay = Duration.milliseconds(350)
    /// Non-wheel pointer buttons currently held, preserved across fallback
    /// wheel press/release pairs just like the native client.
    private var pointerButtonMask: UInt8 = 0

    /// The async stream of session events for consumers.
    public nonisolated let events: AsyncStream<SessionEvent>

    // MARK: - Init

    /// Create a transport session for the given server.
    ///
    /// - Parameters:
    ///   - host: The server hostname or IP address.
    ///   - port: The server port (typically 5900).
    ///   - password: The VNC password for authentication.
    ///   - username: Optional username for Apple DH/SRP authentication.
    ///   - connection: Optional host-provided transport (an SSH or tssh
    ///     tunnel). When `nil`, a direct `TCPConnection` to `host:port` is
    ///     used. Apple's High Performance (UDP media) mode is refused over a
    ///     custom transport unless `datagramProvider` is set.
    ///   - datagramProvider: Optional host-provided UDP media path.
    public init(
        host: String,
        port: UInt16,
        password: String,
        username: String? = nil,
        preferredPixelFormat: PixelFormat = .bgra8888,
        preferredEncodings: [Encoding]? = nil,
        preferFullQualityVideo: Bool = false,
        targetFrameRate: Int = 60,
        requiresSRPForMacAuthentication: Bool = false,
        autoUpdateIntervalMilliseconds: Int32 = 0,
        displayCount: Int = 1,
        requestsVirtualDisplays: Bool = false,
        streamResolution: AppleStreamResolution = .original,
        appleMediaTilesPerFrameOverride: UInt64? = nil,
        appleMediaBandwidthProfile: AppleMediaBandwidthProfile = .full,
        serverRendersCursor: Bool = false,
        connection: (any RFBConnection)? = nil,
        datagramProvider: AppleMediaDatagramProvider? = nil,
        securityPolicy: VNCSecurityPolicy = .automatic,
        certificateValidationHandler: VNCCertificateValidationHandler? = nil,
        appleSessionPreference: AppleSessionPreference = .shareConsole
    ) {
        self.appleSessionPreference = appleSessionPreference
        let environment = ProcessInfo.processInfo.environment
        self.runtimeEnvironment = environment
        self.appleMediaTilesPerFrameOverride = appleMediaTilesPerFrameOverride
        self.appleMediaBandwidthProfile = appleMediaBandwidthProfile
        #if DEBUG
        self.appleMediaDecodedRTPDumpPath = VNCDiagnostics.value(
            for: "ROOTSHELL_VNC_DUMP_DECODED_RTP", environment: environment)
        self.appleMediaDecodedRTPDumpIncludesTimestamps =
            VNCDiagnostics.isEnabled(
                "ROOTSHELL_VNC_DUMP_RTP_TIMED", environment: environment)
        self.appleMediaUDPDatagramDumpPath = VNCDiagnostics.value(
            for: "ROOTSHELL_VNC_DUMP_MEDIA_UDP", environment: environment)
        self.appleMediaOutgoingRTCPDumpPath = VNCDiagnostics.value(
            for: "ROOTSHELL_VNC_DUMP_OUTGOING_RTCP", environment: environment)
        #else
        self.appleMediaDecodedRTPDumpPath = nil
        self.appleMediaDecodedRTPDumpIncludesTimestamps = false
        self.appleMediaUDPDatagramDumpPath = nil
        self.appleMediaOutgoingRTCPDumpPath = nil
        #endif
        self.rctlEnabled = environment["ROOTSHELL_VNC_DISABLE_RCTL"] != "1"
        self.rateControlEnabled = !preferFullQualityVideo
            && environment["ROOTSHELL_VNC_DISABLE_RATE_CONTROL"] != "1"
        self.usesCustomTransport = connection != nil
        self.datagramProvider = datagramProvider
        self.tcp = connection ?? TCPConnection(host: host, port: port)
        // Suppress the cursor shape encodings once, here, before anything is
        // derived from the list. `preferredEncodings` is caller-supplied and
        // the default list carries the portable shapes, so a host that builds
        // this transport directly would otherwise still ask the server for a
        // pointer it has just said it wants drawn into the picture.
        let configuredEncodings = Self.suppressingCursorShapes(
            preferredEncodings ?? ConnectionStateMachine.defaultPreferredEncodings,
            when: serverRendersCursor)
        let shouldUseAppleDCT =
            configuredEncodings.contains(.appleMultiVariantScreenshare)
                && !configuredEncodings.contains(.appleH264)
        // 1104 stands in for "Apple classic adaptive profile" here. A
        // server-rendered cursor suppresses that encoding for an unrelated
        // reason, so accept the deliberate omission rather than silently
        // dropping back to plain framebuffer request pacing.
        let shouldUseAppleClassicAutoUpdate =
            !preferFullQualityVideo
                && !configuredEncodings.contains(.appleH264)
                && configuredEncodings.contains(.unknown(1105))
                && (configuredEncodings.contains(.unknown(1104))
                    || serverRendersCursor)
        self.stateMachine = ConnectionStateMachine(
            preferredPixelFormat: preferredPixelFormat,
            preferredEncodings: configuredEncodings,
            securityPolicy: securityPolicy,
            hasUsername: username?.isEmpty == false
        )
        self.dialHost = host
        self.appleMediaRemoteHost = host
        self.appleMediaRemoteAddressFamily = nil
        self.tlsIdentityHost = host
        self.port = port
        self.password = password
        self.username = username
        self.certificateValidationHandler = certificateValidationHandler
        self.requestedDisplayCount = min(2, max(1, displayCount))
        self.requestedFrameRate = max(1, min(120, targetFrameRate))
        self.requiresSRPForMacAuthentication = requiresSRPForMacAuthentication
        self.autoUpdateIntervalMilliseconds = max(0, autoUpdateIntervalMilliseconds)
        self.requestsVirtualDisplays = requestsVirtualDisplays
        self.requestedStreamResolution = streamResolution
        self.requestedAppleMediaStream = configuredEncodings.contains(.appleH264)
        self.appleDCTRequested = shouldUseAppleDCT
        self.appleClassicAutoUpdateRequested = shouldUseAppleClassicAutoUpdate
        self.serverRendersCursor = serverRendersCursor
        self.awaitingAppleDCTBootstrap = shouldUseAppleDCT

        var cont: AsyncStream<SessionEvent>.Continuation!
        self.events = AsyncStream<SessionEvent> { continuation in
            cont = continuation
        }
        self.continuation = SessionEventGate(cont)
    }

    // MARK: - Public API

    /// Start the connection and perform the RFB protocol handshake.
    ///
    /// After a successful handshake, a background read loop is started that
    /// processes incoming server messages and emits events.
    public func connect() async throws {
        log.info("Starting connection")

        isDisconnecting = false
        terminalDisconnectHandled = false
        handshakeComplete = false
        joinedSeparateSession = false
        framebufferBytesReceived = 0
        framebufferUpdateCount = 0
        framebufferRectCount = 0
        framebufferEncodingTraffic = [:]
        statsPreviousSample = nil
        lastAppleEncryptionInfo = nil
        connectionEstablishedNanos = 0
        lastControlChannelByteNanos = 0
        controlChannelBytesReceived = 0
        lastControlChannelSendNanos = 0
        controlChannelBytesSent = 0
        controlReadBuffer.removeAll(keepingCapacity: true)
        controlReadOffset = 0
        preRefreshPlaintext = 0
        preRefreshCiphertext = 0
        nativeReceiveProgress = nil
        standardStreamChannel = nil
        standardStreamCiphertext.removeAll(keepingCapacity: false)
        standardStreamCiphertextOffset = 0
        standardStreamServerPacketID = 0
        standardStreamClientPacketID = 0
        standardStreamPlaintextPrefix = nil
        requestedStandardStreamEncryption = false
        pendingStandardStreamKey = nil
        deferredServerInit = nil
        encryptedWriteFailure = nil
        disconnectRequested = false
        announcesStandardStreamEncryption = false
        appleSentKeyBlocks = AppleSentKeyBlocks()
        unacknowledgedUpdates = 0
        unacknowledgedUpdateBytesQueue.removeAll(keepingCapacity: true)
        unacknowledgedUpdateBytes = 0
        pendingAsyncStreamFramebufferUpdates = 0
        appleEncryptedInputCipher = nil
        await tcp.setDisconnectHandler { [weak self] error in
            Task { await self?.handleUnexpectedTCPDisconnect(error) }
        }

        // Transition state machine
        stateMachine.beginConnecting()
        emitState()

        // Establish TCP
        try await tcp.connect()
        if let connectedPeer = await tcp.remoteEndpointHost() {
            appleMediaRemoteHost = Self.selectAppleMediaRemoteHost(
                dialHost: dialHost,
                connectedPeer: connectedPeer)
            appleMediaRemoteAddressFamily = Self.selectAppleMediaRemoteAddressFamily(
                dialHost: dialHost,
                connectedPeer: connectedPeer)
            if appleMediaRemoteHost == connectedPeer {
                log.info("Apple media UDP peer matched to TCP peer \(connectedPeer)")
            } else {
                log.info(
                    "Apple media UDP retaining Tailscale hostname \(dialHost) "
                        + "instead of numeric TCP peer \(connectedPeer)")
            }
        } else if !usesCustomTransport {
            log.warning(
                "TCP transport did not expose its numeric peer; Apple media UDP "
                    + "will resolve \(dialHost) independently")
        }
        appleMediaNetworkProfile = AppleMediaNetworkProfile.detect(
            from: await tcp.pathCharacteristics(),
            remoteHost: dialHost)
        log.info(
            "Apple media bearer=\(appleMediaNetworkProfile.name) "
                + "initialBWE=\(Int(appleMediaNetworkProfile.initialCapacityBps / 1_000))kbps "
                + "screenTransport=local")
        let actions = stateMachine.handle(event: .connected)
        emitState()
        try await executeActions(actions)

        // Perform handshake
        try await performHandshake()
        if let progress = await (tcp as? TCPConnection)?.receiveProgress() {
            // Authentication can read directly from TCP. Align the two byte
            // counters once the session becomes the sole reader.
            let baseline = controlChannelBytesReceived
            nativeReceiveProgress = { baseline &+ progress() }
        }
        handshakeComplete = true
        connectionEstablishedNanos = DispatchTime.now().uptimeNanoseconds
        // Standard has no media graph to wait for: ask for the virtual
        // display before the first update so it arrives at the right size.
        if usesAppleVirtualDisplays, !requestAppleMediaStream,
           let pendingRemoteDisplaySize {
            try await sendAppleVirtualDisplaySize(pendingRemoteDisplaySize)
        }

        // Start the message read loop
        readTask = Task { [weak self] in
            await self?.readLoop()
        }
        if requestedStandardStreamEncryption {
            // Callers write as soon as this returns: settle encryption first.
            if disconnectRequested { throw CancellationError() }
            guard !isDisconnecting, !terminalDisconnectHandled else {
                throw VNCProtocolError.connectionClosed
            }
            do {
                try await awaitStreamKeyNegotiation()
            } catch is CancellationError where !disconnectRequested {
                // The caller gave up on a half-open session: end it.
                await disconnect()
                throw CancellationError()
            }
        }
    }

    /// Tailscale MagicDNS names deliberately keep the resolver in the UDP
    /// path. Replacing that endpoint identity with TCP's numeric peer leaves
    /// iOS cellular sessions connected but without symmetric high-performance
    /// UDP media. `PosixUDPChannel` resolves the retained name in the exact
    /// address family selected by TCP.
    static func selectAppleMediaRemoteHost(
        dialHost: String,
        connectedPeer: String?
    ) -> String {
        guard let connectedPeer else { return dialHost }
        if AppleMediaNetworkProfile.isTailscaleDNSHost(dialHost) {
            return dialHost
        }
        return connectedPeer
    }

    static func selectAppleMediaRemoteAddressFamily(
        dialHost: String,
        connectedPeer: String?
    ) -> PosixUDPAddressFamily? {
        guard AppleMediaNetworkProfile.isTailscaleDNSHost(dialHost),
              let connectedPeer else {
            return nil
        }
        return PosixUDPAddressFamily(numericHost: connectedPeer)
    }

    /// Send a key event to the server.
    public func sendKeyEvent(downFlag: Bool, key: UInt32) async throws {
        try await sendClientPayload { [self] in keyMessage(downFlag: downFlag, keysym: key) }
    }

    /// The input key for command 0x10, when this Mac server takes it.
    private var appleEncryptedInputKey: Data? {
        guard appleServerCapabilities?.supportsServerCommand(
            AppleEncryptedInput.messageType) == true else { return nil }
        return appleInputEncryptionKey ?? appleSessionKey
    }

    /// Reusable AES-128-ECB cipher matching the active input key.
    private func cachedAppleInputCipher() -> AppleEncryptedInputCipher? {
        guard let key = appleEncryptedInputKey else {
            appleEncryptedInputCipher = nil
            return nil
        }
        if let existing = appleEncryptedInputCipher, existing.key == key {
            return existing
        }
        let created = AppleEncryptedInputCipher(key: key)
        appleEncryptedInputCipher = created
        return created
    }

    /// Mac servers that take command 0x10 get keystrokes encrypted; the Mac
    /// maps the keysym exactly as for an RFB KeyEvent.
    private func keyMessage(downFlag: Bool, keysym: UInt32) -> Data {
        if let cipher = cachedAppleInputCipher(),
           let message = cipher.keyMessage(down: downFlag, keysym: keysym) {
            recordEncryptedInput(message, key: cipher.key)
            return message
        }
        return ClientMessage.keyEvent(downFlag: downFlag, key: keysym).serialize()
    }

    /// Remember the block of a 0x10 message that is under the session key.
    private func recordEncryptedInput(_ message: Data, key: Data) {
        guard key == appleSessionKey else { return }
        appleSentKeyBlocks.record(message.dropFirst(2))
    }

    /// Send a run of key/pointer events as one socket write. The queue-side
    /// coalescing already bounds the run length; batching what remains keeps
    /// a burst (typed text, pointer transitions) to a single send instead of
    /// one awaited write per 6-8 byte message.
    public func sendInputEvents(_ events: [ClientInputEvent]) async throws {
        guard !events.isEmpty else { return }
        for case .pointer(let buttonMask, _, _) in events {
            pointerButtonMask = buttonMask
        }
        try await sendClientPayload { [self] in
            var payload = Data()
            for event in events {
                switch event {
                case .key(let downFlag, let key):
                    payload.append(keyMessage(downFlag: downFlag, keysym: key))
                case .pointer(let buttonMask, let x, let y):
                    payload.append(pointerMessage(buttonMask: buttonMask, x: x, y: y))
                }
            }
            return payload
        }
    }

    /// Send a pointer (mouse/touch) event to the server.
    public func sendPointerEvent(buttonMask: UInt8, x: UInt16, y: UInt16) async throws {
        pointerButtonMask = buttonMask
        try await sendClientPayload { [self] in
            pointerMessage(buttonMask: buttonMask, x: x, y: y)
        }
    }

    /// Mac servers that take command 0x10 get the encrypted mouse event, which
    /// is also how the Mac learns which viewer owns a drag. Others get RFB's.
    private func pointerMessage(buttonMask: UInt8, x: UInt16, y: UInt16) -> Data {
        let x = streamScaling.desktopCoordinate(x)
        let y = streamScaling.desktopCoordinate(y)
        let wireButtonMask = Self.pointerButtonMaskForWire(
            buttonMask,
            serverVersion: stateMachine.negotiatedVersion)
        let now = DispatchTime.now().uptimeNanoseconds
        defer { lastPointerMessageNanos = now }
        if wireButtonMask & ~AppleEncryptedInput.buttonBits == 0,
           let cipher = cachedAppleInputCipher() {
            let delta = lastPointerMessageNanos == 0 ? 0 : (now &- lastPointerMessageNanos) / 1_000
            if let message = cipher.mouseMessage(
                buttons: wireButtonMask, x: x, y: y,
                timeDeltaMicroseconds: UInt32(clamping: delta)) {
                recordEncryptedInput(message, key: cipher.key)
                return message
            }
        }
        return ClientMessage.pointerEvent(
            buttonMask: wireButtonMask, x: x, y: y).serialize()
    }

    /// Apple RFB 3.889 uses native macOS button ordering: right is bit 1 and
    /// middle is bit 2. Keep the public API in standard RFB semantics and
    /// perform that adjustment only at the Apple wire boundary.
    static func pointerButtonMaskForWire(
        _ buttonMask: UInt8,
        serverVersion: ProtocolVersion?
    ) -> UInt8 {
        guard serverVersion?.isApple == true else { return buttonMask }
        let otherButtons = buttonMask & ~UInt8(0x06)
        let middleAsApple = (buttonMask & 0x02) << 1
        let rightAsApple = (buttonMask & 0x04) >> 1
        return otherButtons | middleAsApple | rightAsApple
    }

    /// Send precise scrolling when the Apple server explicitly advertises the
    /// command. Apple's Standard `0x1` ServerInit omits the structured command
    /// bitmap, but an RFB 3.889 server still implements the same precise-input
    /// extension used by its media connection. Conventional servers retain
    /// ordinary RFB wheel-button events.
    public func sendScrollEvent(_ event: AppleScrollEvent) async throws {
        var event = event
        event.x = streamScaling.desktopCoordinate(event.x)
        event.y = streamScaling.desktopCoordinate(event.y)
        if supportsApplePreciseInput {
            var payload = ClientMessage.appleScrollEvent(event).serialize()
            if event.momentumPhase == .none, event.scrollPhase != .none {
                payload.append(ClientMessage.appleGestureScrollEvent(
                    AppleGestureScrollEvent(
                        deltaX: Float(event.pointDeltaX),
                        deltaY: Float(event.pointDeltaY),
                        naturalScrolling: true,
                        gesturePhase: event.scrollPhase,
                        x: event.x,
                        y: event.y)
                ).serialize())
            }
            try await sendClientPayload(payload)
            return
        }

        let isAppleServer = stateMachine.negotiatedVersion?.isApple == true
        let wheelMasks = AppleScrollFallback.wheelButtonMasks(
            for: event,
            includeHorizontal: isAppleServer)
        guard !wheelMasks.isEmpty else { return }

        // RFB messages are self-framing on the TCP byte stream. Batch this
        // sample's press/release pairs so accelerated scrolling does not turn
        // into dozens of actor hops and socket writes while retaining every
        // individual wheel transition on the wire.
        var payload = Data(capacity: wheelMasks.count * 12)
        for wheelMask in wheelMasks {
            payload.append(ClientMessage.pointerEvent(
                buttonMask: Self.pointerButtonMaskForWire(
                    pointerButtonMask | wheelMask,
                    serverVersion: stateMachine.negotiatedVersion),
                x: event.x,
                y: event.y).serialize())
            payload.append(ClientMessage.pointerEvent(
                buttonMask: Self.pointerButtonMaskForWire(
                    pointerButtonMask,
                    serverVersion: stateMachine.negotiatedVersion),
                x: event.x,
                y: event.y).serialize())
        }
        try await sendClientPayload(payload)
    }

    /// Send the native begin/end gesture envelope for both Apple Standard and
    /// media connections. Conventional RFB servers have no equivalent message;
    /// their wheel fallback remains unchanged.
    public func sendGestureEvent(_ event: AppleGestureEvent) async throws {
        var event = event
        event.x = streamScaling.desktopCoordinate(event.x)
        event.y = streamScaling.desktopCoordinate(event.y)
        guard supportsApplePreciseInput else { return }
        try await sendClientPayload(
            ClientMessage.appleGestureEvent(event).serialize())
    }

    /// Sends magnification and its lifecycle envelope in input order.
    public func sendMagnifyEvent(_ event: AppleMagnifyEvent) async throws {
        var event = event
        event.x = streamScaling.desktopCoordinate(event.x)
        event.y = streamScaling.desktopCoordinate(event.y)
        guard AppleMagnifyEvent.isSupported(
            serverVersion: stateMachine.negotiatedVersion,
            capabilities: appleServerCapabilities
        ) else { return }
        try await sendClientPayload(Self.magnifyPayload(event))
    }

    static func magnifyPayload(_ event: AppleMagnifyEvent) -> Data {
        let sample = ClientMessage.appleMagnifyEvent(event).serialize()
        switch event.phase {
        case .began:
            return ClientMessage.appleGestureEvent(AppleGestureEvent(
                kind: .began, sourceSubtype: .scroll, x: event.x, y: event.y
            )).serialize() + sample
        case .changed:
            return sample
        case .ended, .cancelled:
            return sample + ClientMessage.appleGestureEvent(AppleGestureEvent(
                kind: .ended, sourceSubtype: .scroll, x: event.x, y: event.y
            )).serialize()
        }
    }

    private var supportsApplePreciseInput: Bool {
        Self.shouldUseApplePreciseInput(
            serverVersion: stateMachine.negotiatedVersion,
            capabilities: appleServerCapabilities)
    }

    static func shouldUseApplePreciseInput(
        serverVersion: ProtocolVersion?,
        capabilities: AppleServerCapabilities?
    ) -> Bool {
        capabilities?.supportsServerCommand(
            AppleServerCapabilities.preciseScrollCommand) == true
            || serverVersion?.isApple == true
    }

    static func shouldUseApplePackedClipboard(
        capabilities: AppleServerCapabilities?
    ) -> Bool {
        capabilities?.supportsServerCommand(
            AppleClipboardProtocol.packedScrapMessageType) == true
    }

    /// Send clipboard content as richly as the server's clipboard protocol
    /// allows; legacy servers get the plain text, or nothing for images.
    public func sendClipboard(_ content: ClipboardContent) async throws {
        if Self.shouldUseApplePackedClipboard(
            capabilities: appleServerCapabilities) {
            // Compressing a large image must not hold the actor's read loop.
            let payload = try await Task.detached(priority: .userInitiated) {
                try AppleClipboardProtocol.packedMessage(content)
            }.value
            try await sendClientPayload(payload)
        } else if extendedClipboard != nil {
            try await sendExtendedClipboard(content)
        } else if let text = content.plainText {
            try await sendClientPayload(ClientMessage.clientCutText(text).serialize())
        }
    }

    public func sendClipboardText(_ text: String) async throws {
        try await sendClipboard(.text(text))
    }

    /// The representations this server can receive.
    public var clipboardContentSupport: ClipboardContentSupport {
        if Self.shouldUseApplePackedClipboard(
            capabilities: appleServerCapabilities) {
            return .all
        }
        if let extendedClipboard {
            return ExtendedClipboardProtocol.support(
                for: extendedClipboard.acceptedFormats)
        }
        return .plainText
    }

    public var supportsAppleFileUpload: Bool {
        AppleFileTransferProtocol.supportsUpload(appleServerCapabilities)
    }

    public var supportsAppleFileDownload: Bool {
        AppleFileTransferProtocol.supportsDownload(appleServerCapabilities)
    }

    /// Send one prebuilt file-transfer message on the control channel.
    public func sendAppleFileTransferMessage(_ message: Data) async throws {
        try await sendClientPayload(message)
    }

    public var supportsRemoteClipboardRequest: Bool {
        // These legacy pasteboard commands are part of Apple's RFB 3.889
        // dialect in both Standard and High Performance sessions. The newer
        // command bitmap is not authoritative for them and may omit them.
        stateMachine.negotiatedVersion?.isApple == true
            || extendedClipboard?.serverActions.contains(.request) == true
    }

    public var supportsRemoteSharedClipboardControl: Bool {
        stateMachine.negotiatedVersion?.isApple == true
            || extendedClipboard != nil
    }

    /// Ask the server for its current clipboard.
    public func requestRemoteClipboard() async throws {
        try await requestRemoteClipboard(forChangeNotice: false)
    }

    private func requestRemoteClipboard(forChangeNotice: Bool) async throws {
        guard supportsRemoteClipboardRequest else { return }
        if let extendedClipboard {
            let announced = extendedClipboard.announcedFormats ?? []
            let wanted = announced.isEmpty
                ? ExtendedClipboardProtocol.clientFormats
                : announced.intersection(ExtendedClipboardProtocol.clientFormats)
            guard !wanted.isEmpty else { return }
            try await sendClientPayload(
                ExtendedClipboardProtocol.clientMessage(.request(wanted)))
            return
        }
        appleClipboardRequestID = (appleClipboardRequestID &+ 1) & ~AppleClipboardRequestID.viewerBit
        let id = appleClipboardRequestID
        if reportsAppleClipboardReplies {
            continuation?.yield(.appleClipboardRequestStarted(id: id, changeNotice: forChangeNotice))
            // The viewer orders this read after clipboard writes already queued on its input pump.
            if forChangeNotice { return }
        }
        do {
            try await requestAppleClipboard(id: id)
        } catch {
            if reportsAppleClipboardReplies { continuation?.yield(.appleClipboardReply(id, nil)) }
            throw error
        }
    }

    /// Enable or disable automatic remote-clipboard updates: Apple's server
    /// notices, or requesting each ExtendedClipboard notify.
    public func setSharedClipboardEnabled(_ enabled: Bool) async throws {
        guard supportsRemoteSharedClipboardControl else { return }
        if extendedClipboard != nil {
            sharedClipboardEnabled = enabled
            return
        }
        let previousValue = sharedClipboardEnabled
        sharedClipboardEnabled = enabled
        do {
            try await sendClientPayload(
                AppleClipboardProtocol.autoPasteboardMessage(enabled: enabled))
        } catch {
            sharedClipboardEnabled = previousValue
            throw error
        }
    }

    /// Whether the server has advertised that it will accept curtain mode
    /// commands. Apple publishes this in DisplayInfo2 rather than the ServerInit
    /// command bitmap, and withdraws it when the session may not leave the
    /// console, so an absent DisplayInfo2 means "not offered".
    ///
    /// The remote Mac must have **Remote Management** enabled (System Settings ›
    /// General › Sharing). Plain Screen Sharing is not enough: such a server
    /// negotiates RFB 3.889 and sends DisplayInfo2 as usual but leaves the
    /// curtain bit clear forever, which is a correct "no", not a decode bug.
    /// Verified against a real Mac 2026-07-24.
    public var supportsCurtainMode: Bool {
        stateMachine.negotiatedVersion?.isApple == true
            && lastAppleRemoteSessionState?.curtainToggleAvailable == true
    }

    /// Hide or restore the remote session on the Mac's physical display.
    ///
    /// The note is shown on the curtained Mac and is only meaningful when
    /// enabling, matching Apple's client. Success is not acknowledged here: the
    /// server reports the resulting state in its next DisplayInfo2.
    public func setCurtainEnabled(
        _ enabled: Bool,
        message: String
    ) async throws {
        guard supportsCurtainMode else { return }
        try await sendClientPayload(
            AppleCurtainProtocol.sessionVisibilityMessage(
                visible: !enabled,
                message: enabled ? message : ""))
    }

    /// Number of distinct video RTP sources (screen bands) seen this session.
    public var videoSourceCount: Int {
        appleMediaVideoSSRCChannels.count
    }

    /// Diagnostic mapping from authenticated remote video SSRCs to negotiated
    /// receiver numbers (1 or 2).
    public var videoSourceReceiverIndexes: [Int] {
        appleMediaFeedbackRouteByRemoteSSRC.values
            .map(\.streamIndex)
            .sorted()
    }

    public var mediaAnswerStreamLengths: [Int] {
        appleMediaAnswerStreamLengths
    }

    public var mediaControlDiagnostic: String? {
        latestAppleMediaControlDiagnostic
    }

    /// Negotiated handshake facts. Meaningful once the connection reaches
    /// ServerInit; the encryption facet upgrades again when Apple's
    /// EncryptionInfo record and ComCryption channel arrive.
    public var handshakeInfo: TransportHandshakeInfo {
        let contentEncryption: VNCContentEncryption
        if stateMachine.selectedSecurityType == .vencrypt {
            contentEncryption = .tlsX509
        } else if standardStreamChannel != nil {
            contentEncryption = .appleComCryption(
                cipherMode: nil, keyLength: 128, mediaSRTP: false)
        } else if appleEncryptedControlChannel != nil {
            contentEncryption = .appleComCryption(
                cipherMode: lastAppleEncryptionInfo?.cipherMode,
                keyLength: lastAppleEncryptionInfo?.keyLength,
                mediaSRTP: appleMediaExpectsSRTP)
        } else {
            contentEncryption = .none
        }
        return TransportHandshakeInfo(
            serverReportedVersion: stateMachine.serverReportedVersion,
            negotiatedVersion: stateMachine.negotiatedVersion,
            offeredSecurityTypes: stateMachine.offeredSecurityTypes,
            selectedSecurityType: stateMachine.selectedSecurityType,
            contentEncryption: contentEncryption,
            appleServerCapabilities: appleServerCapabilities)
    }

    /// Live traffic statistics. The recent-rate window spans the time since
    /// the previous call (at most one sample per quarter second).
    public func statisticsSnapshot() -> TransportStatistics {
        let mediaPackets = UInt64(appleRCTLTotalPacketsReceived)
        let lostCumulative = appleMediaReceptionStats.values
            .reduce(UInt64(0)) { $0 + UInt64($1.confirmedLost) }
        let totalBytes = appleRCTLTotalBytesReceived &+ framebufferBytesReceived

        let nowNanos = DispatchTime.now().uptimeNanoseconds
        var recentInterval: TimeInterval?
        var recentBitrateKbps: Double?
        var recentPacketLossPercent: Double?
        if let previous = statsPreviousSample {
            let elapsed = Double(nowNanos &- previous.nanos) / 1_000_000_000
            if elapsed >= 0.25 {
                recentInterval = elapsed
                // These counters are not monotonic across a media restart:
                // a renegotiation or a teardown re-anchors them at zero. The
                // deltas were computed with wrapping subtraction, so a reset
                // between two samples produced a near-UInt64.max difference
                // and one capture logged bitrate=89769818264695kbps next to a
                // disconnect. Treat any backwards step as a re-anchor and
                // publish no rate for that window rather than a fictional one.
                let didReset = totalBytes < previous.bytes
                    || mediaPackets < previous.packets
                    || lostCumulative < previous.lost
                if !didReset {
                    recentBitrateKbps =
                        Double(totalBytes - previous.bytes) * 8 / elapsed / 1_000
                    let packetDelta = mediaPackets - previous.packets
                    let lostDelta = lostCumulative - previous.lost
                    let expected = packetDelta + lostDelta
                    if expected > 0 {
                        recentPacketLossPercent = Double(lostDelta) / Double(expected) * 100
                    }
                } else {
                    recentInterval = nil
                }
                statsPreviousSample = (nowNanos, totalBytes, mediaPackets, lostCumulative)
            }
        } else {
            statsPreviousSample = (nowNanos, totalBytes, mediaPackets, lostCumulative)
        }

        let nowSeconds = Double(nowNanos) / 1_000_000_000
        let controller = appleMediaRateController
        let encodingUsage = framebufferEncodingTraffic
            .map { EncodingUsage(encoding: $0.key, rectangles: $0.value.rectangles, bytes: $0.value.bytes) }
            .sorted { $0.bytes > $1.bytes }

        return TransportStatistics(
            isHighPerformanceMode: acceptedAppleMediaStream,
            mediaBytesReceived: appleRCTLTotalBytesReceived,
            mediaPacketsReceived: mediaPackets,
            audioPacketsReceived: UInt64(appleRCTLAudioPacketsReceived),
            packetsLostCumulative: lostCumulative,
            bandwidthEstimateKbps: controller.map { Double($0.bandwidthEstimateBps) / 1_000 },
            throughputKbps: controller.map { $0.throughputBps(now: nowSeconds) / 1_000 },
            queueDelayMilliseconds: controller.map { $0.peakQueueDelaySeconds * 1_000 },
            oneWayRelativeDelayMilliseconds: controller.map { $0.owrdSeconds * 1_000 },
            videoSourceCount: videoSourceCount,
            framebufferBytesReceived: framebufferBytesReceived,
            framebufferUpdateCount: framebufferUpdateCount,
            framebufferRectCount: framebufferRectCount,
            encodingUsage: encodingUsage,
            recentInterval: recentInterval,
            recentBitrateKbps: recentBitrateKbps,
            recentPacketLossPercent: recentPacketLossPercent,
            secondsSinceControlChannelByte:
                Self.secondsSince(lastControlChannelByteNanos, now: nowNanos),
            controlChannelBytesReceived: controlChannelBytesReceived,
            secondsSinceControlChannelSend:
                Self.secondsSince(lastControlChannelSendNanos, now: nowNanos),
            controlChannelBytesSent: controlChannelBytesSent,
            secondsSinceVideoRTPPacket:
                Self.secondsSince(appleMediaLastVideoIngestNanos, now: nowNanos),
            connectionUptime:
                Self.secondsSince(connectionEstablishedNanos, now: nowNanos))
    }

    public var currentAppleMediaTilesPerFrame: Int {
        activeAppleMediaTilesPerFrame
    }

    /// Buffered RTP still belongs to the negotiated stream while a display
    /// request is configuring a different tile count for the next offer.
    package var appleMediaDecoderTilesPerFrame: Int {
        appleMediaGenerationTracker.generation == 0
            ? activeAppleMediaTilesPerFrame : negotiatedMediaTilesPerFrame
    }

    /// Whether the Mac's capture is too large for one picture, the only case in
    /// which a one-picture stream without video should retry with four tiles.
    public var appleMediaCaptureExceedsOnePicture: Bool {
        !AppleMediaVideoMode.fitsOnePicture(totalLumaSamples: appleMediaActiveCaptureLumaSamples)
    }

    /// Install the in-session media-generation boundary callback. This is
    /// separate from connection state: a display resize renegotiates AVC while
    /// the RFB session and its input/control channel remain alive.
    public func setAppleMediaGenerationSink(
        _ sink: (@Sendable (UInt64, Int) -> Void)?
    ) {
        appleMediaGenerationSink = sink
    }

    /// Register for future transitions and initialize a late decoder in one
    /// actor turn, before any buffered video can drain to it.
    package func installAppleMediaGenerationSink(
        initializingDecoder initialize: @Sendable (UInt64, Int) -> Void,
        onChange: @escaping @Sendable (UInt64, Int) -> Void
    ) {
        appleMediaGenerationSink = onChange
        // A delayed offer handler starts its manager at generation one.
        if appleMediaGenerationTracker.generation > 1 {
            initialize(appleMediaGenerationTracker.generation, negotiatedMediaTilesPerFrame)
        }
    }

    public func setAppleMediaSenderClockSink(
        _ sink: (@Sendable (AppleMediaSenderClockMapping) -> Void)?
    ) {
        appleMediaSenderClockSink = sink
        guard let sink else { return }
        // Sink installation can race the first Sender Report during stream
        // bootstrap. Replay the latest per-source mappings so exact A/V sync
        // does not wait for the server's next reporting interval.
        for timing in appleMediaSenderReports.values {
            sink(AppleMediaSenderClockMapping(
                remoteSSRC: timing.remoteSSRC,
                ntpTimestamp: timing.ntpTimestamp,
                rtpTimestamp: timing.rtpTimestamp))
        }
    }

    public func setAppleRemoteDisplaySizeSink(
        _ sink: (@Sendable (UInt16, UInt16) -> Void)?
    ) {
        appleRemoteDisplaySizeSink = sink
        if let sink, let size = unreportedAppleRemoteDisplaySize {
            unreportedAppleRemoteDisplaySize = nil
            sink(size.width, size.height)
        }
    }

    /// Reports whether every staged Apple virtual-display request has reached
    /// a media generation with all expected RTP sources. A complete decoded
    /// frame is still required by the UI before input is considered safe.
    public func setAppleRemoteDisplayResizeSettledSink(
        _ sink: (@Sendable (Bool) -> Void)?
    ) {
        appleRemoteDisplayResizeSettledSink = sink
        sink?(isAppleRemoteDisplayResizeSettled)
    }

    /// Install an off-MainActor consumer for framebuffer updates. When the
    /// closure returns `true`, the transport skips yielding `.framebufferUpdate`
    /// onto `events` (unless layout events accompanied the same update), letting
    /// decoding and credit return run without a MainActor round-trip.
    public func setFramebufferUpdateSink(
        _ sink: (@Sendable ([(FramebufferRect, Data)]) -> Bool)?
    ) {
        framebufferUpdateSink = sink
    }

    /// Request a framebuffer update from the server.
    public func requestFramebufferUpdate(incremental: Bool) async throws {
        if appleAutoUpdateActive {
            // A type-3 request competes with the active type-9 subscription and
            // can make the server enqueue a second reference frame. Renewing
            // the subscription requests current geometry without creating a
            // parallel polling loop.
            try await requestAppleAutoUpdateRefresh()
            return
        }
        try await sendOneShotFramebufferUpdateRequest(incremental: incremental)
    }

    /// Only an active Standard type-9 subscription can be paused.
    public var canPauseFramebufferUpdates: Bool {
        appleAutoUpdateActive && !disconnectRequested && !terminalDisconnectHandled
    }

    /// Ask an Apple server to stop or resume sending framebuffer updates.
    /// Changes during a pause may be lost, so follow a resume with
    /// `requestFullFramebuffer()`. Returns false without a type-9 subscription.
    @discardableResult
    public func setFramebufferUpdatesPaused(_ paused: Bool) async throws -> Bool {
        guard canPauseFramebufferUpdates else { return false }
        // Compare at the serialized write boundary. An earlier pause or resume
        // might still be sending, and may fail before this request gets its turn.
        try await sendClientPayload { [self] in
            guard canPauseFramebufferUpdates else { throw VNCProtocolError.connectionClosed }
            guard framebufferUpdatesPaused != paused else { return Data() }
            return appleAutoFrameUpdateMessage(
                intervalMilliseconds: paused ? -1 : autoUpdateIntervalMilliseconds)
        }
        framebufferUpdatesPaused = paused
        return true
    }

    /// Ask for the whole picture once. `isFullFramebufferPending` stays true
    /// until fresh pixels cover every display and their refinements are decoded.
    public func requestFullFramebuffer() async throws {
        try await requestFullFramebuffer(id: UUID())
    }

    public var isFullFramebufferPending: Bool { fullRefresh?.finished == false }
    public var hasFullFramebufferBase: Bool { fullRefresh?.hasBase ?? true }

    private var refreshTargets: [AppleDCTCoverageRegion] {
        FullFramebufferRefresh.targets(
            width: fbWidth, height: fbHeight, displays: knownAppleDisplayLayout,
            screens: standardDesktopLayout?.screens ?? [])
    }

    private func restartFullRefreshIfNeeded() {
        guard let refresh = fullRefresh, !refresh.finished || refresh.needsSnapshot else { return }
        fullRefresh = FullFramebufferRefresh(
            id: refresh.id, targets: refreshTargets, needsSnapshot: refresh.needsSnapshot)
        resumeFramebufferCreditWaiterIfPossible()
    }

    private func releaseFullRefresh(_ id: UUID) {
        guard fullRefresh?.id == id else { return }
        fullRefresh = nil
        resumeFramebufferCreditWaiterIfPossible()
    }

    private func requestFullFramebuffer(
        id: UUID, deadline: ContinuousClock.Instant? = nil
    ) async throws {
        do {
            // Arm coverage after earlier writes drain but before sending. The
            // reply can arrive before the suspended socket write returns.
            try await sendClientPayload { [self] in
                try Task.checkCancellation()
                if let deadline, ContinuousClock.now >= deadline { throw CancellationError() }
                guard !disconnectRequested, !terminalDisconnectHandled else {
                    throw VNCProtocolError.connectionClosed
                }
                preRefreshPlaintext = controlBufferedCount
                preRefreshCiphertext = standardStreamCiphertext.count - standardStreamCiphertextOffset
                if let received = nativeReceiveProgress?(), received > controlChannelBytesReceived {
                    let queued = Int(received - controlChannelBytesReceived)
                    if standardStreamChannel == nil {
                        preRefreshPlaintext += queued
                    } else {
                        preRefreshCiphertext += queued
                    }
                }
                fullRefresh = FullFramebufferRefresh(
                    id: id, targets: refreshTargets, needsSnapshot: deadline != nil)
                resumeFramebufferCreditWaiterIfPossible()
                fullFramebufferRequestPending = false
                return ClientMessage.framebufferUpdateRequest(
                    incremental: false, x: 0, y: 0, width: fbWidth, height: fbHeight).serialize()
            }
            framebufferRequestSentNanos = DispatchTime.now().uptimeNanoseconds
        } catch {
            releaseFullRefresh(id)
            throw error
        }
    }

    /// A moving screen may never finish refining. Even then, wait for the
    /// consumer to decode the entire base before permitting a snapshot.
    package func withRefreshedFramebuffer<Image: Sendable>(
        until deadline: ContinuousClock.Instant,
        snapshot: @Sendable () async -> Image?
    ) async throws -> Image? {
        let id = UUID()
        defer { releaseFullRefresh(id) }
        return try await withTaskCancellationHandler {
            try await requestFullFramebuffer(id: id, deadline: deadline)
            while fullRefresh?.id == id, ContinuousClock.now < deadline {
                try Task.checkCancellation()
                if fullRefresh?.prepareSnapshot(at: .now, outstanding: unacknowledgedUpdates) == true {
                    let image = await snapshot()
                    guard fullRefresh?.id == id, fullRefresh?.finished == true else { return nil }
                    return image
                }
                try await Task.sleep(for: .milliseconds(5))
            }
            return nil
        } onCancel: {
            // A suspended write or renderer may outlive the caller's timeout.
            Task { await self.releaseFullRefresh(id) }
        }
    }

    private func sendOneShotFramebufferUpdateRequest(
        incremental: Bool
    ) async throws {
        let incremental = incremental && !fullFramebufferRequestPending
        fullFramebufferRequestPending = false
        let msg = ClientMessage.framebufferUpdateRequest(
            incremental: incremental,
            x: 0, y: 0,
            width: fbWidth,
            height: fbHeight
        )
        try await sendClientPayload(msg.serialize())
        framebufferRequestSentNanos = DispatchTime.now().uptimeNanoseconds
    }

    /// Acknowledge that the consumer finished decoding and presenting one
    /// framebuffer update. Standard RFB encodings carry persistent codec
    /// state, so updates must not be dropped; this credit return is the
    /// backpressure that bounds the undecoded backlog. With a single
    /// standard-RFB credit, the next request is deliberately
    /// deferred until this acknowledgement so stale frames cannot queue.
    public func finishFramebufferUpdate() async throws {
        try await finishFramebufferUpdate(decodedSuccessfully: true)
    }

    /// A failed decode still releases credit but cannot complete a refresh.
    public func finishFramebufferUpdate(decodedSuccessfully: Bool) async throws {
        try await completeFramebufferUpdate(fromDirectSink: false, decodedSuccessfully: decodedSuccessfully)
    }

    /// Acknowledge a framebuffer update delivered via `setFramebufferUpdateSink`.
    public func finishDirectFramebufferUpdate() async throws {
        try await finishDirectFramebufferUpdate(decodedSuccessfully: true)
    }

    /// Report the decode outcome of an update delivered to the direct sink.
    public func finishDirectFramebufferUpdate(decodedSuccessfully: Bool) async throws {
        try await completeFramebufferUpdate(fromDirectSink: true, decodedSuccessfully: decodedSuccessfully)
    }

    private func chargeFramebufferUpdate(payloadBytes: Int) {
        unacknowledgedUpdates += 1
        unacknowledgedUpdateBytesQueue.append(payloadBytes)
        unacknowledgedUpdateBytes += payloadBytes
    }

    private func completeFramebufferUpdate(fromDirectSink: Bool, decodedSuccessfully: Bool) async throws {
        unacknowledgedUpdates = max(0, unacknowledgedUpdates - 1)
        // Failed batches still return flow-control credit, but the old pixels
        // they left in the framebuffer must never certify a fresh snapshot.
        if decodedSuccessfully {
            fullRefresh?.acknowledge()
        } else if fullRefresh?.needsSnapshot == true {
            fullRefresh = nil
        } else {
            restartFullRefreshIfNeeded()
        }
        if !fromDirectSink {
            pendingAsyncStreamFramebufferUpdates = max(0, pendingAsyncStreamFramebufferUpdates - 1)
        }
        if !unacknowledgedUpdateBytesQueue.isEmpty {
            let released = unacknowledgedUpdateBytesQueue.removeFirst()
            unacknowledgedUpdateBytes = max(0, unacknowledgedUpdateBytes - released)
        }
        defer { resumeFramebufferCreditWaiterIfPossible() }

        if pendingAppleDCTAutoUpdateActivation {
            pendingAppleDCTAutoUpdateActivation = false
            let requestInitialFullFrame = pendingAppleDCTInitialFullFrameRequest
            pendingAppleDCTInitialFullFrameRequest = false
            deferredUpdateRequest = false
            appleAutoUpdateActive = true
            do {
                try await sendAppleAutoFrameUpdate()
                // Type 9 is change-gated and may initially emit only dirty
                // regions. Once it is active, a non-incremental type-3 request
                // produces the reference image that initializes untouched
                // framebuffer pixels as well.
                if requestInitialFullFrame {
                    try await sendOneShotFramebufferUpdateRequest(
                        incremental: false)
                }
            } catch {
                appleAutoUpdateActive = false
                pendingAppleDCTAutoUpdateActivation = true
                pendingAppleDCTInitialFullFrameRequest =
                    requestInitialFullFrame
                throw error
            }
            startAppleAutoUpdateRefreshTask()
            log.info("Enabled Apple DCT adaptive auto updates")
            return
        }

        if pendingAppleClassicAutoUpdateActivation {
            pendingAppleClassicAutoUpdateActivation = false
            deferredUpdateRequest = false
            appleAutoUpdateActive = true
            do {
                try await sendAppleAutoFrameUpdate()
            } catch {
                appleAutoUpdateActive = false
                pendingAppleClassicAutoUpdateActivation = true
                throw error
            }
            startAppleAutoUpdateRefreshTask()
            log.info("Enabled Apple classic auto updates")
            return
        }

        if appleAutoUpdateActive {
            deferredUpdateRequest = false
            return
        }

        if appleDCTRequested,
           awaitingAppleDCTBootstrap,
           stateMachine.negotiatedVersion?.isApple == true {
            deferredUpdateRequest = false
            try await requestFramebufferUpdate(incremental: false)
            return
        }

        guard deferredUpdateRequest else { return }
        deferredUpdateRequest = false
        try await requestFramebufferUpdate(incremental: true)
    }

    /// Only servers whose ServerInit bitmap lists command 29 get it; every
    /// other server keeps SetDesktopSize.
    private var usesAppleVirtualDisplays: Bool {
        appleServerCapabilities?.supportsServerCommand(
            AppleServerCapabilities.displayConfigurationCommand) == true
    }

    /// Turn HDR on or off for the Apple virtual display (Dynamic Resolution).
    /// Apple's viewer does this by sending the display configuration again with
    /// mode flag 0x1 on every mode; the server then switches the virtual display
    /// to its reference HDR mode and restarts the media in HDR. Returns false
    /// when nothing was sent (not supported, no change, or no virtual display
    /// yet: the flag then goes with the next display request).
    @discardableResult
    public func setVirtualDisplayHDR(_ enabled: Bool) async throws -> Bool {
        guard supportsVirtualDisplayHDR else { return false }
        guard virtualDisplayHDR != enabled else { return false }
        virtualDisplayHDR = enabled
        log.info("Virtual display HDR \(enabled ? "on" : "off") requested")
        guard let base = pendingRemoteDisplaySize ?? queuedVirtualDisplay ?? lastSentRemoteDisplaySize else {
            return false
        }
        do {
            _ = try await requestRemoteDisplaySize(
                pixelWidth: base.pixelWidth,
                pixelHeight: base.pixelHeight,
                pointWidth: base.pointWidth,
                pointHeight: base.pointHeight)
        } catch {
            // The Mac never got it. Unless a newer choice replaced this one,
            // forget it: asking again must send, and a resize must not carry it.
            if virtualDisplayHDR == enabled {
                virtualDisplayHDR = !enabled
                if pendingRemoteDisplaySize?.hdr == enabled {
                    pendingRemoteDisplaySize?.hdr = !enabled
                    if pendingRemoteDisplaySize == lastSentRemoteDisplaySize {
                        pendingRemoteDisplaySize = nil
                        emitAppleRemoteDisplayResizeSettled()
                    }
                }
            }
            throw error
        }
        return true
    }

    /// Whether this session can switch its virtual display to HDR: a High
    /// Performance session on a server with the display command. The Mac
    /// leaves a low-bandwidth (mode 5) HDR offer unanswered, so that profile
    /// stays SDR. Two virtual displays stay SDR too: switching sends the
    /// display request again, which they never do.
    public var supportsVirtualDisplayHDR: Bool {
        usesAppleVirtualDisplays
            && requestAppleMediaStream
            && appleMediaBandwidthProfile != .constrained
            && !requestsTwoAppleVirtualDisplays
    }

    /// The HDR choice the next display request carries.
    public var isVirtualDisplayHDRRequested: Bool { virtualDisplayHDR }

    /// Request one remote display matching the client viewport. Apple servers
    /// use the capability-gated virtual-display command behind Dynamic
    /// Resolution; regular servers use standard SetDesktopSize only after
    /// announcing ExtendedDesktopSize support.
    public func requestRemoteDisplaySize(
        pixelWidth: UInt16,
        pixelHeight: UInt16,
        pointWidth: UInt16,
        pointHeight: UInt16
    ) async throws -> RemoteDisplayResizeDisposition {
        let requested = PendingRemoteDisplaySize(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            pointWidth: pointWidth,
            pointHeight: pointHeight,
            hdr: virtualDisplayHDR)
        guard requested != (queuedVirtualDisplay ?? lastSentRemoteDisplaySize) else {
            // Returning to the size already sent drops a queued newer one.
            pendingRemoteDisplaySize = nil
            emitAppleRemoteDisplayResizeSettled()
            return usesAppleVirtualDisplays
                ? .appleVirtualDisplay
                : .standardSetDesktopSize
        }

        if requestsTwoAppleVirtualDisplays, sentAppleVirtualDisplay {
            // Apple's viewer never resizes two virtual displays.
            log.info(
                "Two virtual displays keep their size; not sending "
                    + "\(pixelWidth)x\(pixelHeight)")
            pendingRemoteDisplaySize = nil
            emitAppleRemoteDisplayResizeSettled()
            return .appleVirtualDisplay
        }
        pendingRemoteDisplaySize = requested
        emitAppleRemoteDisplayResizeSettled()
        if usesAppleVirtualDisplays, !requestAppleMediaStream {
            if !handshakeComplete {
                return .appleVirtualDisplay
            }
            if awaitedStandardVirtualDisplay != nil {
                log.info(
                    "Coalescing virtual display \(pixelWidth)x\(pixelHeight) "
                        + "while the previous display change is in flight")
                return .appleVirtualDisplay
            }
            try await sendAppleVirtualDisplaySize(requested)
            return .appleVirtualDisplay
        }
        if usesAppleVirtualDisplays {
            if !completedInitialAppleMediaNegotiation {
                log.info(
                    "Deferring staged virtual display \(pixelWidth)x\(pixelHeight) "
                        + "until initial Apple media negotiation completes")
                return .appleVirtualDisplay
            }
            // A resumed stream can need two generations, and a display request
            // must not take the second one for its own.
            if changingVirtualDisplay || appleMediaPause != .off {
                log.info(
                    "Coalescing virtual display \(pixelWidth)x\(pixelHeight) "
                        + "while media reconfiguration is in flight")
                return .appleVirtualDisplay
            }
            try await sendAppleVirtualDisplaySize(requested)
            return .appleVirtualDisplay
        }
        if standardDesktopLayout != nil {
            try await sendStandardDesktopSize(requested)
            return .standardSetDesktopSize
        }

        log.info(
            "Retaining client-sized display request \(pixelWidth)x\(pixelHeight) "
                + "until the server announces resize support")
        return .waitingForServerSupport
    }

    /// Disconnect from the server.
    public func disconnect() async {
        log.info("Disconnecting")
        // First: a key arriving during the display release must not let a
        // pending connect() succeed. The read loop stays up for that reply.
        disconnectRequested = true
        failDeferredAppleRefreshes(VNCProtocolError.connectionClosed)
        fullRefresh = nil
        streamScaleTimeout?.cancel()
        abandonStreamKeyNegotiation(throwing: CancellationError())
        await prepareVirtualDisplayRelease()
        // A second disconnect must not leave the first one waiting.
        finishVirtualDisplayRelease(confirmed: false)
        isDisconnecting = true
        terminalDisconnectHandled = true
        readTask?.cancel()
        readTask = nil
        appleAutoUpdateRefreshTask?.cancel()
        appleAutoUpdateRefreshTask = nil
        standardVirtualDisplayTimeoutTask?.cancel()
        standardVirtualDisplayTimeoutTask = nil
        // The Mac drops absolute control itself when the viewer leaves.
        absoluteControlActive = false
        absoluteControlReleaseTask?.cancel()
        absoluteControlReleaseTask = nil
        framebufferCreditWaiter?.resume()
        framebufferCreditWaiter = nil
        framebufferUpdateSink = nil
        controlReadBuffer.removeAll(keepingCapacity: false)
        controlReadOffset = 0
        unacknowledgedUpdateBytesQueue.removeAll(keepingCapacity: false)
        unacknowledgedUpdateBytes = 0
        appleEncryptedInputCipher = nil
        appleMediaGenerationSink = nil
        appleMediaSenderClockSink = nil
        appleRemoteDisplaySizeSink = nil
        unreportedAppleRemoteDisplaySize = nil
        displayRequests.withLock { $0 = (nil, nil) }
        appleRemoteDisplayResizeSettledSink = nil
        await stopAppleMediaUDP()
        await tcp.close()
        let actions = stateMachine.handle(event: .userRequestedDisconnect)
        emitState()
        for action in actions {
            await executeActionNoThrow(action)
        }
        continuation?.yield(.disconnected)
        continuation?.finish()
    }

    /// Terminate an operational connection when its session consumer can no
    /// longer preserve the ordered RFB stream. Unlike a user disconnect, this
    /// publishes the failure reason and drives the normal reconnect policy.
    package func terminateFromSessionConsumer(
        _ error: VNCProtocolError,
        origin: String
    ) async {
        await terminateUnexpectedConnection(error, origin: origin)
    }

    // MARK: - Handshake

    private func performHandshake() async throws {
        // Step 1: Read server protocol version (12 bytes)
        let versionData = try await readControlChannel(exactly: ProtocolVersion.wireSize)
        let serverVersion = try ProtocolVersion(data: versionData)
        log.info("Server version: \(serverVersion)")

        requestAppleMediaStream = requestedAppleMediaStream && serverVersion.isApple
        if requestAppleMediaStream, usesCustomTransport, datagramProvider == nil {
            throw VNCProtocolError.protocolViolation(
                "High Performance (UDP media) mode cannot run over a custom transport")
        }
        if requestedAppleMediaStream, !serverVersion.isApple {
            stateMachine.preferredEncodings = Self.portableEncodings(
                from: stateMachine.preferredEncodings,
                preferTight: true,
                serverRendersCursor: serverRendersCursor)
            log.info("Conventional RFB server detected; using portable Standard mode")
        } else if !serverVersion.isApple {
            stateMachine.preferredEncodings = Self.portableEncodings(
                from: stateMachine.preferredEncodings,
                preferTight: stateMachine.preferredEncodings.contains(.tight),
                serverRendersCursor: serverRendersCursor)
        }

        let actions1 = stateMachine.handle(event: .receivedProtocolVersion(serverVersion))
        emitState()
        try await executeActions(actions1)

        // Step 2: Read security types
        if serverVersion.isAtLeast(.v3_7) || serverVersion.isApple {
            try await readSecurityTypes37()
        } else {
            try await readSecurityTypes33()
        }

        // Step 3: Read security result
        // Apple auth types (30, 33, 36) have server-specific result handling.
        // For standard RFB 3.7, None alone omits SecurityResult; every
        // authenticating type, including VeNCrypt, must consume it before
        // ServerInit.
        let selectedType = stateMachine.selectedSecurityType
        if selectedType == .macAuthentication {
            // Type 33: MacAuthenticator reads its own auth result internally.
            // The server also sends a second VNC SecurityResult afterward.
            try await readSecurityResult(canReadReason: false)
        } else if selectedType == .apple30 || selectedType == .appleSRP {
            // Types 30 and 36 send a 4-byte result with no reason string.
            try await readSecurityResult(canReadReason: false)
        } else {
            let negotiatedVersion = stateMachine.negotiatedVersion ?? .v3_8
            if negotiatedVersion.isAtLeast(.v3_8) {
                try await readSecurityResult(canReadReason: true)
            } else if selectedType != SecurityType.none {
                try await readSecurityResult(canReadReason: false)
            }
        }

        // Step 4: Read ServerInit
        // Note: ClientInit (shared=1 byte) is sent by executeAction(.requestServerInit)
        // which is triggered by the state machine's authenticationSucceeded action.
        // We must NOT send it again here.
        try await readServerInit()
    }

    private func readSecurityTypes37() async throws {
        let countData = try await readControlChannel(exactly: 1)
        let count = Int(countData[countData.startIndex])

        if count == 0 {
            // Server rejected us; read the reason string
            let reason = try await readReasonString()
            throw VNCProtocolError.authenticationFailed(reason)
        }

        let typesData = try await readControlChannel(exactly: count)
        let types = typesData.map { SecurityType(rawValue: $0) }
        log.info("Server offers security types: \(types)")

        let actions = stateMachine.handle(event: .receivedSecurityTypes(types))
        emitState()
        try await executeActions(actions)
        try throwIfHandshakeFailed()

        // If we selected an authenticating type, perform the auth now
        if case .authenticating(let secType) = stateMachine.state {
            try await performAuthentication(secType)
        }
    }

    /// Whether the security type byte for the current auth has already been sent.
    /// For types 33 and 36, the authenticator combines it with the first message.
    private var securityTypeSentSeparately = true

    private func readSecurityTypes33() async throws {
        let secData = try await readControlChannel(exactly: 4)
        var reader = MessageReader(data: secData)
        let secTypeRaw = try reader.readUInt32()

        if secTypeRaw == 0 {
            let reason = try await readReasonString()
            throw VNCProtocolError.authenticationFailed(reason)
        }

        let secType = SecurityType(rawValue: UInt8(secTypeRaw & 0xFF))
        let actions = stateMachine.handle(
            event: .receivedServerSelectedSecurityType(secType))
        emitState()
        try await executeActions(actions)
        try throwIfHandshakeFailed()

        if case .authenticating(let st) = stateMachine.state {
            try await performAuthentication(st)
        }
    }

    private func throwIfHandshakeFailed() throws {
        guard case .failed(let error) = stateMachine.state else { return }
        throw error
    }

    /// The pseudo-encodings that ask a server to deliver the pointer as a
    /// separate shape instead of drawing it into the picture: the two portable
    /// RFB shapes and macOS's cached CursorImageAlpha records. Advertising any
    /// single one of them is enough to make the server withhold the pointer,
    /// so a server-rendered pointer means suppressing all four.
    private nonisolated static let cursorShapeEncodings: [Encoding] = [
        .cursor, .xCursor, .unknown(1104), .unknown(1100),
    ]

    /// Filters ``cursorShapeEncodings`` out of a list bound for the wire.
    ///
    /// Every list this session advertises passes through here rather than each
    /// site testing the flag on its own: the initial list is caller-supplied
    /// and the later rewrites are built from it, so a per-site condition would
    /// leave a way for one cursor encoding to survive.
    private nonisolated static func suppressingCursorShapes(
        _ encodings: [Encoding],
        when serverRendersCursor: Bool
    ) -> [Encoding] {
        guard serverRendersCursor else { return encodings }
        return encodings.filter { !cursorShapeEncodings.contains($0) }
    }

    private nonisolated static func portableEncodings(
        from configured: [Encoding],
        preferTight: Bool,
        serverRendersCursor: Bool = false
    ) -> [Encoding] {
        var result: [Encoding] = []
        func append(_ encoding: Encoding) {
            if !result.contains(encoding) { result.append(encoding) }
        }

        if preferTight {
            append(.tight)
            append(.lastRect)
        }
        for encoding in configured {
            switch encoding {
            case .tight, .lastRect, .zrle, .zlib, .copyRect, .raw:
                append(encoding)
            default:
                break
            }
        }
        append(.zrle)
        append(.zlib)
        append(.copyRect)
        append(.raw)
        append(.cursor)
        append(.xCursor)
        append(.desktopSize)
        append(.extendedDesktopSize)
        append(.extendedClipboard)
        // This list is a rewrite, not an addition, so the cursor fallbacks
        // have to be withheld here as well or a conventional server would
        // start sending shapes the configured list already declined.
        return suppressingCursorShapes(result, when: serverRendersCursor)
    }

    private func performAuthentication(_ securityType: SecurityType) async throws {
        let authenticator: Authenticator

        switch securityType {
        case .vncAuthentication:
            authenticator = VNCAuthenticator(password: password)
        case .apple30:
            authenticator = DHAuthenticator(
                username: username ?? "user",
                password: password
            )
        case .macAuthentication:
            var macAuth = MacAuthenticator(
                username: username ?? "user",
                password: password
            )
            macAuth.securityTypeAlreadySent = securityTypeSentSeparately
            macAuth.requiresSRP = requiresSRPForMacAuthentication
            authenticator = macAuth
        case .vencrypt:
            authenticator = VeNCryptAuthenticator(
                host: tlsIdentityHost,
                port: port,
                username: username,
                password: password,
                certificateValidationHandler: certificateValidationHandler
            )
        case .srp:
            authenticator = SRPAuthenticator(
                username: username ?? "user",
                password: password
            )
        case .appleSRP:
            var appleSRP = AppleSRPAuthenticator(
                username: username ?? "user",
                password: password
            )
            appleSRP.securityTypeAlreadySent = securityTypeSentSeparately
            authenticator = appleSRP
        case .none:
            // No authentication needed
            return
        default:
            throw VNCProtocolError.authenticationFailed(
                "Unsupported security type for authentication: \(securityType)")
        }

        let authResult = try await authenticator.authenticate(connection: tcp)
        appleSessionKey = authResult.appleSessionKey
        appleSentKeyBlocks.record(authResult.sentKeyBlocks)
        log.info("Authentication completed for \(securityType)")
    }

    private func readSecurityResult(canReadReason: Bool) async throws {
        let resultData = try await readControlChannel(exactly: 4)
        var reader = MessageReader(data: resultData)
        let result = try reader.readUInt32()

        if result == 0 {
            let actions = stateMachine.handle(event: .authenticationSucceeded)
            emitState()
            try await executeActions(actions)
        } else {
            var reason = "Authentication failed (result=\(result))"
            if canReadReason {
                if let reasonStr = try? await readReasonString() {
                    reason = reasonStr
                }
            }
            let actions = stateMachine.handle(event: .authenticationFailed(reason))
            emitState()
            for action in actions {
                await executeActionNoThrow(action)
            }
            throw VNCProtocolError.authenticationFailed(reason)
        }
    }

    /// A VNC password belongs to no account, so there is nobody to log in.
    private var wantsSeparateAppleSession: Bool {
        appleSessionPreference == .separateSession
            && stateMachine.selectedSecurityType != .vncAuthentication
    }

    private func sendClientInit() async throws {
        // 0x80 marks an Apple viewer so ServerInit carries the capability
        // prefix. 0x40 (media) adds session selection, which `readServerInit`
        // consumes before ordinary RFB negotiation.
        let flags: UInt8
        if requestAppleMediaStream {
            flags = 0xc1
        } else if stateMachine.negotiatedVersion?.isApple == true {
            // Without 0x40 the Mac asks no session question and
            // shares the other user's screen.
            flags = wantsSeparateAppleSession ? 0xc1 : 0x81
        } else {
            flags = 0x01
        }
        try await sendControlChannel(Data([flags]))
        log.debug("Sent ClientInit flags=0x\(String(flags, radix: 16))")
    }

    private func readServerInit() async throws {
        // Read the fixed-size portion: width(2) + height(2) + pixelFormat(16) + nameLength(4) = 24
        log.info("Reading ServerInit (\(ServerInit.minWireSize) bytes)...")
        let headerData = try await readControlChannel(exactly: ServerInit.minWireSize)
        log.debug("ServerInit raw header: \(headerData.map { String(format: "%02x", $0) }.joined(separator: " "))")
        var reader = MessageReader(data: headerData)
        let width = try reader.readUInt16()
        let height = try reader.readUInt16()
        try FramebufferSizeLimit.check(width: width, height: height)
        let pf = try reader.readPixelFormat()
        let nameLen = try reader.readUInt32()

        guard Int(nameLen) <= Self.maxTextFieldBytes else {
            throw oversizedPayloadError(
                Int(nameLen), limit: Self.maxTextFieldBytes, context: "ServerInit name")
        }
        let serverInitNameField = try await readControlChannel(exactly: Int(nameLen))
        var nameData = serverInitNameField
        if stateMachine.negotiatedVersion?.isApple == true,
           let capabilities = AppleServerCapabilities(
               serverInitNameField: serverInitNameField) {
            appleServerCapabilities = capabilities
            nameData = AppleServerCapabilities.desktopNameData(
                fromServerInitNameField: serverInitNameField)
            let preciseScroll = capabilities.supportsServerCommand(
                AppleServerCapabilities.preciseScrollCommand)
            let dynamicDisplay = capabilities.supportsServerCommand(
                AppleServerCapabilities.displayConfigurationCommand)
            log.info(
                "Apple ServerInit capabilities: flags=0x\(String(capabilities.serverFlags, radix: 16)) "
                    + "preciseScroll=\(preciseScroll) dynamicDisplay=\(dynamicDisplay)")
        } else {
            appleServerCapabilities = nil
        }
        let name = String(data: nameData, encoding: .utf8)
            ?? String(data: nameData, encoding: .isoLatin1)
            ?? ""

        let serverInit = ServerInit(
            framebufferWidth: width,
            framebufferHeight: height,
            pixelFormat: pf,
            name: name
        )

        self.fbWidth = width
        self.fbHeight = height
        usesDeferredAppleDisplayLayout = width == 0 || height == 0
        deferredAppleDisplayLayoutByID.removeAll(keepingCapacity: true)
        resetAppleDCTBootstrapCoverage()
        activeAppleMediaTilesPerFrame = selectedAppleMediaTilesPerFrame(
            pixelWidth: Int(width), pixelHeight: Int(height))
        self.pixelFormat = pf

        log.info("ServerInit: \(width)x\(height) '\(name)'")

        // High Performance answers the Mac's session question after
        // an account login too. Unread, the question was taken for screen data.
        let announcesSessionChoice = appleServerCapabilities?.announcesSessionSelection == true
        if appleSessionPreference == .separateSession, !announcesSessionChoice {
            log.info("Separate session wanted, but the Mac asks no session question; connecting to the screen")
        }
        if requestAppleMediaStream {
            if stateMachine.selectedSecurityType == .vncAuthentication || announcesSessionChoice {
                try await selectPasswordOnlyAppleSession()
            }
        } else if let appleServerCapabilities {
            if appleServerCapabilities.announcesSessionSelection {
                try await selectPasswordOnlyAppleSession()
            }
            // Viewer info enables state changes, including a user disconnect.
            if appleServerCapabilities.supportsServerCommand(
                AppleServerCapabilities.viewerInfoCommand) {
                try await sendControlChannel(ClientMessage.appleViewerInfo(
                    acceptedServerMessages: Self.standardAcceptedServerMessages
                ).serialize())
            }
        }

        // SetServerScaling needs a native size to validate the reply against.
        // A deferred ServerInit has no such size until a later update.
        streamScalingConfigurationDeferred = usesDeferredAppleDisplayLayout
        if streamScalingConfigurationDeferred {
            streamScaling = AppleStreamScaling()
        } else {
            try await configureStreamScaling()
        }
        let actions = stateMachine.handle(event: .receivedServerInit(serverInit))
        // Operational invites writes, so with encryption coming it is
        // published once that is settled, together with ServerInit.
        let mayEncrypt = canRequestStandardStreamEncryption
        if !mayEncrypt { emitState() }
        // High Performance still begins with the ordinary post-ServerInit
        // negotiation. `executeActions` flushes SetPixelFormat/SetEncodings
        // before the authentication-specific media setup. Password-only Pro
        // Mode then waits for encoding-1010 AVC message 1; keyed Apple auth
        // sends its legacy media configuration and request. Skipping the
        // ordinary actions leaves the control stream immediately desynchronized.
        try await executeActions(actions)

        if requestedStandardStreamEncryption {
            // The app writes only once connected: it hears of the session
            // when the stream's encryption is settled, not before.
            deferredServerInit = serverInit
            continuation?.hold()
        } else {
            if mayEncrypt { emitState() }
            continuation?.yield(.serverInit(serverInit))
        }
    }

    /// ClientInit mode `0xc1` adds a session-selection
    /// exchange when authentication type 2 supplied no Apple session key.
    /// Standard sessions run it only when ServerInit flags announce it.
    /// The server advertises the allowed session actions and its machine name,
    /// then expects a 74-byte selection command before SetEncodings/media setup.
    private func selectPasswordOnlyAppleSession() async throws {
        let lengthData = try await readControlChannel(exactly: 2)
        let payloadLength = Int(lengthData[lengthData.startIndex]) << 8
            | Int(lengthData[lengthData.startIndex + 1])
        guard payloadLength >= 10,
              payloadLength <= Self.maxAuxiliaryPayloadBytes else {
            throw oversizedPayloadError(
                payloadLength,
                limit: Self.maxAuxiliaryPayloadBytes,
                context: "Apple session list")
        }
        let payload = try await readControlChannel(exactly: payloadLength)
        let advertisementVersion = UInt16(payload[payload.startIndex]) << 8
            | UInt16(payload[payload.startIndex + 1])
        guard advertisementVersion == 1 else {
            throw VNCProtocolError.protocolViolation(
                "Unsupported Apple session selection version \(advertisementVersion)")
        }
        let actionMask = UInt32(payload[payload.startIndex + 2]) << 24
            | UInt32(payload[payload.startIndex + 3]) << 16
            | UInt32(payload[payload.startIndex + 4]) << 8
            | UInt32(payload[payload.startIndex + 5])
        // Prefer a direct console connection when the server offers it. Some
        // login states offer only action 0, which requests the current console
        // session through the same password-authenticated exchange.
        // Action 2 (a separate session) when the user chose it.
        let separate = wantsSeparateAppleSession
        guard let selection = AppleSessionAction.selection(
            offered: actionMask, separate: separate) else {
            throw VNCProtocolError.protocolViolation(separate
                ? "This Mac does not offer a separate session (actions 0x\(String(actionMask, radix: 16)))"
                : "Apple server offered no supported console session action")
        }

        var request = Data(repeating: 0, count: 74)
        request[0] = 0x00
        request[1] = 0x48 // 72-byte payload
        request[2] = 0x00
        request[3] = 0x01 // protocol version
        request[8] = selection // connect to the offered console session
        // This is only the viewer's display label. Keep it deterministic and
        // platform-neutral so the wire request is identical on macOS,
        // Mac Catalyst, iPhone, and iPad.
        let clientName = Data("rootshell".utf8)
        request.replaceSubrange(10..<(10 + clientName.count), with: clientName)
        try await sendControlChannel(request)

        let resultLengthData = try await readControlChannel(exactly: 2)
        let resultLength = Int(resultLengthData[resultLengthData.startIndex]) << 8
            | Int(resultLengthData[resultLengthData.startIndex + 1])
        guard resultLength >= 3,
              resultLength <= Self.maxAuxiliaryPayloadBytes else {
            throw oversizedPayloadError(
                resultLength,
                limit: Self.maxAuxiliaryPayloadBytes,
                context: "Apple session selection result")
        }
        let result = try await readControlChannel(exactly: resultLength)
        let resultVersion = UInt16(result[result.startIndex]) << 8
            | UInt16(result[result.startIndex + 1])
        let status = result[result.startIndex + 2]
        guard resultVersion == 1, status == 0 else {
            throw VNCProtocolError.protocolViolation(
                "Apple session selection failed (version=\(resultVersion), status=\(status))")
        }
        joinedSeparateSession = selection == AppleSessionAction.separateSession
        // The name field can hold the user at the screen: not logged.
        log.info("Selected Apple session action \(selection)")
    }

    private func readReasonString() async throws -> String {
        let lenData = try await readControlChannel(exactly: 4)
        var reader = MessageReader(data: lenData)
        let len = Int(try reader.readUInt32())
        guard len > 0 else { return "Unknown error" }
        guard len <= Self.maxTextFieldBytes else {
            throw oversizedPayloadError(
                len, limit: Self.maxTextFieldBytes, context: "Server failure reason")
        }
        let textData = try await readControlChannel(exactly: len)
        return String(data: textData, encoding: .utf8) ?? "Unknown error"
    }

    // MARK: - Message read loop

    /// Server messages `readLoop` parses. Advertising any other type in viewer
    /// info would let the server send one that ends the session.
    static let standardAcceptedServerMessages: [UInt8] = [
        0, 2, 3, 0x14,
        AppleFileTransferProtocol.uploadRequestMessageType,
        AppleClipboardProtocol.packedScrapMessageType,
        AppleFileTransferProtocol.dragMessageType,
        AppleFileTransferProtocol.fileCopyMessageType,
    ]

    private func readLoop() async {
        while !Task.isCancelled {
            await waitForFileTransferCredit()
            do {
                if acceptedAppleMediaStream, hasEncryptedAppleMediaControl {
                    try await drainAppleMediaControlRecord()
                    continue
                }

                // Classify at the first byte, after a possibly suspended read.
                // A partial old message stays old even if its tail arrives later.
                while controlBufferedCount == 0 {
                    try await fillControlBuffer(minimumNeeded: 1)
                }
                let refreshID = preRefreshPlaintext == 0 ? fullRefresh?.id : nil
                let typeData = consumeControlBuffer(1)
                let messageType = typeData[typeData.startIndex]

                switch messageType {
                case 0: // FramebufferUpdate
                    try await handleFramebufferUpdate(refreshID: refreshID)
                case 1: // SetColorMapEntries
                    try await handleSetColorMapEntries()
                case 2: // Bell
                    await handleBell()
                case 3: // ServerCutText
                    try await handleServerCutText()
                case AppleClipboardProtocol.packedScrapMessageType:
                    try await handleApplePackedClipboard()
                case 0x14:
                    let body = try await readControlChannel(exactly: 7)
                    await handleAppleStateChange(body)
                case AppleFileTransferProtocol.uploadRequestMessageType:
                    try await handleAppleUploadRequest()
                case AppleFileTransferProtocol.dragMessageType:
                    try await handleAppleDragOutReply()
                case AppleFileTransferProtocol.fileCopyMessageType:
                    try await handleAppleFileCopy()
                default:
                    log.warning("Unknown server message type: \(messageType)")
                    throw VNCProtocolError.protocolViolation(
                        "Unknown server message type: \(messageType)")
                }
            } catch is CancellationError {
                break
            } catch let error as VNCProtocolError {
                log.error("Read loop error: \(error.localizedDescription)")
                await terminateUnexpectedConnection(error)
                break
            } catch {
                log.error("Read loop error: \(error.localizedDescription)")
                let protocolError = VNCProtocolError.ioError(error.localizedDescription)
                await terminateUnexpectedConnection(protocolError)
                break
            }
        }
    }

    private func handleUnexpectedTCPDisconnect(_ error: VNCProtocolError) async {
        // During the handshake, the awaited read path owns error propagation
        // back to connect(). After ServerInit, this state callback is the
        // authoritative fallback when iOS resumes a suspended failed socket.
        guard handshakeComplete,
              !isDisconnecting,
              !terminalDisconnectHandled else { return }
        // A FIN can be reported before the reader consumes the final Apple
        // state change. Give it a chance to drain, retaining a bounded
        // fallback for stalled reads (e.g. while waiting for frame credit).
        if error == .connectionClosed, stateMachine.negotiatedVersion?.isApple == true {
            try? await Task.sleep(for: .milliseconds(250))
            guard !isDisconnecting, !terminalDisconnectHandled else { return }
        }
        log.error("TCP state reported connection loss: \(error.localizedDescription)")
        await terminateUnexpectedConnection(error, origin: "tcp-state")
    }

    /// Every control-channel read funnels through these two wrappers, so the
    /// liveness counters see real bytes rather than one tick per message.
    /// Counting only message-type bytes would report silence while a large
    /// framebuffer or clipboard payload was still streaming in, which is
    /// exactly the reading the disconnect diagnostics must not get wrong.
    ///
    /// Granularity is one read: a single very large `read(exactly:)` updates
    /// the timestamp only when it completes, because the byte stream does not
    /// expose partial progress.
    private var controlBufferedCount: Int {
        controlReadBuffer.count - controlReadOffset
    }

    private func consumeControlBuffer(_ count: Int) -> Data {
        if preRefreshPlaintext > 0 {
            preRefreshPlaintext = max(0, preRefreshPlaintext - count)
        }
        if controlReadOffset == 0 && count == controlReadBuffer.count {
            let result = controlReadBuffer
            controlReadBuffer = Data()
            return result
        }
        let start = controlReadBuffer.startIndex + controlReadOffset
        let result = controlReadBuffer.subdata(in: start..<(start + count))
        controlReadOffset += count
        if controlReadOffset == controlReadBuffer.count {
            controlReadBuffer.removeAll(keepingCapacity: true)
            controlReadOffset = 0
        } else if controlReadOffset > Self.controlReadCompactionThreshold {
            controlReadBuffer.removeSubrange(
                controlReadBuffer.startIndex..<(controlReadBuffer.startIndex + controlReadOffset))
            controlReadOffset = 0
        }
        return result
    }

    private func fillControlBuffer(minimumNeeded: Int) async throws {
        if let channel = standardStreamChannel {
            try await fillDecryptedControlBuffer(channel: channel)
            return
        }
        let requestSize = max(Self.controlReadChunkSize, minimumNeeded)
        let chunk = try await tcp.read(upTo: requestSize)
        noteControlChannelActivity(byteCount: chunk.count)
        guard !chunk.isEmpty else { return }
        if controlBufferedCount == 0 {
            controlReadBuffer = chunk
            controlReadOffset = 0
        } else {
            controlReadBuffer.append(chunk)
        }
    }

    /// Reads until a record yields plaintext, decrypting it straight into
    /// the read buffer. A partial record stays buffered.
    private func fillDecryptedControlBuffer(channel: AppleComCryptionChannel) async throws {
        if controlBufferedCount == 0 {
            controlReadBuffer.removeAll(keepingCapacity: true)
            controlReadOffset = 0
        }
        while true {
            // One record at a time: a key update must be parsed before the
            // records after it are decrypted.
            let consumedBefore = standardStreamCiphertextOffset
            let produced = try channel.decryptFramedRecords(
                in: standardStreamCiphertext,
                offset: &standardStreamCiphertextOffset,
                expectedPacketID: &standardStreamServerPacketID,
                appendingTo: &controlReadBuffer,
                maxRecords: 1)
            let consumedRecord = standardStreamCiphertextOffset != consumedBefore
            if consumedRecord, preRefreshCiphertext > 0 {
                // One record per iteration. A record that began before the
                // request cannot contain a reply to it, even if fragmented.
                preRefreshCiphertext = max(
                    0, preRefreshCiphertext - (standardStreamCiphertextOffset - consumedBefore))
                preRefreshPlaintext += produced
            }
            if standardStreamCiphertextOffset == standardStreamCiphertext.count {
                standardStreamCiphertext.removeAll(keepingCapacity: true)
                standardStreamCiphertextOffset = 0
            }
            if produced > 0 { return }
            if consumedRecord { continue }

            let chunk = try await tcp.read(upTo: Self.controlReadChunkSize)
            noteControlChannelActivity(byteCount: chunk.count)
            guard !chunk.isEmpty else { return }
            if standardStreamCiphertext.isEmpty {
                standardStreamCiphertext = chunk
            } else {
                if standardStreamCiphertextOffset > 0 {
                    // Only a partial record remains: drop the consumed prefix.
                    standardStreamCiphertext.removeSubrange(
                        standardStreamCiphertext.startIndex
                            ..< standardStreamCiphertext.startIndex + standardStreamCiphertextOffset)
                    standardStreamCiphertextOffset = 0
                }
                standardStreamCiphertext.append(chunk)
            }
        }
    }

    /// The server encrypts every message after the update that carried the
    /// stream key. A later key update (the 0x12 of a display release
    /// re-keys) applies to the records not yet decrypted.
    private func startStandardStreamEncryption(key: Data, iv: Data) async throws {
        let isRekey = standardStreamChannel != nil
        if !isRekey {
            // Bytes buffered past the update are already ciphertext.
            let start = controlReadBuffer.startIndex + controlReadOffset
            standardStreamCiphertext = Data(controlReadBuffer[start...])
            standardStreamCiphertextOffset = 0
            preRefreshCiphertext = preRefreshPlaintext
            preRefreshPlaintext = 0
            controlReadBuffer.removeAll(keepingCapacity: true)
            controlReadOffset = 0
        }
        standardStreamServerPacketID = 0
        standardStreamClientPacketID = 0
        standardStreamChannel = try AppleComCryptionChannel(key: key, iv: iv)
        // The Mac decrypts 0x10 input with the stream key from here on.
        appleInputEncryptionKey = key
        guard !isRekey else {
            log.info("Standard session stream key renewed")
            return
        }
        // Plaintext SetEncryption command 2: the Mac decrypts everything
        // after it, so it leads the first encrypted write.
        standardStreamPlaintextPrefix = ClientMessage.appleDecryptReceived.serialize()
        try await sendControlChannel(Data())
        // Announced once the update that carried the key is delivered: it
        // was read in plaintext, everything after it is encrypted.
        announcesStandardStreamEncryption = true
        log.info("Standard session switched to whole-stream encryption")
    }

    private func readControlChannel(exactly count: Int) async throws -> Data {
        guard count >= 0 else {
            throw VNCProtocolError.protocolViolation("Negative read length")
        }
        guard count <= TCPConnection.maxExactReadBytes else {
            throw VNCProtocolError.protocolViolation(
                "Server demanded a \(count)-byte read; refusing "
                    + "(stream desynchronized or hostile)")
        }
        guard count > 0 else { return Data() }
        guard handshakeComplete else {
            let data = try await tcp.read(exactly: count)
            noteControlChannelActivity(byteCount: data.count)
            return data
        }
        if controlBufferedCount >= count {
            return consumeControlBuffer(count)
        }
        if controlBufferedCount == 0 && count >= Self.controlReadChunkSize
            && standardStreamChannel == nil {
            let data = try await tcp.read(exactly: count)
            noteControlChannelActivity(byteCount: data.count)
            preRefreshPlaintext = max(0, preRefreshPlaintext - data.count)
            return data
        }
        while controlBufferedCount < count {
            try await fillControlBuffer(minimumNeeded: count - controlBufferedCount)
        }
        return consumeControlBuffer(count)
    }

    private func readControlChannel(upTo maxCount: Int) async throws -> Data {
        if handshakeComplete && controlBufferedCount > 0 {
            return consumeControlBuffer(min(controlBufferedCount, maxCount))
        }
        if let channel = standardStreamChannel {
            try await fillDecryptedControlBuffer(channel: channel)
            return consumeControlBuffer(min(controlBufferedCount, maxCount))
        }
        let data = try await tcp.read(upTo: maxCount)
        noteControlChannelActivity(byteCount: data.count)
        return data
    }

    /// Every server-declared payload length is bounds-checked (a plain
    /// integer comparison) before it turns into a `read(exactly:)`. A garbage
    /// 32-bit length (from a stream desync or a hostile server) otherwise
    /// makes the connection buffer gigabytes until the Data reallocation dies
    /// with a fatal assertion instead of a throwable error. This factory only
    /// runs in the failure branch, where the teardown path wants an error
    /// naming the offending message.
    private func oversizedPayloadError(
        _ length: Int,
        limit: Int,
        context: String
    ) -> VNCProtocolError {
        .protocolViolation(
            "\(context) declared \(length) payload bytes (limit \(limit)); "
                + "treating as stream desynchronization")
    }

    /// A tiled update can span several exact reads. Allow two Raw frames
    /// for overlap, with a floor for deferred geometry and a hard ceiling
    /// of one maximum supported 32-bit framebuffer.
    struct FramebufferUpdateBudget {
        let limit: Int
        private(set) var used = 0

        init(width: UInt16, height: UInt16, bytesPerPixel: Int) {
            let frameBytes = Int(width) * Int(height) * bytesPerPixel
            limit = min(FramebufferSizeLimit.maximumPixels * 4,
                        max(64 * 1024 * 1024, frameBytes * 2))
        }

        mutating func reserve(_ count: Int) throws {
            let remaining = limit - used
            guard count >= 0, count <= remaining else {
                throw VNCProtocolError.protocolViolation(
                    "Framebuffer update exceeds payload budget "
                        + "(requested \(count) bytes, \(remaining) remaining, limit \(limit))")
            }
            used += count
        }
    }

    private var framebufferUpdateBudget: FramebufferUpdateBudget {
        FramebufferUpdateBudget(
            width: fbWidth, height: fbHeight, bytesPerPixel: pixelFormat.bytesPerPixel)
    }

    /// Unsolicited updates can bypass request pacing. Keep at most the
    /// normal pipeline window alongside the update being assembled. Wait
    /// before starting it, since queued bytes may belong to a larger desktop
    /// and the decoder cannot return credit for a partial update.
    private func waitForPriorFramebufferUpdates() async {
        if unacknowledgedUpdateBytes >= maxAutoUpdateUnacknowledgedBytes {
            await waitForFramebufferCreditIfNeeded()
        }
    }

    private func readFramebufferPayload(
        exactly count: Int, budget: inout FramebufferUpdateBudget
    ) async throws -> Data {
        try budget.reserve(count)
        return try await readControlChannel(exactly: count)
    }

    /// Cursors, cursor caches, and cut text are small auxiliary payloads.
    private static let maxAuxiliaryPayloadBytes = 16 * 1024 * 1024

    /// Reason strings and desktop names are short human-readable text.
    private static let maxTextFieldBytes = 64 * 1024

    /// Outbound counterpart. TCP keepalive probes only start once the socket
    /// has been idle in *both* directions, so an inbound-only measure would
    /// call a session "starved" while our own input events were still keeping
    /// the connection warm, and point the diagnosis at the wrong cause.
    private func sendControlChannel(_ data: Data) async throws {
        try await sendControlChannel { data }
    }

    /// Writes go out one at a time in call order, and `build` runs only when
    /// its turn comes: a stateful cipher's records must reach the wire in the
    /// order they were encrypted, even across actor reentrancy or a
    /// transport that suspends before writing.
    private func sendControlChannel(building build: () throws -> Data) async throws {
        if controlSendInFlight {
            await withCheckedContinuation { controlSendWaiters.append($0) }
        }
        controlSendInFlight = true
        defer {
            if controlSendWaiters.isEmpty {
                controlSendInFlight = false
            } else {
                controlSendWaiters.removeFirst().resume()
            }
        }
        if let encryptedWriteFailure { throw encryptedWriteFailure }

        var wire = try build()
        if let channel = standardStreamChannel {
            // The plaintext switch command leads the first encrypted write.
            var records = standardStreamPlaintextPrefix ?? Data()
            standardStreamPlaintextPrefix = nil
            if !wire.isEmpty {
                standardStreamClientPacketID = try channel.appendFramedRecords(
                    of: wire, firstPacketID: standardStreamClientPacketID, to: &records)
            }
            wire = records
        }
        guard !wire.isEmpty else { return }
        let chainsCipherState = standardStreamChannel != nil || appleMediaComCryptionChannel != nil
        do {
            try await tcp.send(wire)
        } catch {
            if chainsCipherState {
                // The CBC chain and packet ID already moved past a record the
                // Mac never got: nothing later can decrypt, so end the session.
                let failure = (error as? VNCProtocolError) ?? .ioError(error.localizedDescription)
                encryptedWriteFailure = failure
                log.error("Encrypted write failed; ending the session: \(failure.localizedDescription)")
                await terminateUnexpectedConnection(failure, origin: "encrypted-write")
            }
            throw error
        }
        lastControlChannelSendNanos = DispatchTime.now().uptimeNanoseconds
        controlChannelBytesSent &+= UInt64(wire.count)
    }

    private func noteControlChannelActivity(byteCount: Int) {
        guard byteCount > 0 else { return }
        lastControlChannelByteNanos = DispatchTime.now().uptimeNanoseconds
        controlChannelBytesReceived &+= UInt64(byteCount)
    }

    private static func secondsSince(_ nanos: UInt64, now: UInt64) -> Double? {
        guard nanos != 0, now >= nanos else { return nil }
        return Double(now &- nanos) / 1_000_000_000
    }

    private static func format(_ seconds: Double?) -> String {
        guard let seconds else { return "never" }
        return String(format: "%.1fs", seconds)
    }

    /// One line that explains an unsolicited teardown well enough to act on.
    ///
    /// The three causes that produce the same "Connection interrupted" card are
    /// only distinguishable here: a keepalive verdict on a socket idle in both
    /// directions (long `sinceControlByte` *and* `sinceControlSend`, with
    /// `posix(ETIMEDOUT)`), a peer-initiated close, or a protocol parse failure
    /// (the error names the message or encoding). Media liveness is included
    /// because in High Performance mode a healthy UDP stream alongside a dead
    /// TCP channel is itself the finding.
    private func logDisconnectSummary(_ error: VNCProtocolError, origin: String) async {
        let now = DispatchTime.now().uptimeNanoseconds
        let path = await tcp.pathCharacteristics()
        let interface = path.map { characteristics -> String in
            var description = String(describing: characteristics.interface)
            if characteristics.isExpensive { description += ",expensive" }
            if characteristics.isConstrained { description += ",constrained" }
            return description
        } ?? "unknown"

        log.error(
            "Connection terminated: origin=\(origin) "
                + "error=\(error.localizedDescription) "
                + "connectedFor=\(Self.format(Self.secondsSince(connectionEstablishedNanos, now: now))) "
                + "sinceControlByte=\(Self.format(Self.secondsSince(lastControlChannelByteNanos, now: now))) "
                + "sinceControlSend=\(Self.format(Self.secondsSince(lastControlChannelSendNanos, now: now))) "
                + "controlBytesIn=\(controlChannelBytesReceived) "
                + "controlBytesOut=\(controlChannelBytesSent) "
                + "sinceVideoRTP=\(Self.format(Self.secondsSince(appleMediaLastVideoIngestNanos, now: now))) "
                + "highPerformance=\(acceptedAppleMediaStream) "
                + "videoSources=\(appleMediaVideoSSRCChannels.count) "
                + "interface=\(interface)")
    }

    private func terminateUnexpectedConnection(
        _ error: VNCProtocolError,
        origin: String = "read-loop"
    ) async {
        guard !isDisconnecting, !terminalDisconnectHandled else { return }
        terminalDisconnectHandled = true
        failDeferredAppleRefreshes(error)
        fullRefresh = nil
        streamScaleTimeout?.cancel()
        // Only the task that starts teardown publishes the cause. Closing TCP
        // can fail a pending read or write before we emit .disconnected.
        continuation?.yield(.error(error))
        finishVirtualDisplayRelease(confirmed: false)
        abandonStreamKeyNegotiation(throwing: error)
        await logDisconnectSummary(error, origin: origin)
        readTask?.cancel()
        appleAutoUpdateRefreshTask?.cancel()
        appleAutoUpdateRefreshTask = nil
        absoluteControlActive = false
        absoluteControlReleaseTask?.cancel()
        absoluteControlReleaseTask = nil
        framebufferCreditWaiter?.resume()
        framebufferCreditWaiter = nil
        framebufferUpdateSink = nil
        controlReadBuffer.removeAll(keepingCapacity: false)
        controlReadOffset = 0
        unacknowledgedUpdateBytesQueue.removeAll(keepingCapacity: false)
        unacknowledgedUpdateBytes = 0
        appleEncryptedInputCipher = nil
        _ = stateMachine.handle(event: .connectionLost(error))
        emitState()
        await stopAppleMediaUDP()
        await tcp.close()
        // Only a plain end of the stream, not a network error.
        if joinedSeparateSession, error == .connectionClosed {
            continuation?.yield(.appleSeparateSessionEnded)
        }
        continuation?.yield(.disconnected)
        continuation?.finish()
    }

    private func readFramebufferRect(
        from reader: inout MessageReader, requestGeneration: UInt64
    ) throws -> FramebufferRect {
        var rect = try FramebufferRect(reader: &reader)
        if rect.isSuccessfulDesktopResize, requestAppleMediaStream,
           requestsVirtualDisplays, requestedDisplayCount == 1,
           usesAppleVirtualDisplays {
            rect.virtualDisplayRequestGeneration = requestGeneration
        }
        return rect
    }

    private func isCurrentResize(_ rect: FramebufferRect) -> Bool {
        guard let generation = rect.virtualDisplayRequestGeneration else { return true }
        return generation >= displayRequestGeneration
    }

    private func handleFramebufferUpdate(refreshID: UUID?) async throws {
        let displayAtStart = activeAppleDisplayID
        let requestGeneration = displayRequestGeneration
        readingFramebufferUpdate = true
        defer { readingFramebufferUpdate = false }
        // A resize during the credit wait or a later read belongs to the
        // next update. Use this geometry for every rectangle in this one.
        var budget = framebufferUpdateBudget
        let maxFramebufferPayloadBytes = min(budget.limit, TCPConnection.maxExactReadBytes)
        // Zlib, ZRLE and Apple Adaptive DCT retain the four-byte prefix.
        let maxLengthPrefixedFramebufferPayloadBytes = min(budget.limit, TCPConnection.maxExactReadBytes - 4)
        await waitForPriorFramebufferUpdates()
        let transferStart = DispatchTime.now().uptimeNanoseconds
        // padding(1) + numberOfRectangles(2) = 3 bytes
        let headerData = try await readControlChannel(exactly: 3)
        let rectCount = UInt16(headerData[headerData.startIndex + 1]) << 8
                      | UInt16(headerData[headerData.startIndex + 2])

        var rectsWithData: [(FramebufferRect, Data)] = []
        rectsWithData.reserveCapacity(Int(rectCount))
        var updatePayloadBytes = 0
        var pendingResize: FramebufferRect?
        var classicAppleDisplayLayout: [AppleDisplayInfo] = []
        var completeAppleDisplayLayout: [AppleDisplayInfo]?
        let previousLayout = knownAppleDisplayLayout
        var emittedLayoutEvent = false

        for _ in 0..<rectCount {
            let rectData = try await readControlChannel(exactly: FramebufferRect.wireSize)
            var reader = MessageReader(data: rectData)
            let rect = try readFramebufferRect(from: &reader, requestGeneration: requestGeneration)

            // TightVNC-compatible servers may declare 0xffff rectangles and
            // terminate the update with LastRect. It is header-only and must
            // stop parsing immediately or the next server message is mistaken
            // for another rectangle header.
            if rect.encoding == .lastRect {
                break
            }

            let pixelData: Data

            switch rect.encoding {
            case .raw:
                let byteCount = Int(rect.width) * Int(rect.height) * pixelFormat.bytesPerPixel
                guard byteCount <= maxFramebufferPayloadBytes else {
                    throw oversizedPayloadError(
                        byteCount, limit: maxFramebufferPayloadBytes,
                        context: "Raw rect \(rect.width)x\(rect.height)")
                }
                if byteCount > 0 {
                    pixelData = try await readFramebufferPayload(exactly: byteCount, budget: &budget)
                } else {
                    pixelData = Data()
                }

            case .zlib, .zrle:
                // Wire format: UInt32 compressedLength, then compressedLength bytes.
                // We read the length prefix + compressed data and forward both to the
                // renderer so it can decompress using its persistent zlib stream.
                let lenData = try await readFramebufferPayload(exactly: 4, budget: &budget)
                let compressedLen = Int(lenData[lenData.startIndex]) << 24
                    | Int(lenData[lenData.startIndex + 1]) << 16
                    | Int(lenData[lenData.startIndex + 2]) << 8
                    | Int(lenData[lenData.startIndex + 3])
                guard compressedLen <= maxLengthPrefixedFramebufferPayloadBytes else {
                    throw oversizedPayloadError(
                        compressedLen, limit: maxLengthPrefixedFramebufferPayloadBytes,
                        context: "\(rect.encoding.displayName) rect")
                }
                let compressedData = compressedLen > 0
                    ? try await readFramebufferPayload(exactly: compressedLen, budget: &budget)
                    : Data()
                // Forward length prefix + compressed bytes so the renderer can parse
                var fullPayload = Data(capacity: 4 + compressedLen)
                fullPayload.append(lenData)
                fullPayload.append(compressedData)
                pixelData = fullPayload

            case .tight:
                pixelData = try await readTightRectanglePayload(rect: rect, budget: &budget)

            case .appleMultiVariantScreenshare:
                // Apple Adaptive DCT (1011) is framed as a big-endian UInt32
                // byte count followed by one self-typed codec message.
                let lengthData = try await readFramebufferPayload(exactly: 4, budget: &budget)
                let length = Int(lengthData[lengthData.startIndex]) << 24
                    | Int(lengthData[lengthData.startIndex + 1]) << 16
                    | Int(lengthData[lengthData.startIndex + 2]) << 8
                    | Int(lengthData[lengthData.startIndex + 3])
                guard length <= maxLengthPrefixedFramebufferPayloadBytes else {
                    throw oversizedPayloadError(
                        length, limit: maxLengthPrefixedFramebufferPayloadBytes,
                        context: "Apple Adaptive DCT record")
                }
                if length > 0 {
                    let body = try await readFramebufferPayload(exactly: length, budget: &budget)
                    var fullPayload = Data(capacity: 4 + length)
                    fullPayload.append(lengthData)
                    fullPayload.append(body)
                    pixelData = fullPayload
                } else {
                    pixelData = lengthData
                }

            case .copyRect:
                // 4 bytes: srcX(2) + srcY(2)
                pixelData = try await readFramebufferPayload(exactly: 4, budget: &budget)

            case .desktopSize:
                pixelData = Data()

            case .extendedDesktopSize:
                // ExtendedDesktopSize is not payload-free: one count byte and
                // three padding bytes are followed by 16 bytes per screen.
                // Consume it in full or the next RFB message begins mid-layout.
                var payload = try await readFramebufferPayload(
                    exactly: ExtendedDesktopSizePayload.headerWireSize, budget: &budget)
                let payloadSize = ExtendedDesktopSizePayload.wireSize(screenCount: payload[payload.startIndex])
                let remaining = payloadSize - ExtendedDesktopSizePayload.headerWireSize
                if remaining > 0 {
                    payload.append(try await readFramebufferPayload(exactly: remaining, budget: &budget))
                }
                let layout = try ExtendedDesktopSizePayload(data: payload)
                if try await noteStandardDesktopSizeSupport(layout, in: rect) {
                    continuation?.yield(.desktopLayout(layout))
                    emittedLayoutEvent = true
                }
                pixelData = payload

            case .encryptionInfo:
                // Apple encryption pseudo-encoding: read 8 bytes
                let eiData = try await readFramebufferPayload(exactly: 8, budget: &budget)
                var eiReader = MessageReader(data: eiData)
                let info = try AppleEncryptionInfo(reader: &eiReader)
                lastAppleEncryptionInfo = info
                continuation?.yield(.encryptionInfo(info))
                // Feed to state machine for response path (Finding 6)
                let eiActions = stateMachine.handle(event: .receivedEncryptionInfo(info))
                try await executeActions(eiActions)
                pixelData = Data()

            case .serverDisplayInfo:
                // Apple display info pseudo-encoding: read 24 bytes
                let diData = try await readFramebufferPayload(exactly: 24, budget: &budget)
                var diReader = MessageReader(data: diData)
                let info = try AppleDisplayInfo(reader: &diReader)
                classicAppleDisplayLayout.append(info)
                // Preserve the original public per-record event contract.
                // The batched layout event below is additive and is used for
                // atomic topology replacement/geometry recovery.
                continuation?.yield(.displayInfo(info))
                // Wait for the chosen display's record. The
                // fallback after the update covers a display that is gone.
                if preferredAppleDisplayID == nil
                    || preferredAppleDisplayID == info.displayIndex {
                    try await sendAppleStandardDisplaySelectionIfNeeded(
                        display: info)
                }
                // Feed to state machine (informational, no response)
                let _ = stateMachine.handle(event: .receivedAppleDisplayInfo(info))
                pixelData = Data()

            case .mediaStreamOffer:
                // Apple RFBMediaStreamMessage1: current macOS payload is 36 bytes.
                let offerData = try await readFramebufferPayload(
                    exactly: AppleMediaStreamOffer.wirePayloadSize, budget: &budget)
                // The first offer answers our SetEncryption; only a later one
                // can confirm a display release's own 0x12.
                let answersSetEncryption = deferredServerInit != nil
                if requestedStandardStreamEncryption {
                    try noteStandardStreamKey(offerData)
                }
                if !requestedStandardStreamEncryption
                    || (virtualDisplayReleaseRequested && !answersSetEncryption) {
                    try await handleAppleMediaStreamOfferPayload(offerData)
                }
                pixelData = offerData

            case .appleH264:
                // In password-only capability mode macOS carries the initial
                // media-stream message 1 inside encoding 1010, prefixed by a
                // UInt16 payload size. It is not a payload-free marker.
                var payload = try await readFramebufferPayload(exactly: 2, budget: &budget)
                let length = Int(payload[payload.startIndex]) << 8
                    | Int(payload[payload.startIndex + 1])
                guard length <= Self.maxAuxiliaryPayloadBytes else {
                    throw oversizedPayloadError(
                        length,
                        limit: Self.maxAuxiliaryPayloadBytes,
                        context: "Apple HEVC control rectangle")
                }
                if length > 0 {
                    payload.append(try await readFramebufferPayload(exactly: length, budget: &budget))
                }
                let offerData = Data(payload.dropFirst(2))
                var avcPayload = Data([0x00, 0x00, 0x03, 0xf2])
                avcPayload.append(payload)
                let handledAVCMessage = try await
                    handleAppleAVCServerMediaMessageIfPresent(avcPayload)
                try await sendAppleMediaPostAnswerViewerInfoIfNeeded(for: avcPayload)
                if !handledAVCMessage,
                   offerData.count == AppleMediaStreamOffer.wirePayloadSize,
                   findAppleAVCMediaMessage(in: avcPayload)?.messageType != 2 {
                    try await handleAppleMediaStreamOfferPayload(offerData)
                }
                pixelData = payload

            case .cursor:
                // Cursor pseudo-encoding: pixel data + bitmask
                let pixelBytes = Int(rect.width) * Int(rect.height) * pixelFormat.bytesPerPixel
                let maskBytes = Int((Int(rect.width) + 7) / 8) * Int(rect.height)
                let totalBytes = pixelBytes + maskBytes
                guard totalBytes <= Self.maxAuxiliaryPayloadBytes else {
                    throw oversizedPayloadError(
                        totalBytes, limit: Self.maxAuxiliaryPayloadBytes,
                        context: "Cursor rect \(rect.width)x\(rect.height)")
                }
                if totalBytes > 0 {
                    pixelData = try await readFramebufferPayload(exactly: totalBytes, budget: &budget)
                } else {
                    pixelData = Data()
                }

            case .xCursor:
                // TightVNC XCursor: foreground/background RGB triplets,
                // followed by one source bitmap and one visibility bitmap.
                let rowBytes = (Int(rect.width) + 7) / 8
                let bitmapBytes = rowBytes * Int(rect.height)
                let totalBytes = bitmapBytes == 0 ? 0 : 6 + bitmapBytes * 2
                guard totalBytes <= Self.maxAuxiliaryPayloadBytes else {
                    throw oversizedPayloadError(
                        totalBytes, limit: Self.maxAuxiliaryPayloadBytes,
                        context: "XCursor rect \(rect.width)x\(rect.height)")
                }
                if totalBytes > 0 {
                    pixelData = try await readFramebufferPayload(exactly: totalBytes, budget: &budget)
                } else {
                    pixelData = Data()
                }

            case .unknown(let value) where value == 1100:
                // Apple cursor-position notification; coordinates are carried
                // by the rectangle header.
                pixelData = Data()

            case .unknown(let value) where value == 1101:
                // Legacy Apple display layout: 10-byte header followed by
                // 28 bytes per display. The count is the final UInt16.
                var payload = try await readFramebufferPayload(exactly: 10, budget: &budget)
                let count = Int(payload[payload.startIndex + 8]) << 8
                    | Int(payload[payload.startIndex + 9])
                if count > 0 {
                    payload.append(try await readFramebufferPayload(exactly: count * 28, budget: &budget))
                }
                pixelData = payload

            case .unknown(let value) where value == 1104:
                // Apple cursor cache record: id + payload byte count.
                var payload = try await readFramebufferPayload(exactly: 8, budget: &budget)
                let length = Int(payload[payload.startIndex + 4]) << 24
                    | Int(payload[payload.startIndex + 5]) << 16
                    | Int(payload[payload.startIndex + 6]) << 8
                    | Int(payload[payload.startIndex + 7])
                guard length <= Self.maxAuxiliaryPayloadBytes else {
                    throw oversizedPayloadError(
                        length, limit: Self.maxAuxiliaryPayloadBytes,
                        context: "Apple cursor cache record")
                }
                if length > 0 {
                    payload.append(try await readFramebufferPayload(exactly: length, budget: &budget))
                }
                pixelData = payload

            case .unknown(let value) where value == 1105:
                // Apple DisplayInfo2: a UInt16 byte count followed by the
                // complete display-layout structure.
                var payload = try await readFramebufferPayload(exactly: 2, budget: &budget)
                let length = Int(payload[payload.startIndex]) << 8
                    | Int(payload[payload.startIndex + 1])
                if length > 0 {
                    payload.append(try await readFramebufferPayload(exactly: length, budget: &budget))
                }
                if acceptedAppleMediaStream {
                    try await handleAppleMediaDisplayInfo2(payload)
                } else {
                    if appleAutoUpdateActive, pendingAppleAutoUpdateRenewal == nil {
                        pendingAppleAutoUpdateRenewal = .layout
                    }
                    emitAppleRemoteSessionState(
                        from: payload,
                        source: "standard RFB 1105")
                    let displayInfos = appleDisplayInfo2Records(payload)
                    completeAppleDisplayLayout = displayInfos
                    emitAppleDisplayInfoCompatibilityEvents(displayInfos)
                    confirmAppleDisplaySwitch(displayInfos)
                    if await noteStandardVirtualDisplayLayout(displayInfos) {
                        // The virtual display replaced every physical one.
                        sentAppleMediaInitialSetDisplay = true
                    } else if let chosenDisplay = preferredAppleDisplay(
                        in: displayInfos) {
                        knownAppleDisplayLayout = displayInfos
                        try await selectAddedAppleDisplayIfNeeded(
                            chosenDisplay,
                            announcedDisplayCount: displayInfos.count)
                        try await sendAppleStandardDisplaySelectionIfNeeded(
                            display: chosenDisplay,
                            announcedDisplayCount: displayInfos.count)
                    }
                }
                pixelData = payload

            case .unknown(let value)
                where value == 1107 || value == 1109 || value == 1110:
                // Password-only VNC authentication has no Apple session key,
                // so High Performance control rectangles continue on the
                // ordinary RFB stream instead of moving into encrypted record
                // framing. These records use the same UInt16 length prefix as
                // their decrypted counterparts.
                var payload = try await readFramebufferPayload(exactly: 2, budget: &budget)
                let length = Int(payload[payload.startIndex]) << 8
                    | Int(payload[payload.startIndex + 1])
                guard length <= Self.maxAuxiliaryPayloadBytes else {
                    throw oversizedPayloadError(
                        length, limit: Self.maxAuxiliaryPayloadBytes,
                        context: "Apple media control (value)")
                }
                if length > 0 {
                    payload.append(try await readFramebufferPayload(exactly: length, budget: &budget))
                }
                if value == 1109 {
                    try await sendAppleMediaInitialSetDisplayIfNeeded()
                    try await sendAppleMediaAutoFrameUpdateIfNeeded()
                } else if value == 1110 {
                    try await sendAppleMediaInitialSetDisplayIfNeeded()
                    try await sendAppleMediaAutoFrameUpdateIfNeeded()
                    try await sendAppleMediaServerConfigurationIfRequested()
                }
                pixelData = payload

            default:
                // A rectangle whose encoding carries pixel content also
                // carries payload bytes on the wire. Skipping it consumes
                // zero of them, so the very next byte read as a message type
                // is really payload: the stream is desynchronized from here
                // on and the failure surfaces one message later as a
                // baffling "unknown server message type". Fail here instead,
                // where the log can name the encoding that did it.
                if rect.encoding.isUnframeableContent {
                    throw VNCProtocolError.protocolViolation(
                        "Unsupported framebuffer encoding "
                            + "\(rect.encoding.rawValue) (\(rect.encoding.displayName)) "
                            + "for rect \(rect.width)x\(rect.height); "
                            + "its payload cannot be framed without desynchronizing the stream")
                }
                // What is left is pseudo-encodings, Apple metadata records,
                // and `.appleH264`'s marker rectangle, none of which carry a
                // payload the parser must consume. Skipping an unrecognized
                // one is the pre-existing best guess.
                log.warning("Unhandled encoding \(rect.encoding.rawValue) for rect \(rect.width)x\(rect.height)")
                pixelData = Data()
            }

            // Some metadata is consumed here and never reaches the renderer.
            updatePayloadBytes += pixelData.count
            rectsWithData.append((rect, pixelData))
            if rect.isSuccessfulDesktopResize {
                pendingResize = rect
            }
        }

        if !classicAppleDisplayLayout.isEmpty {
            // The classic records did not include the chosen display.
            if preferredAppleDisplayID != nil,
               let fallbackDisplay = classicAppleDisplayLayout.first {
                try await sendAppleStandardDisplaySelectionIfNeeded(
                    display: fallbackDisplay)
            }
            // Older servers answer SetDisplay with classic records.
            if completeAppleDisplayLayout == nil {
                knownAppleDisplayLayout = classicAppleDisplayLayout
                confirmAppleDisplaySwitch(classicAppleDisplayLayout)
            }
        }

        // Inspect only server replies, before folding in any local resize
        // synthesized for SetDisplay or Match Client.
        if streamScaling.pendingHalfSize != nil {
            resolveStreamScale(
                desktopResize: pendingResize, layout: &completeAppleDisplayLayout,
                previousLayout: previousLayout)
        }
        if let selectedDisplayResize = pendingSelectedDisplayResize {
            pendingSelectedDisplayResize = nil
            // A real DesktopSize in the same update is authoritative.
            if pendingResize == nil {
                rectsWithData.append((selectedDisplayResize, Data()))
                pendingResize = selectedDisplayResize
            }
        }

        if let resize = pendingResize, isCurrentResize(resize) {
            usesDeferredAppleDisplayLayout = false
            try await acceptFramebufferResize(width: resize.width, height: resize.height)
        }

        if let completeAppleDisplayLayout,
           !completeAppleDisplayLayout.isEmpty {
            // DesktopSize wins geometry when both occur in one update, but
            // consumers still need the Apple layout metadata (including the
            // signal that this is an Apple server).
            if pendingResize == nil {
                try await commitDeferredAppleDisplayLayout(
                    completeAppleDisplayLayout,
                    replacingLayout: true)
            }
            continuation?.yield(.appleDisplayLayout(completeAppleDisplayLayout))
            emittedLayoutEvent = true
        } else if !classicAppleDisplayLayout.isEmpty {
            // ServerDisplayInfo records in one framebuffer update are one
            // complete classic layout snapshot. Commit once after parsing so
            // control writes cannot interleave with the update payload.
            if pendingResize == nil {
                try await commitDeferredAppleDisplayLayout(
                    classicAppleDisplayLayout,
                    replacingLayout: true)
            }
            continuation?.yield(.appleDisplayLayout(classicAppleDisplayLayout))
            emittedLayoutEvent = true
        }

        let receivedPortableFullFrame = rectsWithData.contains(where: { rect, _ in
               (rect.encoding == .tight || rect.encoding == .zlib
                    || rect.encoding == .zrle || rect.encoding == .raw)
                   && rect.x == 0 && rect.y == 0
                   && rect.width >= fbWidth && rect.height >= fbHeight
           })
        if appleClassicAutoUpdateRequested,
                  !appleDCTRequested,
                  stateMachine.negotiatedVersion?.isApple == true,
                  !appleAutoUpdateActive,
                  receivedPortableFullFrame {
            pendingAppleClassicAutoUpdateActivation = true
            log.debug("Received initial portable framebuffer for adaptive updates")
        }

        recordAppleDCTBootstrapCoverage(from: rectsWithData)

        // Statistics: message header (type + padding + count) plus one wire
        // header per rectangle; payloads retain their wire framing, so this
        // tracks bytes on the socket closely.
        framebufferUpdateCount &+= 1
        framebufferRectCount &+= UInt64(rectsWithData.count)
        framebufferBytesReceived &+= UInt64(4 + rectsWithData.count * FramebufferRect.wireSize)
        for (rect, payload) in rectsWithData {
            framebufferBytesReceived &+= UInt64(payload.count)
            if rect.encoding.isFramebufferContent {
                var traffic = framebufferEncodingTraffic[rect.encoding] ?? (0, 0)
                traffic.rectangles &+= 1
                traffic.bytes &+= UInt64(FramebufferRect.wireSize + payload.count)
                framebufferEncodingTraffic[rect.encoding] = traffic
            }
        }

        let now = DispatchTime.now().uptimeNanoseconds
        if framebufferRequestSentNanos != 0 {
            let milliseconds = (now &- framebufferRequestSentNanos) / 1_000_000
            if milliseconds >= 100 {
                let encodings = rectsWithData.map { rect, payload in
                    var description = String(describing: rect.encoding)
                    if rect.encoding == .appleMultiVariantScreenshare,
                       payload.count >= 5 {
                        description += "(type=\(payload[payload.startIndex + 4]) "
                            + "\(rect.x),\(rect.y) \(rect.width)x\(rect.height))"
                    }
                    return description
                }.joined(separator: ",")
                log.info(
                    "Framebuffer server/network wait=\(milliseconds)ms "
                        + "rects=\(rectsWithData.count) payload=\(updatePayloadBytes)B "
                        + "encodings=\(encodings)")
            }
            framebufferRequestSentNanos = 0
        }

        if let streamKey = pendingStandardStreamKey {
            pendingStandardStreamKey = nil
            try await startStandardStreamEncryption(key: streamKey.key, iv: streamKey.iv)
        }
        publishDeferredServerInit()

        // DesktopSize and DisplayInfo2 both commit geometry above. Configure
        // once, after the stream key takes effect and before the next request.
        if streamScalingConfigurationDeferred, fbWidth > 0, fbHeight > 0,
           appleDisplaySwitch == nil {
            streamScalingConfigurationDeferred = false
            try await configureStreamScaling()
        }

        // The two-second fallback can become ready while a message is being
        // read. Keep that message off the render queue until the copy finishes.
        if fullRefresh?.holdsDecoder == true {
            await waitForFramebufferCreditIfNeeded()
        }

        // Track in-flight credit BEFORE delivering to a direct off-MainActor
        // sink so a fast sink returning credit synchronously or immediately
        // on another queue can never underflow `unacknowledgedUpdates`.
        chargeFramebufferUpdate(payloadBytes: updatePayloadBytes)
        if emittedLayoutEvent, isFullFramebufferPending, fullRefresh?.targets != refreshTargets {
            restartFullRefreshIfNeeded()
        }
        // The confirmation batch can still contain pixels of the old screen.
        if let refreshID, fullRefresh?.id == refreshID,
           displayAtStart == nil || displayAtStart == activeAppleDisplayID {
            fullRefresh?.ingest(rectsWithData, outstanding: unacknowledgedUpdates)
        }

        let deliveredDirectly: Bool
        if !emittedLayoutEvent,
           pendingAsyncStreamFramebufferUpdates == 0,
           let sink = framebufferUpdateSink {
            deliveredDirectly = sink(rectsWithData)
        } else {
            deliveredDirectly = false
        }
        if !deliveredDirectly {
            pendingAsyncStreamFramebufferUpdates += 1
            continuation?.yield(.framebufferUpdate(rectsWithData))
        }
        // From here on a resize lands after this update.
        readingFramebufferUpdate = false
        if unansweredAppleDisplaySwitchDue {
            unansweredAppleDisplaySwitchDue = false
            await adoptUnansweredAppleDisplaySwitch()
        }
        try await followPreferredAppleDisplayIfNeeded()
        try await flushAppleAutoUpdatesIfReady()
        if streamScaling.resolution == .automatic,
           pendingResize == nil, appleDisplaySwitch == nil,
           rectsWithData.contains(where: { $0.0.encoding.isFramebufferContent }),
           let request = streamScaling.observe(
               bytes: updatePayloadBytes, started: transferStart, now: now) {
            try await sendClientPayload(request)
            armStreamScaleTimeout()
        }
        if announcesStandardStreamEncryption {
            announcesStandardStreamEncryption = false
            continuation?.yield(.standardStreamEncrypted)
        }

        // Pipeline the next incremental request the moment this update is
        // fully off the wire, so the server can produce the next update while
        // this one crosses the event stream and decodes. Apple keeps this RFB
        // request loop alive after HEVC starts: pixels move to the media path,
        // while local hardware-cursor shapes remain cursor pseudo-rectangles
        // on the encrypted control channel.
        let rects = rectsWithData.map(\.0)
        let actions = stateMachine.handle(event: .receivedFramebufferUpdate(rects))
        for action in actions {
            // The type-9 subscription brings the next update by itself. A
            // request beside it is answered at once, whatever interval the
            // subscription has, and also while it is paused.
            if case .sendFramebufferUpdateRequest = action, appleAutoUpdateActive { continue }
            if case .sendFramebufferUpdateRequest = action,
               unacknowledgedUpdates >= maxUnacknowledgedUpdates {
                deferredUpdateRequest = true
                continue
            }
            try await executeAction(action)
        }

        if fullRefresh?.holdsDecoder == true
            || appleAutoUpdateActive
            || pendingAppleDCTAutoUpdateActivation
            || pendingAppleClassicAutoUpdateActivation {
            await waitForFramebufferCreditIfNeeded()
        }
    }

    /// Consume one complete Tight rectangle while retaining its compact wire
    /// framing for the renderer. A wrong byte count here desynchronizes the
    /// entire RFB stream, so derive the basic-filter payload size exactly as
    /// specified instead of scanning for the next message boundary.
    private func readTightRectanglePayload(
        rect: FramebufferRect, budget: inout FramebufferUpdateBudget
    ) async throws -> Data {
        let controlData = try await readFramebufferPayload(exactly: 1, budget: &budget)
        let control = controlData[controlData.startIndex]
        try rect.checkTightSize(control: control)
        let compression = control >> 4
        var payload = controlData
        let tightPixelSize = pixelFormat.bitsPerPixel == 32
            && pixelFormat.depth == 24
            && pixelFormat.trueColor
            && pixelFormat.redMax == 255
            && pixelFormat.greenMax == 255
            && pixelFormat.blueMax == 255
            ? 3 : pixelFormat.bytesPerPixel

        switch compression {
        case 8: // Fill
            payload.append(try await readFramebufferPayload(exactly: tightPixelSize, budget: &budget))

        case 9: // JPEG
            let (lengthBytes, length) = try await readTightCompactLength(budget: &budget)
            payload.append(lengthBytes)
            payload.append(try await readFramebufferPayload(exactly: length, budget: &budget))

        case 0...7: // Basic compression, optionally with an explicit filter.
            var filter: UInt8 = 0
            if compression & 0x04 != 0 {
                let filterData = try await readFramebufferPayload(exactly: 1, budget: &budget)
                filter = filterData[filterData.startIndex]
                payload.append(filterData)
            }

            let width = Int(rect.width)
            let height = Int(rect.height)
            let uncompressedSize: Int
            if filter == 1 {
                let paletteSizeData = try await readFramebufferPayload(exactly: 1, budget: &budget)
                payload.append(paletteSizeData)
                let paletteSize = Int(paletteSizeData[paletteSizeData.startIndex]) + 1
                payload.append(try await readFramebufferPayload(
                    exactly: paletteSize * tightPixelSize, budget: &budget))
                uncompressedSize = paletteSize == 2
                    ? ((width + 7) / 8) * height
                    : width * height
            } else {
                uncompressedSize = width * height * tightPixelSize
            }

            if uncompressedSize < 12 {
                if uncompressedSize > 0 {
                    payload.append(try await readFramebufferPayload(exactly: uncompressedSize, budget: &budget))
                }
            } else {
                let (lengthBytes, length) = try await readTightCompactLength(budget: &budget)
                payload.append(lengthBytes)
                payload.append(try await readFramebufferPayload(exactly: length, budget: &budget))
            }

        default:
            throw VNCProtocolError.protocolViolation(
                "Unsupported Tight compression control \(compression)")
        }
        return payload
    }

    private func readTightCompactLength(
        budget: inout FramebufferUpdateBudget
    ) async throws -> (Data, Int) {
        var bytes = Data()
        var value = 0
        for index in 0..<3 {
            let byteData = try await readFramebufferPayload(exactly: 1, budget: &budget)
            let byte = byteData[byteData.startIndex]
            bytes.append(byte)
            value |= Int(byte & 0x7F) << (7 * index)
            if byte & 0x80 == 0 { return (bytes, value) }
        }
        return (bytes, value)
    }

    private func handleSetColorMapEntries() async throws {
        // padding(1) + firstColor(2) + numberOfColors(2) = 5 bytes
        let headerData = try await readControlChannel(exactly: 5)
        let numColors = UInt16(headerData[headerData.startIndex + 3]) << 8
                      | UInt16(headerData[headerData.startIndex + 4])
        // Each color is 6 bytes (r,g,b as UInt16)
        let _ = try await readControlChannel(exactly: Int(numColors) * 6)
        // Color map entries are passed through but not currently surfaced as session events
    }

    private func handleBell() async {
        let actions = stateMachine.handle(event: .receivedBell)
        for action in actions { await executeActionNoThrow(action) }
    }

    private func handleServerCutText() async throws {
        // padding(3) + length(4) = 7 bytes
        let headerData = try await readControlChannel(exactly: 7)
        let length = UInt32(headerData[headerData.startIndex + 3]) << 24
                   | UInt32(headerData[headerData.startIndex + 4]) << 16
                   | UInt32(headerData[headerData.startIndex + 5]) << 8
                   | UInt32(headerData[headerData.startIndex + 6])

        let signedLength = Int32(bitPattern: length)
        if signedLength < 0, advertisedExtendedClipboard {
            let payloadLength = Int(signedLength.magnitude)
            guard payloadLength <= ExtendedClipboardProtocol.maximumPayloadSize else {
                throw oversizedPayloadError(
                    payloadLength,
                    limit: ExtendedClipboardProtocol.maximumPayloadSize,
                    context: "Extended ServerCutText")
            }
            let payload = try await readControlChannel(exactly: payloadLength)
            await handleExtendedClipboard(payload)
            return
        }

        guard Int(length) <= Self.maxAuxiliaryPayloadBytes else {
            throw oversizedPayloadError(
                Int(length), limit: Self.maxAuxiliaryPayloadBytes,
                context: "ServerCutText")
        }
        let textData = try await readControlChannel(exactly: Int(length))
        let text = String(data: textData, encoding: .utf8)
            ?? String(data: textData, encoding: .isoLatin1)
            ?? ""

        let actions = stateMachine.handle(event: .receivedServerCutText(text))
        for action in actions { await executeActionNoThrow(action) }
    }

    private func handleApplePackedClipboard() async throws {
        // readLoop already consumed the type byte.
        let header = try await readControlChannel(
            exactly: AppleClipboardProtocol.packedScrapHeaderSize - 1)
        let uncompressedLength = Int(
            AppleClipboardProtocol.uint32BE(
                header, at: header.startIndex + 7) ?? 0)
        let compressedLength = Int(
            AppleClipboardProtocol.uint32BE(
                header, at: header.startIndex + 11) ?? 0)
        guard uncompressedLength <= AppleClipboardProtocol.maximumClipboardSize,
              compressedLength <= AppleClipboardProtocol.maximumClipboardSize else {
            throw VNCProtocolError.protocolViolation(
                "Apple clipboard size is out of range")
        }

        let requestID = AppleClipboardProtocol.uint32BE(header, at: header.startIndex + 3)!
        let compressed = try await readControlChannel(exactly: compressedLength)
        decodeApplePackedClipboard(
            compressed, requestID: requestID,
            uncompressedLength: uncompressedLength)
    }

    // readLoop consumed each type byte below.
    private func handleAppleUploadRequest() async throws {
        let header = Data([AppleFileTransferProtocol.uploadRequestMessageType])
            + (try await readControlChannel(
                exactly: AppleFileTransferProtocol.uploadRequestHeaderSize - 1))
        let path = try await readControlChannel(
            exactly: AppleFileTransferProtocol.uploadRequestPathLength(header: header))
        if let request = AppleFileTransferProtocol.uploadRequest(header: header, path: path) {
            continuation?.yield(.appleUploadRequest(request))
        }
    }

    private func handleAppleDragOutReply() async throws {
        let header = Data([AppleFileTransferProtocol.dragMessageType])
            + (try await readControlChannel(exactly: AppleFileTransferProtocol.dragHeaderSize - 1))
        let compressed = try await readControlChannel(
            exactly: AppleFileTransferProtocol.dragOutReplyLength(header: header))
        continuation?.yield(.appleDragOutReply(
            AppleFileTransferProtocol.dragOutReply(header: header, compressed: compressed)))
    }

    private func handleAppleFileCopy() async throws {
        let prefix = Data([AppleFileTransferProtocol.fileCopyMessageType])
            + (try await readControlChannel(exactly: AppleFileTransferProtocol.fileCopyPrefixSize - 1))
        let payload = try await readControlChannel(
            exactly: AppleFileTransferProtocol.fileCopyPayloadLength(prefix: prefix))
        if let message = AppleFileTransferProtocol.serverMessage(payload: payload) {
            yieldFileCopy(message)
        }
    }

    /// Both transports strip the 0x14 type byte. screensharingd's
    /// LocalUserClosedConnection sends padding, length 4, kind 1, value 1.
    /// Match the entire body so other notices still follow the clipboard path.
    private func handleAppleStateChange(_ body: Data) async {
        if body.elementsEqual([0, 0, 4, 0, 1, 0, 1]) {
            continuation?.yield(.appleUserClosedConnection)
            return
        }
        guard sharedClipboardEnabled else { return }
        do {
            try await requestRemoteClipboard(forChangeNotice: true)
        } catch {
            // Clipboard synchronization is auxiliary. A failed automatic
            // request must not terminate an otherwise healthy display session.
            log.warning(
                "Unable to request changed Apple clipboard: "
                    + error.localizedDescription)
        }
    }

    /// Packed scrap contents are optional auxiliary data. Once their framing
    /// has been consumed, a malformed or unsupported flavor must not terminate
    /// the screen-sharing connection.
    private func decodeApplePackedClipboard(
        _ compressed: Data,
        requestID: UInt32,
        uncompressedLength: Int
    ) {
        var content: ClipboardContent?
        if !compressed.isEmpty || uncompressedLength != 0 {
            do {
                let decoded = try AppleClipboardProtocol.unpackContent(
                    compressed: compressed, uncompressedSize: uncompressedLength)
                if !decoded.isEmpty { content = decoded }
            } catch {
                log.warning("Ignoring unsupported Apple clipboard payload: " + error.localizedDescription)
            }
        }
        if reportsAppleClipboardReplies {
            continuation?.yield(.appleClipboardReply(requestID, content))
        } else if let content {
            continuation?.yield(.clipboardContent(content))
        }
    }

    private func noteAdvertisedEncodings(_ encodings: [Encoding]) {
        if encodings.contains(.extendedClipboard) {
            advertisedExtendedClipboard = true
        }
    }

    /// Once framed, a malformed or unsupported ExtendedClipboard message is
    /// dropped rather than ending the session.
    private func handleExtendedClipboard(_ payload: Data) async {
        typealias Extended = ExtendedClipboardProtocol
        do {
            switch try Extended.parse(payload) {
            case .caps(let formats, let actions, let sizes):
                extendedClipboard = ExtendedClipboardState(
                    serverFormats: formats,
                    serverActions: actions,
                    serverMaximumSizes: sizes,
                    announcedFormats: extendedClipboard?.announcedFormats,
                    outgoing: extendedClipboard?.outgoing ?? [:])
                try await sendClientPayload(Extended.clientMessage(Extended.clientCaps))
                continuation?.yield(.clipboardCapabilitiesChanged)

            case .notify(let formats):
                extendedClipboard?.announcedFormats = formats
                let wanted = formats.intersection(Extended.clientFormats)
                if sharedClipboardEnabled, !wanted.isEmpty,
                   extendedClipboard?.serverActions.contains(.request) == true {
                    try await sendClientPayload(Extended.clientMessage(.request(wanted)))
                }

            case .provide(let provided):
                let content = Extended.decode(provided)
                if !content.isEmpty {
                    continuation?.yield(.clipboardContent(content))
                }

            case .request(let formats):
                let reply = (extendedClipboard?.outgoing ?? [:])
                    .filter { formats.rawValue & $0.key != 0 }
                let message = try await Task.detached(priority: .userInitiated) {
                    try Extended.clientMessage(.provide(reply))
                }.value
                try await sendClientPayload(message)

            case .peek:
                let formats = Extended.Formats(
                    bits: (extendedClipboard?.outgoing ?? [:]).keys)
                try await sendClientPayload(Extended.clientMessage(.notify(formats)))
            }
        } catch {
            log.warning(
                "Ignoring extended clipboard message: " + error.localizedDescription)
        }
    }

    /// Provide small data directly when the server allows it; otherwise
    /// announce the formats and answer the server's request later.
    private func sendExtendedClipboard(_ content: ClipboardContent) async throws {
        guard let accepted = extendedClipboard?.acceptedFormats else { return }
        let outgoing = await Task.detached(priority: .userInitiated) {
            ExtendedClipboardProtocol.encode(content, accepting: accepted)
        }.value
        guard let state = extendedClipboard else { return }
        extendedClipboard?.outgoing = outgoing

        let fitsUnsolicited = outgoing.allSatisfy {
            $0.value.count <= Int(state.serverMaximumSizes[$0.key] ?? 0)
        }
        let message: ExtendedClipboardProtocol.Message
        if !outgoing.isEmpty, state.serverActions.contains(.provide), fitsUnsolicited {
            message = .provide(outgoing)
        } else if !outgoing.isEmpty, state.serverActions.contains(.notify) {
            message = .notify(ExtendedClipboardProtocol.Formats(bits: outgoing.keys))
        } else {
            // None of our formats or actions are accepted: legacy text only.
            if let text = content.plainText {
                try await sendClientPayload(ClientMessage.clientCutText(text).serialize())
            }
            return
        }
        let payload = try await Task.detached(priority: .userInitiated) {
            try ExtendedClipboardProtocol.clientMessage(message)
        }.value
        try await sendClientPayload(payload)
    }

    // MARK: - Action execution

    /// Execute a list of ConnectionActions. Some are async (sending data), some are sync.
    ///
    /// Consecutive plain client messages (the post-ServerInit burst of
    /// SetPixelFormat + SetEncodings + first update request) are coalesced
    /// into one socket write so the server receives them in a single
    /// segment — the first framebuffer arrives one RTT sooner.
    private func executeActions(_ actions: [ConnectionAction]) async throws {
        var pending = Data()

        for action in actions {
            switch action {
            case .sendSetPixelFormat(let pf):
                pending.append(ClientMessage.setPixelFormat(pf).serialize())
                self.pixelFormat = pf
                log.debug("Queued SetPixelFormat")

            case .sendSetEncodings(let encodings):
                if requestAppleMediaStream && !sentAppleMediaStreamConfiguration {
                    // Two virtual displays go first, as in Apple's viewer.
                    if let twoDisplays = initialTwoAppleVirtualDisplaysMessage() {
                        pending.append(twoDisplays)
                    }
                    if requestedDisplayCount > 1,
                       !sentAppleMediaInitialSetDisplay {
                        // Display selection must precede media message one.
                        // Otherwise only the first video receiver is created,
                        // and the desktops are combined into that receiver
                        // when the late SetDisplay arrives.
                        pending.append(appleSetDisplayMessage(
                            isGlobal: true,
                            displayID: 0))
                        sentAppleMediaInitialSetDisplay = true
                    }
                    pending.append(ClientMessage.setEncodings(encodings).serialize())
                    noteAdvertisedEncodings(encodings)
                    log.debug("Queued SetEncodings (\(encodings.count) encodings)")
                    if !pending.isEmpty {
                        try await sendClientPayload(pending)
                        pending = Data()
                    }
                    try await sendAppleMediaStreamSetupIfNeeded()
                } else {
                    let requestsEncryption = canRequestStandardStreamEncryption
                        && !requestedStandardStreamEncryption
                    var encodings = encodings
                    if requestsEncryption, !encodings.contains(.mediaStreamOffer) {
                        // 0x44f carries the stream key.
                        encodings.append(.mediaStreamOffer)
                    }
                    pending.append(ClientMessage.setEncodings(encodings).serialize())
                    noteAdvertisedEncodings(encodings)
                    log.debug("Queued SetEncodings (\(encodings.count) encodings)")
                    if requestsEncryption {
                        // Ahead of the first update request, so no pixels
                        // leave the Mac before the key update.
                        pending.append(ClientMessage.appleSetEncryption(level: 1).serialize())
                        requestedStandardStreamEncryption = true
                        log.info("Requested whole-stream encryption for this Standard session")
                    }
                    if requestedDisplayCount > 1,
                       (appleServerCapabilities != nil
                           || stateMachine.negotiatedVersion?.isApple == true),
                       !sentAppleMediaInitialSetDisplay {
                    // Apple's Standard viewer sends SetDisplay in the initial
                    // client burst. SetDesktopSize changes monitor topology;
                    // it does not select which existing monitor(s) the server
                    // should encode. Byte 1 is the server's
                    // combineAllDisplaysFlag, so one display must explicitly
                    // clear it or the server keeps returning the composite.
                    pending.append(appleSetDisplayMessage(
                        isGlobal: requestedDisplayCount > 1,
                        displayID: 0))
                    sentAppleMediaInitialSetDisplay = true
                    }
                }

            case .sendFramebufferUpdateRequest(let incremental, let width, let height):
                pending.append(ClientMessage.framebufferUpdateRequest(
                    incremental: incremental,
                    x: 0, y: 0,
                    width: width,
                    height: height
                ).serialize())
                framebufferRequestSentNanos = DispatchTime.now().uptimeNanoseconds

            default:
                if !pending.isEmpty {
                    try await sendClientPayload(pending)
                    pending = Data()
                }
                try await executeAction(action)
            }
        }
        if !pending.isEmpty {
            try await sendClientPayload(pending)
        }
    }

    /// Only Apple servers that take SetEncryption, after an Apple key
    /// exchange, in Standard mode. Every other server keeps the plain stream.
    private var canRequestStandardStreamEncryption: Bool {
        !requestAppleMediaStream
            && stateMachine.negotiatedVersion?.isApple == true
            && stateMachine.selectedSecurityType != .vencrypt
            && appleSessionKey != nil
            && appleServerCapabilities?.supportsServerCommand(
                ClientMessage.appleSetEncryption(level: 1).messageType) == true
    }

    /// SetEncryption and the first update request go out in one write and the
    /// Mac answers in order, so the first update settles the negotiation:
    /// the key, or a decline. The app connects, and starts writing, after.
    private func awaitStreamKeyNegotiation() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    streamKeyNegotiationWaiter = continuation
                }
            }
        } onCancel: { [weak self] in
            Task { await self?.finishStreamKeyNegotiation(throwing: CancellationError()) }
        }
    }

    private func abandonStreamKeyNegotiation(throwing error: Error) {
        deferredServerInit = nil
        continuation?.drop()
        finishStreamKeyNegotiation(throwing: error)
    }

    /// connect() succeeds only once negotiation settles; teardown fails it.
    private func finishStreamKeyNegotiation(throwing error: Error? = nil) {
        guard let waiter = streamKeyNegotiationWaiter else { return }
        streamKeyNegotiationWaiter = nil
        if let error {
            waiter.resume(throwing: error)
        } else {
            waiter.resume()
        }
    }

    private func publishDeferredServerInit() {
        guard let serverInit = deferredServerInit else { return }
        deferredServerInit = nil
        finishStreamKeyNegotiation()
        if standardStreamChannel == nil, pendingStandardStreamKey == nil {
            log.warning("The Mac answered without a key update; the session stays unencrypted")
        }
        emitState()
        continuation?.release(leadingWith: .serverInit(serverInit))
    }

    /// The Mac answers each SetEncryption with a 0x44f update carrying the
    /// stream key; it takes effect when that update ends. The first key counts
    /// only in the update that settles the negotiation, a later one only
    /// inside the encrypted stream: anybody in between can add another.
    private func noteStandardStreamKey(_ payload: Data) throws {
        guard let streamKey = try unwrappedAppleStreamKey(payload) else {
            log.warning("Ignoring a Standard 0x44f update that carries no stream key")
            return
        }
        guard deferredServerInit != nil || standardStreamChannel != nil else {
            // The answer to a display release confirms it and nothing else.
            if virtualDisplayReleaseRequested { return }
            throw VNCProtocolError.encryptionRefused(
                "the server sent an encryption key that was not asked for")
        }
        pendingStandardStreamKey = streamKey
    }

    private func executeAction(_ action: ConnectionAction) async throws {
        switch action {
        case .sendProtocolVersion(let version):
            try await sendControlChannel(version.wireBytes())
            log.debug("Sent protocol version: \(version)")

        case .sendSecurityType(let type):
            if type == .macAuthentication || type == .appleSRP {
                // screensharingd can close the connection if the selection
                // arrives before the RSA1 or SRP request. Use one write.
                securityTypeSentSeparately = false
                log.debug("Security type \(type) will be sent with first auth message")
            } else {
                try await sendControlChannel(Data([type.rawValue]))
                securityTypeSentSeparately = true
                log.debug("Sent security type: \(type)")
            }

        case .performAuthentication(let secType, _):
            try await performAuthentication(secType)

        case .sendAuthResponse(let data):
            try await sendControlChannel(data)

        case .requestServerInit:
            try await sendClientInit()

        case .sendSetPixelFormat(let pf):
            let msg = ClientMessage.setPixelFormat(pf)
            try await sendControlChannel(msg.serialize())
            self.pixelFormat = pf
            log.debug("Sent SetPixelFormat")

        case .sendSetEncodings(let encodings):
            let msg = ClientMessage.setEncodings(encodings)
            noteAdvertisedEncodings(encodings)
            try await sendControlChannel(msg.serialize())
            log.debug("Sent SetEncodings (\(encodings.count) encodings)")
            if requestAppleMediaStream && !sentAppleMediaStreamConfiguration {
                try await sendAppleMediaStreamSetupIfNeeded()
            }

        case .sendFramebufferUpdateRequest(let incremental, let width, let height):
            let msg = ClientMessage.framebufferUpdateRequest(
                incremental: incremental,
                x: 0, y: 0,
                width: width,
                height: height
            )
            try await sendClientPayload(msg.serialize())
            framebufferRequestSentNanos = DispatchTime.now().uptimeNanoseconds

        case .updateFramebuffer:
            // Handled via the event stream, no additional action needed
            break

        case .notifyBell:
            continuation?.yield(.bell)

        case .notifyClipboard(let text):
            continuation?.yield(.clipboardContent(.text(text)))

        case .reportError(let error):
            continuation?.yield(.error(error))

        case .disconnect:
            await stopAppleMediaUDP()
            await tcp.close()
            continuation?.yield(.disconnected)

        case .sendEncryptionResponse:
            // Encryption setup is handled separately when the pseudo-encoding is processed
            break

        case .sendMediaStreamAnswer(let answer):
            // Send the media stream answer as a pseudo-encoding response
            dumpAppleMediaClientRecordIfRequested(answer.wireBytes())
            try await sendControlChannel(answer.wireBytes())
            if answer.accepted {
                let isInitialAcceptance = !acceptedAppleMediaStream
                acceptedAppleMediaStream = true
                if isInitialAcceptance {
                    drainedAppleMediaControlBytes = 0
                    appleMediaControlBuffer.removeAll(keepingCapacity: true)
                    appleDecryptedRFBBuffer.removeAll(keepingCapacity: true)
                    decryptedUpdate = nil
                }
                emittedAppleMediaControlDiagnostics = 0
                appleMediaServerPacketID = 0
                appleMediaClientPacketID = 0
                sentAppleMediaPostAcceptViewerInfo = false
                sentAppleMediaPostAnswerViewerInfo = false
                sentAppleMediaAutoFrameUpdate = false
                rebuildAppleMediaSRTPContexts()
                if let key = appleSessionKey, appleEncryptedControlChannel == nil {
                    appleEncryptedControlChannel = try? AESCBCChannel(sendKey: key, recvKey: key)
                }
                try await sendAppleMediaPostAcceptEncodingsIfNeeded()
            }
            log.debug("Sent media stream answer for stream \(answer.streamID)")
        }
    }

    private func sendAppleMediaPostAcceptEncodingsIfNeeded() async throws {
        guard requestAppleMediaStream, !sentAppleMediaPostAcceptEncodings else { return }
        let payload = ClientMessage.setEncodings(appleMediaPostAcceptEncodings()).serialize()
        try await sendAppleMediaControlPayload(payload)
        sentAppleMediaPostAcceptEncodings = true
        log.debug("Sent Apple media post-accept SetEncodings length=\(payload.count)")
        try await sendAppleMediaPostAcceptViewerInfoIfNeeded()
    }

    private func sendAppleMediaPostAcceptViewerInfoIfNeeded() async throws {
        guard requestAppleMediaStream, !sentAppleMediaPostAcceptViewerInfo else { return }
        let payload = appleMediaStreamConfiguration(localPort: appleMediaConfigurationUDPPort())
        try await sendAppleMediaControlPayload(payload)
        sentAppleMediaPostAcceptViewerInfo = true
        log.debug("Sent Apple media post-accept viewer info length=\(payload.count)")
    }

    private func sendAppleMediaPostAnswerViewerInfoIfNeeded(for payload: Data) async throws {
        guard requestAppleMediaStream,
              isAppleAVCMediaAnswerPayload(payload) else { return }
        if let lengths = appleAVCMediaAnswerStreamLengths(payload) {
            appleMediaAnswerStreamLengths = lengths
            log.info(
                "Apple AVC message 2 accepted offer lengths "
                    + "audio=\(lengths[0]) video=\(lengths[1]) video2=\(lengths[2])")
        }
        let answersStream = appleMediaRequests.pending.contains(.stream)
        if !appleMediaRequests.finishWithMessageTwo() {
            appleMediaIgnoredStop = true
            log.warning("The Mac did not stop the media stream when asked")
        }
        _ = appleMediaGenerationTracker.finishMessageTwo()
        if !sentAppleMediaPostAnswerViewerInfo {
            let viewerInfo = appleMediaStreamConfiguration(localPort: appleMediaConfigurationUDPPort())
            try await sendAppleMediaControlPayload(viewerInfo)
            sentAppleMediaPostAnswerViewerInfo = true
            log.debug("Sent Apple media post-answer viewer info length=\(viewerInfo.count)")
        }
        if answersStream { try await finishAppleMediaResumeRequest() }
    }

    private func applyStagedVirtualDisplayAfterInitialVideo() async {
        do {
            try await Task.sleep(for: Self.initialVirtualDisplayCoalescingDelay)
        } catch {
            return
        }
        guard !isDisconnecting,
              !changingVirtualDisplay,
              let pendingRemoteDisplaySize,
              pendingRemoteDisplaySize != lastSentRemoteDisplaySize,
              usesAppleVirtualDisplays else { return }
        do {
            log.info(
                "Initial Apple video source live; applying coalesced staged virtual display "
                    + "\(pendingRemoteDisplaySize.pixelWidth)x"
                    + "\(pendingRemoteDisplaySize.pixelHeight)")
            try await sendAppleVirtualDisplaySize(pendingRemoteDisplaySize)
        } catch {
            log.error(
                "Could not apply staged virtual display after initial video: "
                    + error.localizedDescription)
        }
    }

    private func applyQueuedVirtualDisplayAfterMediaReady() async {
        guard !changingVirtualDisplay, appleMediaPause == .off,
              let pendingRemoteDisplaySize,
              pendingRemoteDisplaySize != lastSentRemoteDisplaySize else { return }
        do {
            log.info(
                "Media reconfiguration live; applying coalesced virtual display "
                    + "\(pendingRemoteDisplaySize.pixelWidth)x"
                    + "\(pendingRemoteDisplaySize.pixelHeight)")
            try await sendAppleVirtualDisplaySize(pendingRemoteDisplaySize)
        } catch {
            log.error(
                "Could not apply coalesced virtual display: "
                    + error.localizedDescription)
        }
    }

    private func appleMediaPostAcceptEncodings() -> [Encoding] {
        Self.appleMediaPostAcceptEncodings(
            from: stateMachine.preferredEncodings,
            serverRendersCursor: serverRendersCursor)
    }

    static func appleMediaPostAcceptEncodings(
        from preferredEncodings: [Encoding],
        serverRendersCursor: Bool = false
    ) -> [Encoding] {
        // The native viewer also lists SubZlib (1002) here. We do not, because
        // no rectangle parser in this package can frame its payload: sending
        // it invites a rectangle that desynchronizes the stream. Re-add it
        // only alongside a real implementation. The `isUnframeableContent`
        // filter below is the belt to this list's braces, and covers anything
        // a caller injected through `preferredEncodings`.
        let nativeViewerEncodingRawValues: Set<Int32> = [
            0, 1, 6, 16,
            1000, 1001, 1010, 1011,
        ]
        // appleH264 (1010) selects the HEVC-over-UDP high-performance path.
        // This method is only reached for the native adaptive profile; public
        // Full Quality mode omits the media offer before a session is created.
        let baseEncodings = preferredEncodings.filter {
            nativeViewerEncodingRawValues.contains($0.rawValue)
                && !$0.isUnframeableContent
        }

        // Prefer macOS's cached alpha cursor over the generic RFB shape.
        // Standard mode advertises the same priority; putting .cursor
        // first makes AppleVNCServer choose its limited fallback path.
        // Asking for none of them leaves the pointer in the HEVC picture.
        let cursorEncodings: [Encoding] = serverRendersCursor
            ? []
            : [.unknown(0x450), .unknown(0x44c), .cursor]

        return baseEncodings + cursorEncodings + [
            .desktopSize,
            .unknown(0x44d),
            .unknown(0x451),
            .unknown(0x453),
            .unknown(0x455),
            .unknown(0x456),
        ]
    }

    private func handleAppleMediaServerControlIfPresent(_ payload: Data) async throws -> Bool {
        if appleDecryptedRFBBuffer.isEmpty,
           let messageOffset = appleRFBServerMessageOffset(in: payload) {
            if messageOffset == 0 {
                return false
            }
            // Some HEVC control records retain a two-byte inner envelope after
            // decryption. The RFB message itself starts at byte two (which is
            // why the legacy control scanner also checks encoding offset 16).
            try await ingestAppleDecryptedRFBPayload(Data(
                payload[payload.startIndex + messageOffset..<payload.endIndex]))
            return true
        }

        // A framebuffer update carrying CursorImageAlpha has the value 0x450
        // at byte 14 too. Do not mistake an RFB record (or its continuation)
        // for the similarly numbered media-control envelope.
        guard appleDecryptedRFBBuffer.isEmpty,
              payload.first.map({ !isAppleRFBServerMessageType($0) }) == true
        else { return false }
        guard let control = appleMediaServerControl(payload) else { return false }
        if control.encoding == 0x451 {
            log.debug(
                "Received High Performance DisplayInfo2 control "
                    + "length=\(control.body.count)")
        } else {
            log.debug("Received Apple media server control encoding=0x\(String(control.encoding, radix: 16)) length=\(control.body.count)")
        }
        if control.encoding == 0x450 {
            try await requestAppleMediaReconfigurationIfNeeded()
        } else if control.encoding == 0x451 {
            try await handleAppleMediaDisplayInfo2(control.body)
        } else if control.encoding == 0x455 {
            try await sendAppleMediaInitialSetDisplayIfNeeded()
            try await sendAppleMediaAutoFrameUpdateIfNeeded()
        } else if control.encoding == 0x456 {
            try await sendAppleMediaInitialSetDisplayIfNeeded()
            try await sendAppleMediaAutoFrameUpdateIfNeeded()
            try await sendAppleMediaServerConfigurationIfRequested()
        }
        return true
    }

    /// Ingest one decrypted Apple media-control payload. Kept internal so the
    /// wire-equivalent High Performance path can be exercised without a live
    /// encrypted media session.
    func ingestAppleMediaServerControlPayload(_ payload: Data) async throws -> Bool {
        try await handleAppleMediaServerControlIfPresent(payload)
    }

    private func handleAppleMediaDisplayInfo2(_ payload: Data) async throws {
        emitAppleRemoteSessionState(
            from: payload,
            source: "High Performance 0x451")
        let displays = appleDisplayInfo2Records(payload)
        guard !displays.isEmpty else { return }
        try await commitDeferredAppleDisplayLayout(
            displays, replacingLayout: true)
        appleMediaDisplayInfos = displays
        let aggregateLumaSamples = displays.reduce(into: 0) { total, display in
            let width = Int(display.width)
            let height = Int(display.height)
            guard width > 0, height > 0,
                  width <= Int.max / height,
                  total <= Int.max - width * height else {
                total = Int.max
                return
            }
            total += width * height
        }
        appleMediaActiveCaptureLumaSamples = aggregateLumaSamples
        let first = displays[0]
        activeAppleMediaTilesPerFrame = selectedAppleMediaTilesPerFrame(
            pixelWidth: Int(first.width),
            pixelHeight: Int(first.height))
        appleMediaDisplayCount = requestsVirtualDisplays
                && lastSentRemoteDisplaySize != nil
            ? min(requestedDisplayCount, displays.count)
            : 1
        emitAppleDisplayInfoCompatibilityEvents(displays)
        continuation?.yield(.appleDisplayLayout(displays))
        log.info(
            "Apple media DisplayInfo2 announced \(displays.count) screens: "
                + displays.map { "\($0.width)x\($0.height)" }
                    .joined(separator: ", ")
                + "; captureLuma=\(aggregateLumaSamples) "
                + "tiles=\(activeAppleMediaTilesPerFrame)")
    }

    /// Preserve the original per-record event contract for every source of
    /// DisplayInfo2. The complete layout event remains additive and gives new
    /// consumers an atomic topology snapshot.
    private func emitAppleDisplayInfoCompatibilityEvents(
        _ displays: [AppleDisplayInfo]
    ) {
        for display in displays {
            continuation?.yield(.displayInfo(display))
        }
    }

    private func emitAppleRemoteSessionState(
        from payload: Data,
        source: String
    ) {
        guard let metadata = appleDisplayInfo2SessionMetadata(payload) else {
            let first = payload.prefix(20).map {
                String(format: "%02x", $0)
            }.joined(separator: " ")
            log.debug(
                "Could not decode Apple login flags from \(source): "
                    + "bytes=\(payload.count) header=\(first)")
            return
        }
        let state = metadata.state
        guard state != lastAppleRemoteSessionState else {
            log.debug(
                "Apple login state unchanged from \(source): "
                    + "loginWindow=\(state.loginWindowActive) "
                    + "lockScreen=\(state.loginWindowLockScreenActive)")
            return
        }
        lastAppleRemoteSessionState = state
        log.debug(
            "Apple login state changed from \(source): "
                + "loginWindow=\(state.loginWindowActive) "
                + "lockScreen=\(state.loginWindowLockScreenActive) "
                + "canCurtain=\(state.curtainToggleAvailable) "
                + "onConsole=\(state.onConsole) "
                + "version=\(metadata.version) "
                + "flagsBE=0x\(String(metadata.screenFlagsBigEndian, radix: 16)) "
                + "flagsLE=0x\(String(metadata.screenFlagsLittleEndian, radix: 16)) "
                + "lengthPrefix=\(metadata.hasLengthPrefix) "
                + "payloadBytes=\(payload.count)")
        continuation?.yield(.appleRemoteSessionState(state))
    }

    private func requestAppleMediaReconfigurationIfNeeded() async throws {
        guard requestAppleMediaStream,
              requestedDisplayCount > 1,
              appleDisplayReconfigurationGeneration != nil,
              !sentAppleMediaReconfigurationRequest else { return }
        sentAppleMediaReconfigurationRequest = true
        try await sendAppleMediaControlPayload(
            ClientMessage.appleMediaStreamRequest.serialize())
        log.info("Requested Apple media renegotiation for virtual displays")
    }

    private func sendAppleMediaInitialSetDisplayIfNeeded() async throws {
        guard !sentAppleMediaInitialSetDisplay else { return }
        if requestsVirtualDisplays {
            sentAppleMediaInitialSetDisplay = true
            return
        }
        let combinesAllDisplays: Bool
        switch runtimeEnvironment["ROOTSHELL_VNC_SET_DISPLAY_MODE"] {
        case "single": combinesAllDisplays = false
        case "global": combinesAllDisplays = true
        case "skip": return
        default: combinesAllDisplays = requestedDisplayCount > 1
        }
        let displayID: UInt32
        if combinesAllDisplays {
            displayID = 0
        } else {
            guard let firstDisplay = appleMediaDisplayInfos.first else {
                // DisplayInfo2 normally precedes 0x455/0x456. If it does not,
                // wait for a later control record rather than sending display
                // ID zero, which is not a portable alias for the main screen.
                return
            }
            displayID = firstDisplay.displayIndex
        }
        sentAppleMediaInitialSetDisplay = true
        try await sendAppleMediaControlPayload(appleSetDisplayMessage(
            isGlobal: combinesAllDisplays,
            displayID: displayID))
    }

    private func sendAppleStandardDisplaySelectionIfNeeded(
        display: AppleDisplayInfo,
        announcedDisplayCount: Int? = nil
    ) async throws {
        let displayID = display.displayIndex
        guard !requestAppleMediaStream,
              requestedDisplayCount == 1,
              !sentAppleMediaInitialSetDisplay else { return }
        sentAppleMediaInitialSetDisplay = true
        if announcedDisplayCount == 1 {
            // Screens leaves activeDisplay unset when the server announces a
            // sole display. Forcing SetDisplay here resets AppleVNCServer's
            // caches while it is satisfying the initial full-frame request,
            // which can leave it returning DisplayInfo2 indefinitely.
            followsSoleAppleDisplay = true
            noteActiveAppleDisplay(displayID)
            log.info("Using Apple server default for sole announced display ID \(displayID)")
            return
        }
        resetAppleDCTBootstrapCoverage()
        // A non-global SetDisplay requires the server's real display ID. Zero
        // is not a portable synonym for the main monitor; the server validates
        // this UInt32 against its active display list.
        try await sendClientPayload(appleSetDisplayMessage(
            isGlobal: false,
            displayID: displayID))
        noteActiveAppleDisplay(displayID)
        log.info("Selected Apple display ID \(displayID)")

        // The server now encodes only this display, at its own size. Without
        // adopting that size the framebuffer keeps the combined ServerInit
        // desktop, and initial-frame coverage can never complete. A zero-sized
        // ServerInit builds its geometry from the display layout instead.
        guard !usesDeferredAppleDisplayLayout,
              display.width > 0, display.height > 0,
              display.width <= UInt32(UInt16.max),
              display.height <= UInt32(UInt16.max) else { return }
        let width = UInt16(display.width)
        let height = UInt16(display.height)
        guard width != fbWidth || height != fbHeight else { return }
        pendingSelectedDisplayResize = FramebufferRect(
            x: 0, y: 0, width: width, height: height,
            encoding: .desktopSize)
        log.info(
            "Adopting selected display geometry \(width)x\(height) "
                + "in place of \(fbWidth)x\(fbHeight)")
    }

    // MARK: - Standard stream resolution

    private func configureStreamScaling() async throws {
        if let request = streamScaling.configure(
            requestedStreamResolution, capabilities: appleServerCapabilities,
            usesMedia: requestAppleMediaStream, virtual: requestsVirtualDisplays,
            hasDisplayInfo: stateMachine.preferredEncodings.contains(.unknown(1105))) {
            try await sendClientPayload(request)
            armStreamScaleTimeout()
        }
    }

    private func armStreamScaleTimeout() {
        streamScaleTimeout?.cancel()
        streamScaleTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(12))
            await self?.streamScaleTimedOut()
        }
    }

    private func streamScaleTimedOut() async {
        guard !Task.isCancelled, !isDisconnecting, !terminalDisconnectHandled,
              streamScaling.pendingHalfSize != nil else { return }
        streamScaleTimeout = nil
        streamScaling.cancelPending()
        log.warning("No reply to server scaling request, keeping the confirmed scale")
        try? await followPreferredAppleDisplayIfNeeded()
    }

    private func cancelStreamScale() {
        streamScaleTimeout?.cancel()
        streamScaleTimeout = nil
        streamScaling.cancelPending()
    }

    private func resolveStreamScale(
        desktopResize: FramebufferRect?, layout: inout [AppleDisplayInfo]?,
        previousLayout: [AppleDisplayInfo]
    ) {
        let source = (fbWidth, fbHeight)
        if let layout, !previousLayout.isEmpty,
           Set(layout.map(\.displayIndex)) != Set(previousLayout.map(\.displayIndex)) {
            cancelStreamScale()
            return
        }

        if let resize = desktopResize {
            // Full Quality can reply with DesktopSize and no DisplayInfo2.
            let target = (resize.width, resize.height)
            guard resize.encoding == .desktopSize,
                  streamScaling.confirmLayout(from: source, to: target) else {
                if target != source { cancelStreamScale() }
                return
            }
            let displays = knownAppleDisplayLayout
            let selected = !usesDeferredAppleDisplayLayout
                && requestedDisplayCount == 1 && activeAppleDisplayID != nil
                ? displays.filter { $0.displayIndex == activeAppleDisplayID } : displays
            if let bounds = Self.displayBounds(selected), bounds == source {
                knownAppleDisplayLayout = AppleStreamScaling.rescaledLayout(
                    displays, from: source, to: target)
                layout = knownAppleDisplayLayout
            }
        } else {
            // ServerInit and deferred layout recovery both use the union
            // until a selected display has its own framebuffer.
            guard let layout, let union = Self.displayBounds(layout) else { return }
            let selected = requestedDisplayCount == 1
                ? layout.filter { $0.displayIndex == activeAppleDisplayID } : layout
            guard let bounds = Self.displayBounds(selected) else { return }
            let target = previousLayout.isEmpty || usesDeferredAppleDisplayLayout
                ? union : bounds
            guard streamScaling.confirmLayout(from: source, to: target) else {
                if target != source { cancelStreamScale() }
                return
            }
            pendingSelectedDisplayResize = FramebufferRect(
                x: 0, y: 0, width: bounds.0, height: bounds.1, encoding: .desktopSize)
        }
        streamScaleTimeout?.cancel()
        streamScaleTimeout = nil
        fullFramebufferRequestPending = true
    }

    // MARK: - Display selection

    /// Choose the physical display of a one-display Standard session. Call
    /// before `connect`; a connected session uses `selectAppleDisplay(_:)`.
    /// High Performance ignores it: the Mac sends the video of its main
    /// display whatever SetDisplay says, and only the pointer would move.
    public func setPreferredAppleDisplayID(_ displayID: UInt32?) {
        preferredAppleDisplayID = displayID
    }

    private func preferredAppleDisplay(
        in displays: [AppleDisplayInfo]
    ) -> AppleDisplayInfo? {
        displays.first { $0.displayIndex == preferredAppleDisplayID }
            ?? displays.first
    }

    /// Switch a connected Standard session to another physical display with
    /// Apple's SetDisplay. The server then encodes only that display, at its
    /// own size, without sending DesktopSize.
    ///
    /// Updates that the server sent before it handled the request still show
    /// the old display, and the DCT decoder must read them with the old
    /// geometry. So nothing changes here until the server answers with its
    /// display layout: `confirmAppleDisplaySwitch` then adopts the new size
    /// and asks for the whole picture.
    ///
    /// One request is on its way at a time, because an answer does not name
    /// the display asked for. A choice made meanwhile becomes the preference,
    /// and the session follows it once the request on its way settles.
    ///
    /// Returns false when nothing was sent: High Performance, an all-displays
    /// or virtual-display session, a server that is not a Mac, or a display
    /// without a usable size.
    @discardableResult
    public func selectAppleDisplay(
        _ display: AppleDisplayInfo
    ) async throws -> Bool {
        guard canSwitchAppleDisplay(to: display) else { return false }
        preferredAppleDisplayID = display.displayIndex
        // followPreferredAppleDisplayIfNeeded picks up the most recent choice
        // with fresh dimensions after the scale settles or times out.
        guard streamScaling.pendingHalfSize == nil else { return true }
        try await requestAppleDisplay(display)
        return true
    }

    private func canSwitchAppleDisplay(to display: AppleDisplayInfo) -> Bool {
        !isDisconnecting
            && !requestAppleMediaStream
            && requestedDisplayCount == 1
            && !requestsVirtualDisplays
            && stateMachine.negotiatedVersion?.isApple == true
            && display.width > 0 && display.height > 0
            && display.width <= UInt32(UInt16.max)
            && display.height <= UInt32(UInt16.max)
            && FramebufferSizeLimit.allows(width: Int(display.width), height: Int(display.height))
    }

    /// Ask for a display without changing the user's choice: the session's
    /// own requests (a hot-plugged screen, a display that went away) must
    /// not replace a chosen display that is not attached yet.
    private func requestAppleDisplay(_ display: AppleDisplayInfo) async throws {
        guard canSwitchAppleDisplay(to: display) else { return }
        if let switching = appleDisplaySwitch {
            if switching.adopted, display.displayIndex == switching.display.displayIndex {
                // Reselecting the adopted display cancels the queued choice.
                // Keep waiting for a late answer, but fetch this picture now.
                try await flushAppleAutoUpdatesIfReady()
                return
            }
            log.info(
                "Will show Apple display ID \(preferredAppleDisplayID ?? display.displayIndex) "
                    + "after the switch to \(switching.display.displayIndex)")
            return
        }
        try await startAppleDisplaySwitch(display)
    }

    private struct AppleDisplaySwitch {
        let display: AppleDisplayInfo
        let generation: UInt64
        /// False while SetDisplay is being written: a display list read
        /// meanwhile was not an answer to it.
        var answerable = false
        /// The answer timed out and the display was adopted without it. The
        /// answer can still come; until it does (or the grace period ends) a
        /// second SetDisplay would take it as its own.
        var adopted = false
    }

    private func startAppleDisplaySwitch(
        _ display: AppleDisplayInfo
    ) async throws {
        sentAppleMediaInitialSetDisplay = true
        followsSoleAppleDisplay = false
        unansweredAppleDisplaySwitchDue = false
        replacesGoneAppleDisplay = false
        appleDisplaySwitchGeneration &+= 1
        let generation = appleDisplaySwitchGeneration
        appleDisplaySwitch = AppleDisplaySwitch(
            display: display, generation: generation)
        do {
            try await sendClientPayload(appleSetDisplayMessage(
                isGlobal: false, displayID: display.displayIndex))
        } catch {
            if appleDisplaySwitch?.generation == generation {
                appleDisplaySwitch = nil
                // A renewal may have arrived while SetDisplay was writing.
                // A static desktop need not send another update to release it.
                do {
                    try await flushAppleAutoUpdatesIfReady()
                } catch {
                    logAppleAutoUpdateRefreshFailure(error)
                }
            }
            throw error
        }
        guard appleDisplaySwitch?.generation == generation else { return }
        // A missed answer costs the fallback's delay, nothing more.
        appleDisplaySwitch?.answerable = true
        log.info("Asked for Apple display ID \(display.displayIndex)")
        Task { [weak self] in
            try? await Task.sleep(for: Self.appleDisplaySwitchAnswerTimeout)
            await self?.appleDisplaySwitchAnswerTimedOut(generation)
        }
    }

    /// The Mac answered every SetDisplay in a recorded log within 25 ms.
    static let appleDisplaySwitchAnswerTimeout = Duration.seconds(1)
    /// How long after the timeout a late answer is still waited for before
    /// the next SetDisplay goes out.
    static let appleDisplaySwitchLateAnswerGrace = Duration.seconds(2)

    private func appleDisplaySwitchAnswerTimedOut(_ generation: UInt64) async {
        guard let switching = appleDisplaySwitch,
              switching.generation == generation,
              switching.answerable, !switching.adopted,
              !isDisconnecting else { return }
        if readingFramebufferUpdate {
            // The update being read may still show the old display.
            unansweredAppleDisplaySwitchDue = true
            return
        }
        await adoptUnansweredAppleDisplaySwitch()
    }

    private func appleDisplaySwitchLateAnswerGraceEnded(
        _ generation: UInt64
    ) async {
        guard let switching = appleDisplaySwitch,
              switching.generation == generation,
              switching.adopted,
              !isDisconnecting else { return }
        appleDisplaySwitch = nil
        log.info(
            "No late answer for Apple display ID \(switching.display.displayIndex)")
        try? await followPreferredAppleDisplayIfNeeded()
        try? await flushAppleAutoUpdatesIfReady()
    }

    /// No display list came after SetDisplay: switch anyway, as before
    /// 2026-11-27. Runs between updates, so every update the reader already
    /// handed on keeps the old geometry.
    private func adoptUnansweredAppleDisplaySwitch() async {
        guard let switching = appleDisplaySwitch,
              switching.answerable, !switching.adopted,
              !isDisconnecting else { return }
        // Still on its way until a late answer or the grace period ends.
        appleDisplaySwitch?.adopted = true
        let generation = switching.generation
        Task { [weak self] in
            try? await Task.sleep(for: Self.appleDisplaySwitchLateAnswerGrace)
            await self?.appleDisplaySwitchLateAnswerGraceEnded(generation)
        }
        let display = switching.display
        let width = UInt16(display.width)
        let height = UInt16(display.height)
        log.warning(
            "No display list after SetDisplay; switching to Apple display ID "
                + "\(display.displayIndex) anyway: \(width)x\(height)")
        usesDeferredAppleDisplayLayout = false
        noteActiveAppleDisplay(display.displayIndex)
        if width != fbWidth || height != fbHeight {
            fbWidth = width
            fbHeight = height
            restartFullRefreshIfNeeded()
            stateMachine.acceptFramebufferGeometry(width: width, height: height)
            if awaitingAppleDCTBootstrap {
                resetAppleDCTBootstrapCoverage()
            }
            chargeFramebufferUpdate(payloadBytes: 0)
            pendingAsyncStreamFramebufferUpdates += 1
            continuation?.yield(.framebufferUpdate([(
                FramebufferRect(
                    x: 0, y: 0, width: width, height: height,
                    encoding: .desktopSize),
                Data())]))
        }
        do {
            if appleAutoUpdateActive {
                pendingAppleAutoUpdateRenewal = .required
                fullFramebufferRequestPending = true
                try await flushAppleAutoUpdatesIfReady()
            } else {
                try await sendOneShotFramebufferUpdateRequest(incremental: false)
            }
        } catch {
            log.warning("Could not ask for the new display: \(error.localizedDescription)")
        }
    }

    /// A session that started with one screen never named it. When the Mac
    /// gains a screen, it stops sending only the first one, so name the screen
    /// to show, with the same steps as a switch.
    private func selectAddedAppleDisplayIfNeeded(
        _ display: AppleDisplayInfo,
        announcedDisplayCount: Int
    ) async throws {
        guard followsSoleAppleDisplay, announcedDisplayCount > 1 else { return }
        followsSoleAppleDisplay = false
        cancelStreamScale()
        log.info("The Mac now has \(announcedDisplayCount) displays")
        try await requestAppleDisplay(display)
    }

    /// A choice made during a switch, or a preferred display now attached.
    /// Also check during the late-answer grace period, when we cannot yet
    /// send SetDisplay but should avoid requesting the intermediate picture.
    private var nextAppleDisplay: AppleDisplayInfo? {
        guard streamScaling.pendingHalfSize == nil,
              !followsSoleAppleDisplay,
              let activeID = activeAppleDisplayID else { return nil }
        if let preferredID = preferredAppleDisplayID,
           preferredID != activeID,
           let display = knownAppleDisplayLayout.first(where: {
               $0.displayIndex == preferredID && canSwitchAppleDisplay(to: $0)
           }) {
            return display
        }
        guard replacesGoneAppleDisplay else { return nil }
        return knownAppleDisplayLayout.first { canSwitchAppleDisplay(to: $0) }
    }

    private func followPreferredAppleDisplayIfNeeded() async throws {
        guard appleDisplaySwitch == nil, let display = nextAppleDisplay else { return }
        try await requestAppleDisplay(display)
    }

    /// The server's first display layout after SetDisplay: what follows shows
    /// the new display. The resize goes after the rectangles of this update,
    /// and the full request after the resize (the framebuffer and the Mac's
    /// change-gated updates still hold the old display, even at the same size).
    private func confirmAppleDisplaySwitch(_ displays: [AppleDisplayInfo]) {
        guard let switching = appleDisplaySwitch,
              switching.answerable else { return }
        appleDisplaySwitch = nil
        unansweredAppleDisplaySwitchDue = false
        let asked = switching.display
        if switching.adopted {
            // The late answer to a switch the timeout already adopted.
            log.info("Late answer for Apple display ID \(asked.displayIndex)")
            return
        }
        guard let display = displays.first(where: {
            $0.displayIndex == asked.displayIndex
                && $0.width > 0 && $0.height > 0
                && $0.width <= UInt32(UInt16.max)
                && $0.height <= UInt32(UInt16.max)
        }) else {
            // The display went away: what the Mac shows now is unknown, so
            // keep the current geometry and name a display that is there.
            log.warning(
                "Apple display ID \(asked.displayIndex) is gone; keeping "
                    + "\(fbWidth)x\(fbHeight) until another display is shown")
            replacesGoneAppleDisplay = true
            return
        }
        let width = UInt16(display.width)
        let height = UInt16(display.height)
        usesDeferredAppleDisplayLayout = false
        pendingSelectedDisplayResize = FramebufferRect(
            x: 0, y: 0, width: width, height: height,
            encoding: .desktopSize)
        fullFramebufferRequestPending = true
        if appleAutoUpdateActive { pendingAppleAutoUpdateRenewal = .required }
        noteActiveAppleDisplay(display.displayIndex)
        log.info(
            "Switched to Apple display ID \(display.displayIndex): "
                + "\(width)x\(height) in place of \(fbWidth)x\(fbHeight)")
    }

    private func noteActiveAppleDisplay(_ displayID: UInt32) {
        if let oldID = activeAppleDisplayID, oldID != displayID {
            restartFullRefreshIfNeeded()
        }
        activeAppleDisplayID = displayID
        continuation?.yield(.appleActiveDisplay(displayID))
    }

    private func resetAppleDCTBootstrapCoverage() {
        guard appleDCTRequested, fbWidth > 0, fbHeight > 0 else { return }
        awaitingAppleDCTBootstrap = true
        pendingAppleDCTAutoUpdateActivation = false
        pendingAppleDCTInitialFullFrameRequest = false
        appleDCTInitialUncoveredRegions = [AppleDCTCoverageRegion(
            minX: 0,
            minY: 0,
            maxX: Int(fbWidth),
            maxY: Int(fbHeight))]
    }

    private func portableRectsCoverFramebuffer(_ rectsWithData: [(FramebufferRect, Data)]) -> Bool {
        guard fbWidth > 0, fbHeight > 0 else { return false }
        var uncovered = [AppleDCTCoverageRegion(
            minX: 0, minY: 0, maxX: Int(fbWidth), maxY: Int(fbHeight))]
        for (rect, _) in rectsWithData {
            switch rect.encoding {
            case .raw, .zlib, .zrle, .tight:
                let covered = AppleDCTCoverageRegion(
                    minX: Int(rect.x),
                    minY: Int(rect.y),
                    maxX: Int(rect.x) + Int(rect.width),
                    maxY: Int(rect.y) + Int(rect.height))
                uncovered = uncovered.flatMap { $0.subtracting(covered) }
            default:
                continue
            }
        }
        return uncovered.isEmpty
    }

    private func recordAppleDCTBootstrapCoverage(
        from rectsWithData: [(FramebufferRect, Data)]
    ) {
        guard appleDCTRequested,
              stateMachine.negotiatedVersion?.isApple == true,
              awaitingAppleDCTBootstrap else { return }
        if rectsWithData.contains(where: { $0.0.encoding == .appleMultiVariantScreenshare }) {
            receivedAppleDCTRecord = true
        }
        // Apple-protocol servers without DCT (wayshare) answer with portable
        // encodings only; waiting would keep every request non-incremental.
        if !receivedAppleDCTRecord, portableRectsCoverFramebuffer(rectsWithData) {
            awaitingAppleDCTBootstrap = false
            appleDCTInitialUncoveredRegions = []
            log.info("Server sent a full portable frame; not waiting for Apple DCT")
            return
        }
        if appleDCTInitialUncoveredRegions.isEmpty {
            resetAppleDCTBootstrapCoverage()
        }

        for (rect, payload) in rectsWithData where
            rect.encoding == .appleMultiVariantScreenshare
                && payload.count >= 5 {
            let messageType = payload[payload.startIndex + 4]
            if messageType == 2, payload.count == 133 {
                // Type 2 only installs the connection-wide luma and chroma
                // quantization tables. Apple legitimately sends this control
                // record as a 0x0 rectangle. Activate the change-gated stream
                // first; its activation path then requests the complete base.
                awaitingAppleDCTBootstrap = false
                pendingAppleDCTAutoUpdateActivation = true
                pendingAppleDCTInitialFullFrameRequest = true
                log.debug("Received Apple DCT bootstrap quantization tables")
                return
            }
            guard messageType == 0 else { continue }
            let covered = AppleDCTCoverageRegion(
                minX: min(Int(rect.x), Int(fbWidth)),
                minY: min(Int(rect.y), Int(fbHeight)),
                maxX: min(Int(rect.x) + Int(rect.width), Int(fbWidth)),
                maxY: min(Int(rect.y) + Int(rect.height), Int(fbHeight)))
            appleDCTInitialUncoveredRegions = appleDCTInitialUncoveredRegions
                .flatMap { $0.subtracting(covered) }
        }

        guard appleDCTInitialUncoveredRegions.isEmpty else { return }
        awaitingAppleDCTBootstrap = false
        pendingAppleDCTAutoUpdateActivation = true
        log.debug("Received complete Apple DCT bootstrap coverage")
    }

    private func appleSetDisplayMessage(isGlobal: Bool, displayID: UInt32) -> Data {
        var data = Data(count: 8)
        data[0] = 0x0d
        data[1] = isGlobal ? 1 : 0
        writeUInt32BE(isGlobal ? UInt32.max : displayID, into: &data, at: 4)
        return data
    }

    private func sendAppleMediaAutoFrameUpdateIfNeeded() async throws {
        guard !sentAppleMediaAutoFrameUpdate else { return }
        sentAppleMediaAutoFrameUpdate = true
        // The interval is a max-fps cap (0 = uncapped, 16 ≈ 62 fps); frame
        // delivery is change-gated regardless, so it does not affect idle bitrate.
        let interval = runtimeEnvironment["ROOTSHELL_VNC_AUTOFRAME_INTERVAL_MS"]
            .flatMap { Int32($0) } ?? 16
        try await sendAppleMediaControlPayload(appleAutoFrameUpdateMessage(intervalMilliseconds: interval))
    }

    private func sendAppleAutoFrameUpdate() async throws {
        guard appleDCTRequested || appleClassicAutoUpdateRequested,
              stateMachine.negotiatedVersion?.isApple == true else { return }
        try await sendClientPayload { [self] in
            pendingAppleAutoUpdateRenewal = nil
            return appleAutoFrameUpdateMessage(
                intervalMilliseconds: subscriptionIntervalMilliseconds)
        }
        framebufferRequestSentNanos = DispatchTime.now().uptimeNanoseconds
    }

    /// A type-9 can itself elicit a display list. Sending one just before a
    /// queued SetDisplay would let that list confirm the wrong switch. Commit
    /// each resize for decoding, but subscribe and fetch a base only once the
    /// last choice settles.
    private func readyAppleAutoUpdateRenewal(requested: Bool) -> AppleAutoUpdateRenewal? {
        guard appleAutoUpdateActive,
              !readingFramebufferUpdate, !disconnectRequested, !terminalDisconnectHandled
        else { return nil }
        // A preference alone can outlive a failed SetDisplay. Only a live
        // switch can still produce an answer or a timeout to resume updates.
        if let switching = appleDisplaySwitch {
            guard switching.adopted, nextAppleDisplay == nil else { return nil }
        }
        if pendingAppleAutoUpdateRenewal == .required { return .required }
        if requested || hasDeferredAppleRefresh { return .refresh }
        guard pendingAppleAutoUpdateRenewal == .layout,
              appleAutoUpdateExtraRenewals < Self.maxAppleAutoUpdateExtraRenewals else { return nil }
        return .layout
    }

    private func requestAppleAutoUpdateRefresh() async throws {
        try Task.checkCancellation()
        if try await flushAppleAutoUpdatesIfReady(requested: true) { return }
        guard !disconnectRequested, !terminalDisconnectHandled else {
            throw VNCProtocolError.connectionClosed
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                appleRefreshWaiters[id] = continuation
            }
        } onCancel: {
            Task { await self.cancelAppleRefresh(id) }
        }
    }

    private func cancelAppleRefresh(_ id: UUID) {
        appleRefreshWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func failDeferredAppleRefreshes(_ error: Error) {
        for waiter in appleRefreshWaiters.values { waiter.resume(throwing: error) }
        appleRefreshWaiters.removeAll()
    }

    @discardableResult
    private func flushAppleAutoUpdatesIfReady(requested: Bool = false) async throws -> Bool {
        guard readyAppleAutoUpdateRenewal(requested: requested) != nil else { return false }
        var sent: AppleAutoUpdateRenewal?
        var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        do {
            try await sendClientPayload { [self] in
                // A switch may have started while waiting for an earlier write.
                guard let renewal = readyAppleAutoUpdateRenewal(requested: requested) else {
                    return Data()
                }
                sent = renewal
                swap(&waiters, &appleRefreshWaiters)
                if renewal == .layout { appleAutoUpdateExtraRenewals += 1 }
                pendingAppleAutoUpdateRenewal = nil
                var payload = appleAutoFrameUpdateMessage(
                    intervalMilliseconds: subscriptionIntervalMilliseconds)
                // Keep the base request and the subscription in one write.
                if fullFramebufferRequestPending {
                    fullFramebufferRequestPending = false
                    payload.append(ClientMessage.framebufferUpdateRequest(
                        incremental: false, x: 0, y: 0, width: fbWidth, height: fbHeight).serialize())
                }
                framebufferRequestSentNanos = DispatchTime.now().uptimeNanoseconds
                return payload
            }
        } catch {
            for waiter in waiters.values { waiter.resume(throwing: error) }
            // A deferred refresh belongs to its callers, not the read loop.
            // The control channel already terminates on encrypted write failure.
            if sent == .refresh, !requested, !waiters.isEmpty { return false }
            throw error
        }
        for waiter in waiters.values { waiter.resume() }
        return sent != nil
    }

    private func startAppleAutoUpdateRefreshTask() {
        guard appleAutoUpdateRefreshTask == nil else { return }
        appleAutoUpdateRefreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(10))
                    guard !Task.isCancelled, let self else { return }
                    try await self.refreshAppleAutoUpdate()
                } catch is CancellationError {
                    return
                } catch {
                    guard let self else { return }
                    await self.logAppleAutoUpdateRefreshFailure(error)
                }
            }
        }
    }

    private func refreshAppleAutoUpdate() async throws {
        appleAutoUpdateExtraRenewals = 0
        guard appleAutoUpdateActive, !framebufferUpdatesPaused, !isDisconnecting else { return }
        try await requestAppleAutoUpdateRefresh()
    }

    private func logAppleAutoUpdateRefreshFailure(_ error: Error) {
        log.warning(
            "Failed to renew Apple auto updates: "
                + error.localizedDescription)
    }

    private var shouldWaitForFramebufferCredit: Bool {
        // The final batch is already on the serial render queue. Keep the
        // next one off that queue until the caller has copied this picture.
        if fullRefresh?.holdsDecoder == true { return true }
        if pendingAppleDCTAutoUpdateActivation
            || pendingAppleClassicAutoUpdateActivation {
            return unacknowledgedUpdates >= maxUnacknowledgedUpdates
        }
        if appleAutoUpdateActive {
            return unacknowledgedUpdates >= maxAutoUpdateUnacknowledgedUpdates
                || unacknowledgedUpdateBytes >= maxAutoUpdateUnacknowledgedBytes
        }
        return unacknowledgedUpdates >= maxUnacknowledgedUpdates
    }

    private func waitForFramebufferCreditIfNeeded() async {
        guard !virtualDisplayReleaseRequested else { return }
        guard shouldWaitForFramebufferCredit else { return }
        await withCheckedContinuation { continuation in
            if !shouldWaitForFramebufferCredit {
                continuation.resume()
            } else {
                precondition(framebufferCreditWaiter == nil)
                framebufferCreditWaiter = continuation
            }
        }
    }

    private func resumeFramebufferCreditWaiterIfPossible() {
        guard !shouldWaitForFramebufferCredit,
              let waiter = framebufferCreditWaiter else { return }
        framebufferCreditWaiter = nil
        waiter.resume()
    }

    /// Commit server-announced geometry before any subsequent update request.
    /// An active Apple media subscription carries explicit capture bounds, so
    /// resend that same understood control message with the new dimensions;
    /// this keeps the existing media session and decoder timeline intact.
    private func acceptFramebufferResize(width: UInt16, height: UInt16) async throws {
        guard width > 0, height > 0 else { return }
        // Display selection and deferred Apple layouts can synthesize a
        // resize without passing through the wire rectangle parser.
        try FramebufferSizeLimit.check(width: width, height: height)
        guard width != fbWidth || height != fbHeight else { return }

        let oldWidth = fbWidth
        let oldHeight = fbHeight
        fbWidth = width
        fbHeight = height
        log.info("Framebuffer resized \(oldWidth)x\(oldHeight) -> \(width)x\(height)")
        restartFullRefreshIfNeeded()

        if awaitingAppleDCTBootstrap {
            resetAppleDCTBootstrapCoverage()
        }

        if appleAutoUpdateActive {
            pendingAppleAutoUpdateRenewal = .required
        }

        guard acceptedAppleMediaStream, sentAppleMediaAutoFrameUpdate else { return }
        let interval = runtimeEnvironment["ROOTSHELL_VNC_AUTOFRAME_INTERVAL_MS"]
            .flatMap { Int32($0) } ?? 16
        try await sendAppleMediaControlPayload(
            appleAutoFrameUpdateMessage(intervalMilliseconds: interval))
        log.debug("Updated Apple media frame subscription to \(width)x\(height)")
    }

    /// Promote Apple's display-layout extension into real transport geometry
    /// when ServerInit could not provide any. Updating both local request
    /// bounds and the protocol state machine before the enclosing framebuffer
    /// update completes lets its normal credit return issue the next request.
    private func commitDeferredAppleDisplayLayout(
        _ displays: [AppleDisplayInfo],
        replacingLayout: Bool
    ) async throws {
        guard usesDeferredAppleDisplayLayout, !displays.isEmpty else { return }
        if replacingLayout {
            deferredAppleDisplayLayoutByID.removeAll(keepingCapacity: true)
        }
        for display in displays {
            deferredAppleDisplayLayoutByID[display.displayIndex] = display
        }

        // Match Client's requested virtual surface outranks physical
        // DisplayInfo2 metadata that can still be in flight during setup.
        if requestsVirtualDisplays,
           let requested = pendingRemoteDisplaySize ?? lastSentRemoteDisplaySize {
            try await acceptFramebufferResize(
                width: requested.pixelWidth,
                height: requested.pixelHeight)
            stateMachine.acceptFramebufferGeometry(
                width: requested.pixelWidth,
                height: requested.pixelHeight)
            return
        }

        guard let (acceptedWidth, acceptedHeight) = Self.displayBounds(
            Array(deferredAppleDisplayLayoutByID.values)) else { return }
        try await acceptFramebufferResize(
            width: acceptedWidth,
            height: acceptedHeight)
        stateMachine.acceptFramebufferGeometry(
            width: acceptedWidth,
            height: acceptedHeight)
    }

    private static func displayBounds(
        _ displays: [AppleDisplayInfo]
    ) -> (UInt16, UInt16)? {
        let valid = displays.filter {
            $0.width > 0 && $0.height > 0
        }
        guard let first = valid.first else { return nil }
        var minX = Int64(first.originX)
        var minY = Int64(first.originY)
        var maxX = minX + Int64(first.width)
        var maxY = minY + Int64(first.height)
        for display in valid.dropFirst() {
            let x = Int64(display.originX)
            let y = Int64(display.originY)
            minX = min(minX, x)
            minY = min(minY, y)
            maxX = max(maxX, x + Int64(display.width))
            maxY = max(maxY, y + Int64(display.height))
        }
        let width = maxX - minX
        let height = maxY - minY
        guard width > 0, height > 0,
              width <= Int64(UInt16.max), height <= Int64(UInt16.max) else { return nil }

        return (UInt16(width), UInt16(height))
    }

    private func appleAutoFrameUpdateMessage(intervalMilliseconds: Int32) -> Data {
        ClientMessage.appleAutoFramebufferUpdate(
            intervalMilliseconds: intervalMilliseconds,
            x: 0, y: 0,
            width: fbWidth, height: fbHeight).serialize()
    }

    /// Records an ExtendedDesktopSize announcement and reports whether its
    /// layout describes the server's real geometry.
    ///
    /// A nonzero status in `rect.y` rejects a SetDesktopSize request, and
    /// some servers (neatvnc, behind wayvnc) echo the rejected layout back in
    /// that reply. Adopting it would size input mapping and presentation to a
    /// desktop that does not exist, so a rejection only proves the server
    /// handles the extension; the last accepted layout stays in force.
    @discardableResult
    private func noteStandardDesktopSizeSupport(
        _ layout: ExtendedDesktopSizePayload,
        in rect: FramebufferRect
    ) async throws -> Bool {
        guard rect.isSuccessfulDesktopResize else {
            log.info(
                "Server rejected desktop layout "
                    + "\(rect.width)x\(rect.height): reason=\(rect.x) status=\(rect.y)")
            return false
        }
        standardDesktopLayout = layout
        guard let pendingRemoteDisplaySize,
              !usesAppleVirtualDisplays else { return true }
        try await sendStandardDesktopSize(pendingRemoteDisplaySize)
        return true
    }

    private func sendStandardDesktopSize(
        _ requested: PendingRemoteDisplaySize
    ) async throws {
        // SetDesktopSize changes the server's monitor topology; it is not a
        // display-selection mechanism. Keep Match Client to one screen and
        // select existing standard-mode displays in the presentation layer.
        let existing = standardDesktopLayout?.screens.first
        let screen = SetDesktopSizeScreen(
            id: existing?.id ?? 0,
            width: requested.pixelWidth,
            height: requested.pixelHeight,
            flags: existing?.flags ?? 0)
        let request = SetDesktopSizeRequest(
            width: requested.pixelWidth,
            height: requested.pixelHeight,
            screens: [screen])
        let message = ClientMessage.setDesktopSize(request)
        try await sendClientPayload(message.serialize())
        lastSentRemoteDisplaySize = requested
        pendingRemoteDisplaySize = nil
        emitAppleRemoteDisplayResizeSettled()
        appleRemoteDisplaySizeSink?(
            request.width,
            request.height)
        log.info(
            "Requested standard remote desktop \(request.width)x\(request.height)")
    }

    /// High Performance with two virtual displays.
    private var requestsTwoAppleVirtualDisplays: Bool {
        requestAppleMediaStream && requestsVirtualDisplays && requestedDisplayCount > 1
    }

    /// The pixel size of each of the two virtual displays: from the
    /// latest DisplayInfo2 (the Mac's real sizes, also after the user changes
    /// them in System Settings), else the size asked for. Nil when this session
    /// does not ask for two displays. The video renderers must use these, not
    /// the window size: the Mac does not follow the window.
    public var twoVirtualDisplayPixelSizes: [(width: Int, height: Int)]? {
        guard requestsTwoAppleVirtualDisplays, let asked = lastSentRemoteDisplaySize else { return nil }
        let announced = appleMediaDisplayInfos.filter { $0.width > 0 && $0.height > 0 }
        if announced.count >= 2 {
            return announced.prefix(2).map { (Int($0.width), Int($0.height)) }
        }
        return Array(repeating: (Int(asked.pixelWidth), Int(asked.pixelHeight)), count: 2)
    }

    /// Apple's viewer asks for its two virtual displays right after
    /// login, before SetEncodings and the media configuration, and never resizes
    /// them (`AppleTwoVirtualDisplays`). Returns the command to send first in the
    /// initial burst, or nil when this session does not ask for two displays.
    ///
    /// The size is the one staged before connecting, else Apple's default. The
    /// displays keep it for the whole session; the user picks another
    /// resolution in the Mac's System Settings > Displays.
    private func initialTwoAppleVirtualDisplaysMessage() -> Data? {
        guard requestsTwoAppleVirtualDisplays,
              !sentAppleVirtualDisplay,
              !virtualDisplayReleaseRequested else { return nil }
        guard usesAppleVirtualDisplays else {
            log.info("Two virtual displays: the server does not list command 29; not asking")
            return nil
        }
        let requested = pendingRemoteDisplaySize ?? PendingRemoteDisplaySize(
            pixelWidth: AppleTwoVirtualDisplays.defaultPixelWidth,
            pixelHeight: AppleTwoVirtualDisplays.defaultPixelHeight,
            pointWidth: AppleTwoVirtualDisplays.defaultPointWidth,
            pointHeight: AppleTwoVirtualDisplays.defaultPointHeight)
        let displays = AppleTwoVirtualDisplays.displays(
            pixelWidth: requested.pixelWidth,
            pixelHeight: requested.pixelHeight,
            pointWidth: requested.pointWidth,
            pointHeight: requested.pointHeight)
        let message = ClientMessage.appleDisplayConfiguration(
            AppleDisplayConfiguration(displays: displays)).serialize()
        // The media offer that follows is built from these dimensions, and
        // DisplayInfo2 takes its stream count from `lastSentRemoteDisplaySize`.
        fbWidth = requested.pixelWidth
        fbHeight = requested.pixelHeight
        appleMediaDisplayCount = displays.count
        appleMediaActiveCaptureLumaSamples = Int(requested.pixelWidth)
            * Int(requested.pixelHeight) * displays.count
        activeAppleMediaTilesPerFrame = selectedAppleMediaTilesPerFrame(
            pixelWidth: Int(requested.pixelWidth),
            pixelHeight: Int(requested.pixelHeight))
        sentAppleVirtualDisplay = true
        lastSentRemoteDisplaySize = requested
        pendingRemoteDisplaySize = nil
        emitAppleRemoteDisplayResizeSettled()
        log.info(
            "Asking for 2 virtual displays of \(requested.pixelWidth)x\(requested.pixelHeight) "
                + "pixels (\(requested.pointWidth)x\(requested.pointHeight) points)")
        return message
    }

    private func sendAppleVirtualDisplaySize(
        _ requested: PendingRemoteDisplaySize
    ) async throws {
        guard !virtualDisplayReleaseRequested else { return }
        // The display command describes a 2× virtual display with both pixel
        // and point dimensions. A nominal 110 points/inch gives the virtual display
        // a stable physical size without affecting its explicit HiDPI mode.
        let millimetersPerPoint = Float(25.4 / 110.0)
        // Mode flag 0x1 asks for an HDR virtual display.
        let modeFlags = requested.hdr ? AppleVirtualDisplayMode.hdrFlag : 0
        let mode = AppleVirtualDisplayMode(
            pixelWidth: UInt32(requested.pixelWidth),
            pixelHeight: UInt32(requested.pixelHeight),
            pointWidth: UInt32(requested.pointWidth),
            pointHeight: UInt32(requested.pointHeight),
            flags: modeFlags)
        // These are fixed capability maxima, not the active mode or an active
        // resolution cap. The requested pixel/point pair below selects 2×.
        let display = AppleVirtualDisplay(
            name: "rootshell Virtual Display",
            widthInMillimeters: Float(requested.pointWidth) * millimetersPerPoint,
            heightInMillimeters: Float(requested.pointHeight) * millimetersPerPoint,
            maximumPixelWidth: appleVirtualDisplayMaximumPixelWidth,
            maximumPixelHeight: appleVirtualDisplayMaximumPixelHeight,
            modes: [mode])
        let message = ClientMessage.appleDisplayConfiguration(
            AppleDisplayConfiguration(displays: [display]))
        guard requestAppleMediaStream else {
            // The framebuffer keeps its size until DisplayInfo2 announces the
            // new display. Mark the change in flight before the write
            // suspends, or a resize arriving meanwhile sends a second one.
            let previousSent = lastSentRemoteDisplaySize
            lastSentRemoteDisplaySize = requested
            pendingRemoteDisplaySize = nil
            beginStandardVirtualDisplayChange(requested)
            let controlPrefix = holdAbsoluteControlForDisplayChange()
            do {
                try await sendClientPayload(controlPrefix + message.serialize())
            } catch {
                if lastSentRemoteDisplaySize == requested {
                    lastSentRemoteDisplaySize = previousSent
                }
                if pendingRemoteDisplaySize == nil {
                    pendingRemoteDisplaySize = requested
                }
                if awaitedStandardVirtualDisplay == requested {
                    awaitedStandardVirtualDisplay = nil
                    standardVirtualDisplayTimeoutTask?.cancel()
                    standardVirtualDisplayTimeoutTask = nil
                }
                emitAppleRemoteDisplayResizeSettled()
                throw error
            }
            sentAppleVirtualDisplay = true
            armStandardVirtualDisplayTimeout(for: requested)
            log.info(
                "Requested Standard virtual display \(requested.pixelWidth)x"
                    + "\(requested.pixelHeight) pixels (\(requested.pointWidth)x"
                    + "\(requested.pointHeight) points)")
            return
        }
        // Reserve an ID while waiting for the control writer, but keep
        // received rectangles and the capture profile on the previous display.
        nextDisplayRequestGeneration += 1
        let generation = nextDisplayRequestGeneration
        queuedVirtualDisplay = requested
        pendingRemoteDisplaySize = nil
        var previous: (
            width: UInt16, height: UInt16, count: Int, luma: Int, tiles: Int,
            generation: UInt64, request: PendingRemoteDisplaySize?
        )?
        do {
            try await sendClientPayload { [self] in
                // Called after earlier writes finish, before tcp.send can
                // suspend. The Mac may reply before that send returns.
                previous = (
                    fbWidth, fbHeight, appleMediaDisplayCount, appleMediaActiveCaptureLumaSamples,
                    activeAppleMediaTilesPerFrame, displayRequestGeneration, lastSentRemoteDisplaySize)
                queuedVirtualDisplay = nil
                displayRequestGeneration = generation
                lastSentRemoteDisplaySize = requested
                let targetMediaGeneration = appleMediaGenerationTracker.generation + 1
                displayRequests.withLock {
                    $0.writing = (generation, requested.pixelWidth, requested.pixelHeight,
                                  targetMediaGeneration)
                }
                appleDisplayReconfigurationGeneration = targetMediaGeneration
                sentAppleMediaReconfigurationRequest = false

                // The next AVC offer uses these dimensions. ServerInit is
                // never repeated when the virtual display replaces the desktop.
                fbWidth = requested.pixelWidth
                fbHeight = requested.pixelHeight
                appleMediaDisplayCount = 1
                appleMediaActiveCaptureLumaSamples = Int(fbWidth) * Int(fbHeight)
                activeAppleMediaTilesPerFrame = selectedAppleMediaTilesPerFrame(
                    pixelWidth: Int(fbWidth), pixelHeight: Int(fbHeight))
                return holdAbsoluteControlForDisplayChange() + message.serialize()
            }
        } catch {
            if let previous {
                guard displayRequestGeneration == generation else { throw error }
                displayRequests.withLock { $0.writing = nil }
                displayRequestGeneration = previous.generation
                fbWidth = previous.width
                fbHeight = previous.height
                appleMediaDisplayCount = previous.count
                appleMediaActiveCaptureLumaSamples = previous.luma
                activeAppleMediaTilesPerFrame = previous.tiles
                appleDisplayReconfigurationGeneration = nil
                lastSentRemoteDisplaySize = previous.request
            } else {
                // An earlier control write failed before our builder ran.
                queuedVirtualDisplay = nil
            }
            if pendingRemoteDisplaySize == nil {
                pendingRemoteDisplaySize = requested
            }
            throw error
        }
        let completed = displayRequests.withLock { state -> VirtualDisplayRequest? in
            guard let writing = state.writing, writing.generation == generation else { return nil }
            state = (writing, nil)
            return writing
        }
        guard let sent = completed else { return }
        sentAppleVirtualDisplay = true
        emitAppleRemoteDisplayResizeSettled()
        if let appleRemoteDisplaySizeSink {
            appleRemoteDisplaySizeSink(sent.width, sent.height)
        } else {
            unreportedAppleRemoteDisplaySize = sent
        }
        log.info(
            "Requested Apple dynamic virtual display \(requested.pixelWidth)x"
                + "\(requested.pixelHeight) pixels (\(requested.pointWidth)x"
                + "\(requested.pointHeight) points), "
                + "captureLuma=\(appleMediaActiveCaptureLumaSamples) "
                + "tiles=\(activeAppleMediaTilesPerFrame) hdr=\(requested.hdr)")
    }

    /// Whether no display change is queued or in flight. Sink emissions can
    /// race their main-actor delivery; this is the authoritative answer.
    public var isAppleRemoteDisplayResizeSettled: Bool {
        pendingRemoteDisplaySize == nil
            && !changingVirtualDisplay
            && awaitedStandardVirtualDisplay == nil
    }

    /// Whether this Standard connection asked the Mac for a virtual display,
    /// which the Mac keeps for a while after a connection that just drops.
    public var holdsStandardVirtualDisplay: Bool {
        sentAppleVirtualDisplay && !requestAppleMediaStream
    }

    /// Get the Mac ready to remove this viewer's virtual display the moment
    /// the connection closes, with its display awake. A Mac that removes one
    /// while its display sleeps can fail to bring the physical display back.
    private func prepareVirtualDisplayRelease() async {
        guard sentAppleVirtualDisplay, handshakeComplete,
              !isDisconnecting, !terminalDisconnectHandled,
              !virtualDisplayReleaseRequested else { return }
        virtualDisplayReleaseRequested = true
        standardVirtualDisplayTimeoutTask?.cancel()
        standardVirtualDisplayTimeoutTask = nil
        // Updates have no consumer left, and the read loop must reach the reply.
        framebufferCreditWaiter?.resume()
        framebufferCreditWaiter = nil
        framebufferUpdateSink = nil

        if requestAppleMediaStream {
            // The Mac removes a media viewer's display at disconnect by
            // itself, and SetEncodings wakes its display.
            let encodings = ClientMessage.setEncodings(
                appleMediaPostAcceptEncodings()).serialize()
            guard (try? await sendClientPayload(encodings)) != nil else { return }
            try? await Task.sleep(for: virtualDisplayWakeSettle)
            return
        }

        // A Standard viewer's display otherwise stays until the agent exits
        // about 15 s later; a viewer that asked for a media stream has it
        // removed at disconnect. Encoding 1010 allows that request.
        var encodings = stateMachine.preferredEncodings
        encodings.removeAll { $0 == .appleH264 }
        encodings.insert(.appleH264, at: 0)
        for encoding in [Encoding.encryptionInfo, .mediaStreamOffer, .mediaStreamAnswer]
        where !encodings.contains(encoding) {
            encodings.append(encoding)
        }
        var request = ClientMessage.setEncodings(encodings).serialize()
        if stateMachine.selectedSecurityType == .vncAuthentication {
            // A password-only Mac takes a frame request, not the media request.
            request.append(ClientMessage.framebufferUpdateRequest(
                incremental: false, x: 0, y: 0, width: fbWidth, height: fbHeight
            ).serialize())
        } else {
            request.append(ClientMessage.appleMediaStreamRequest.serialize())
        }
        do {
            try await sendControlChannel(request)
        } catch {
            log.info("Virtual display release was not sent: \(error.localizedDescription)")
            return
        }
        guard !virtualDisplayReleaseSettled else { return }
        let timeout = virtualDisplayReleaseTimeout
        await withCheckedContinuation { continuation in
            virtualDisplayReleaseWaiter = continuation
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.finishVirtualDisplayRelease(confirmed: false)
            }
        }
    }

    private func finishVirtualDisplayRelease(confirmed: Bool) {
        guard virtualDisplayReleaseRequested,
              !virtualDisplayReleaseSettled else { return }
        virtualDisplayReleaseSettled = true
        log.info(confirmed
            ? "The server will release the virtual display at disconnect"
            : "The server did not confirm the virtual display release")
        virtualDisplayReleaseWaiter?.resume()
        virtualDisplayReleaseWaiter = nil
    }

    func setVirtualDisplayReleaseTiming(timeout: Duration, wakeSettle: Duration) {
        virtualDisplayReleaseTimeout = timeout
        virtualDisplayWakeSettle = wakeSettle
    }

    func setStandardVirtualDisplayTimeout(_ timeout: Duration) {
        standardVirtualDisplayTimeout = timeout
    }

    private func beginStandardVirtualDisplayChange(_ requested: PendingRemoteDisplaySize) {
        awaitedStandardVirtualDisplay = requested
        standardVirtualDisplayTimeoutTask?.cancel()
        standardVirtualDisplayTimeoutTask = nil
        emitAppleRemoteDisplayResizeSettled()
    }

    private func armStandardVirtualDisplayTimeout(for requested: PendingRemoteDisplaySize) {
        guard awaitedStandardVirtualDisplay == requested else { return }
        let timeout = standardVirtualDisplayTimeout
        standardVirtualDisplayTimeoutTask?.cancel()
        standardVirtualDisplayTimeoutTask = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            await self?.timeOutStandardVirtualDisplayChange(requested)
        }
    }

    private func timeOutStandardVirtualDisplayChange(
        _ requested: PendingRemoteDisplaySize
    ) async {
        guard awaitedStandardVirtualDisplay == requested else { return }
        // This task may send the queued size; drop the handle so nothing
        // cancels the task that is writing it.
        standardVirtualDisplayTimeoutTask = nil
        await finishStandardVirtualDisplayChange(timedOut: true)
    }

    /// Ends the in-flight Standard display change and sends the newest
    /// queued size, if any.
    private func finishStandardVirtualDisplayChange(timedOut: Bool) async {
        guard let awaited = awaitedStandardVirtualDisplay else { return }
        if timedOut {
            log.warning(
                "No DisplayInfo2 for virtual display \(awaited.pixelWidth)x"
                    + "\(awaited.pixelHeight); continuing")
        }
        awaitedStandardVirtualDisplay = nil
        standardVirtualDisplayTimeoutTask?.cancel()
        standardVirtualDisplayTimeoutTask = nil
        guard !isDisconnecting,
              let pendingRemoteDisplaySize,
              pendingRemoteDisplaySize != lastSentRemoteDisplaySize else {
            pendingRemoteDisplaySize = nil
            emitAppleRemoteDisplayResizeSettled()
            return
        }
        do {
            try await sendAppleVirtualDisplaySize(pendingRemoteDisplaySize)
        } catch {
            log.error(
                "Could not apply queued virtual display: "
                    + error.localizedDescription)
        }
    }

    /// AppleVNCServer reports a Standard session's new virtual display only in
    /// DisplayInfo2, never with DesktopSize, so synthesize the resize from it.
    /// Returns whether the layout belongs to a requested virtual display.
    private func noteStandardVirtualDisplayLayout(
        _ displays: [AppleDisplayInfo]
    ) async -> Bool {
        guard !requestAppleMediaStream,
              usesAppleVirtualDisplays,
              let requested = lastSentRemoteDisplaySize else { return false }
        let matching = displays.first {
            $0.width == UInt32(requested.pixelWidth)
                && $0.height == UInt32(requested.pixelHeight)
        }
        guard let display = matching ?? (displays.count == 1 ? displays.first : nil),
              display.width > 0, display.height > 0,
              display.width <= UInt32(UInt16.max),
              display.height <= UInt32(UInt16.max) else { return true }
        let width = UInt16(display.width)
        let height = UInt16(display.height)
        if width != fbWidth || height != fbHeight {
            pendingSelectedDisplayResize = FramebufferRect(
                x: 0, y: 0, width: width, height: height,
                encoding: .desktopSize)
            fullFramebufferRequestPending = true
            log.info(
                "Adopting virtual display geometry \(width)x\(height) "
                    + "in place of \(fbWidth)x\(fbHeight)")
        }
        if matching != nil, awaitedStandardVirtualDisplay == requested {
            await finishStandardVirtualDisplayChange(timedOut: false)
        }
        return true
    }

    private func emitAppleRemoteDisplayResizeSettled() {
        scheduleAbsoluteControlRelease()
        appleRemoteDisplayResizeSettledSink?(
            isAppleRemoteDisplayResizeSettled)
    }

    /// Returns the control-mode prefix for a command 29 write: empty when
    /// absolute control is already held or this viewer may not take it.
    /// Every change, including each queued one, pushes the release out.
    private func holdAbsoluteControlForDisplayChange() -> Data {
        guard appleServerCapabilities?.allowsAbsoluteControl == true else {
            return Data()
        }
        absoluteControlDeadlineNanos = DispatchTime.now().uptimeNanoseconds
            &+ Self.nanoseconds(absoluteControlMaximumHold)
        let entering = !absoluteControlActive
        absoluteControlActive = true
        scheduleAbsoluteControlRelease()
        guard entering else { return Data() }
        log.info("Taking absolute control for the display change")
        return AppleControlModeProtocol.setModeMessage(.absoluteControl)
    }

    /// Release 3 s after the last change settles, or at the hold cap.
    private func scheduleAbsoluteControlRelease() {
        guard absoluteControlActive else { return }
        absoluteControlGeneration &+= 1
        let generation = absoluteControlGeneration
        let now = DispatchTime.now().uptimeNanoseconds
        let capDelay = absoluteControlDeadlineNanos > now
            ? absoluteControlDeadlineNanos - now
            : 0
        let delay = isAppleRemoteDisplayResizeSettled
            ? min(Self.nanoseconds(absoluteControlReleaseDelay), capDelay)
            : capDelay
        absoluteControlReleaseTask?.cancel()
        absoluteControlReleaseTask = Task { [weak self] in
            try? await Task.sleep(for: .nanoseconds(Int64(clamping: delay)))
            guard !Task.isCancelled else { return }
            await self?.releaseAbsoluteControl(generation: generation)
        }
    }

    private func releaseAbsoluteControl(generation: UInt64) async {
        guard absoluteControlActive,
              generation == absoluteControlGeneration,
              !isDisconnecting else { return }
        absoluteControlActive = false
        absoluteControlReleaseTask = nil
        let settled = isAppleRemoteDisplayResizeSettled
        do {
            try await sendClientPayload(
                AppleControlModeProtocol.setModeMessage(.control))
            log.info("Returned to normal control (settled=\(settled))")
        } catch {
            log.warning(
                "Could not return to normal control: "
                    + error.localizedDescription)
        }
        // A change that began during the write must not end up in mode 1.
        if absoluteControlActive {
            try? await sendClientPayload(
                AppleControlModeProtocol.setModeMessage(.absoluteControl))
        }
    }

    func setAbsoluteControlTiming(release: Duration, maximumHold: Duration) {
        absoluteControlReleaseDelay = release
        absoluteControlMaximumHold = maximumHold
    }

    private static func nanoseconds(_ duration: Duration) -> UInt64 {
        let components = duration.components
        return UInt64(max(0, components.seconds)) * 1_000_000_000
            + UInt64(max(0, components.attoseconds / 1_000_000_000))
    }

    private nonisolated func appleMediaServerControl(_ payload: Data) -> (encoding: UInt16, body: Data)? {
        parseAppleMediaServerControl(payload, encodingOffset: 14)
            ?? parseAppleMediaServerControl(payload, encodingOffset: 16)
    }

    private nonisolated func parseAppleMediaServerControl(
        _ payload: Data,
        encodingOffset: Int
    ) -> (encoding: UInt16, body: Data)? {
        guard payload.count >= encodingOffset + 4 else { return nil }
        guard let encoding = readUInt16BE(payload, at: encodingOffset),
              let bodyLength = readUInt16BE(payload, at: encodingOffset + 2) else { return nil }

        let bodyStart = payload.startIndex + encodingOffset + 2
        let bodyEnd = bodyStart + Int(bodyLength)
        guard bodyEnd <= payload.endIndex else { return nil }

        switch encoding {
        case 0x450, 0x451, 0x453, 0x455, 0x456:
            return (encoding, Data(payload[bodyStart..<bodyEnd]))
        default:
            return nil
        }
    }

    private func sendClientPayload(_ payload: Data) async throws {
        try await sendClientPayload { payload }
    }

    /// `build` runs at the write's turn, so 0x10 input is encrypted with the
    /// input key in force when it reaches the wire.
    private func sendClientPayload(building build: () throws -> Data) async throws {
        if acceptedAppleMediaStream {
            let label = hasEncryptedAppleMediaControl
                ? "client encrypted payload"
                : "client plaintext media payload"
            try await sendAppleMediaControlPayload { [self] in
                let payload = try build()
                traceAppleMediaClientPayload(label: label, payload: payload)
                return payload
            }
        } else {
            let traces = requestAppleMediaStream
            try await sendControlChannel { [self] in
                let payload = try build()
                if traces {
                    traceAppleMediaClientPayload(label: "client plaintext payload", payload: payload)
                }
                return payload
            }
        }
    }

    private func sendAppleMediaControlPayload(_ payload: Data) async throws {
        try await sendAppleMediaControlPayload { payload }
    }

    private func sendAppleMediaControlPayload(
        building build: () throws -> Data
    ) async throws {
        // Even plain media control must build at the serialized write
        // boundary. Some builders activate a new display request generation.
        try await sendControlChannel { [self] in
            try frameAppleMediaControlPayload(build())
        }
    }

    private func frameAppleMediaControlPayload(_ payload: Data) throws -> Data {
        dumpAppleMediaClientRecordIfRequested(payload)
        if let channel = appleMediaComCryptionChannel {
            var framed = Data()
            appleMediaClientPacketID = try channel.appendFramedRecords(
                of: payload, firstPacketID: appleMediaClientPacketID, to: &framed)
            traceAppleMediaClientFrame(label: "client ComCryption frame", payload: payload, framed: framed)
            return framed
        }

        if appleEncryptedControlChannel == nil,
           stateMachine.selectedSecurityType != .vncAuthentication,
           !appleMediaEnteredThroughMessageOne {
            try ensureAppleEncryptedControlChannel()
        }

        guard let channel = appleEncryptedControlChannel else {
            // VNC Authentication (type 2) has no key-exchange step. Apple
            // servers therefore retain ordinary RFB framing for the media
            // control messages until/unless an encrypted transition is
            // explicitly negotiated.
            traceAppleMediaClientPayload(
                label: "client plaintext media control", payload: payload)
            return payload
        }

        let encrypted = try channel.encrypt(payload)
        guard encrypted.count <= Int(UInt16.max) else {
            throw VNCProtocolError.protocolViolation(
                "Apple encrypted client payload too large: \(encrypted.count) bytes")
        }

        var framed = Data(capacity: 2 + encrypted.count)
        framed.append(UInt8((encrypted.count >> 8) & 0xFF))
        framed.append(UInt8(encrypted.count & 0xFF))
        framed.append(encrypted)
        traceAppleMediaClientFrame(label: "client AES frame", payload: payload, framed: framed)
        return framed
    }

    private nonisolated func traceAppleMediaClientPayload(label: String, payload: Data) {
        guard VNCDiagnostics.isEnabled(
            "ROOTSHELL_VNC_TRACE_APPLE_MEDIA_SEND",
            environment: runtimeEnvironment) else { return }
        VNCLogger(category: "AppleMediaTrace").debug(
            "Apple media send: \(label) payloadLength=\(payload.count) "
                + "prefix=\(hexDump(payload.prefix(96)))")
    }

    private nonisolated func traceAppleMediaClientFrame(label: String, payload: Data, framed: Data) {
        guard VNCDiagnostics.isEnabled(
            "ROOTSHELL_VNC_TRACE_APPLE_MEDIA_SEND",
            environment: runtimeEnvironment) else { return }
        VNCLogger(category: "AppleMediaTrace").debug(
            "Apple media send: \(label) payloadLength=\(payload.count) "
                + "frameLength=\(framed.count) payloadPrefix=\(hexDump(payload.prefix(96))) "
                + "framePrefix=\(hexDump(framed.prefix(96)))")
    }

    private nonisolated func hexDump(_ data: some Collection<UInt8>) -> String {
        data.map { String(format: "%02x", $0) }.joined(separator: " ")
    }

    private func ensureAppleEncryptedControlChannel() throws {
        guard appleEncryptedControlChannel == nil else { return }
        guard let key = appleSessionKey else {
            throw VNCProtocolError.protocolViolation("Apple session key is unavailable")
        }
        appleEncryptedControlChannel = try AESCBCChannel(sendKey: key, recvKey: key)
    }

    private func drainAppleMediaControlRecord() async throws {
        let chunk = try await readControlChannel(upTo: 4096)
        dumpAppleMediaTCPChunkIfRequested(chunk)
        drainedAppleMediaControlBytes += chunk.count
        appleMediaControlBuffer.append(chunk)

        var plaintextPrefix: Data?
        var decryptError: String?

        if appleMediaComCryptionChannel != nil || appleEncryptedControlChannel != nil {
            while let encryptedRecord = nextAppleEncryptedControlRecord() {
                // Only a decryption failure can justify trying the legacy
                // channel. Once decrypted, a parsing error belongs to the
                // read loop, even for a header split across several records.
                var record: AppleComCryptionChannel.Record?
                if appleMediaComCryptionChannel != nil {
                    do {
                        record = try decryptAppleMediaComCryptionRecord(encryptedRecord)
                    } catch let error as VNCProtocolError where error.isEncryptionRefusal {
                        throw error
                    } catch {
                        if encryptedRecord.count >= 1024 {
                            decryptError = "Apple ComCryption: \(error.localizedDescription)"
                            continue
                        }
                    }
                }

                let plaintext: Data
                if let record {
                    plaintext = record.payload
                    dumpAppleMediaPlaintextIfRequested(plaintext)
                } else if let channel = appleEncryptedControlChannel {
                    do {
                        plaintext = try channel.decrypt(encryptedRecord)
                    } catch let error as VNCProtocolError where error.isEncryptionRefusal {
                        throw error
                    } catch {
                        decryptError = error.localizedDescription
                        continue
                    }
                } else {
                    decryptError = "Apple encrypted channel is unavailable"
                    continue
                }

                dumpAppleMediaServerRecordIfRequested(plaintext)
                if isAppleFileTransferRecord(plaintext) {
                    try await ingestAppleDecryptedRFBPayload(plaintext)
                    continue
                }
                plaintextPrefix = record?.plaintextPrefix ?? Data(plaintext.prefix(64))
                decryptError = describeAppleMediaPlaintext(plaintext)
                if try await handleAppleMediaServerControlIfPresent(plaintext) {
                    continue
                }
                let isAVCMediaRecord = findAppleAVCMediaMessage(in: plaintext) != nil
                _ = try await handleAppleAVCServerMediaMessageIfPresent(plaintext)
                try await sendAppleMediaPostAnswerViewerInfoIfNeeded(for: plaintext)
                let startsRFBRecord = plaintext.first.map(isAppleRFBServerMessageType) ?? false
                if !isAVCMediaRecord, !appleDecryptedRFBBuffer.isEmpty || startsRFBRecord {
                    try await ingestAppleDecryptedRFBPayload(plaintext)
                }
                let candidatePackets = extractAppleMediaRTPPackets(from: plaintext)
                for packet in confirmedAppleMediaRTPPackets(from: candidatePackets) {
                    emitAppleMediaRTPPacket(packet)
                }
            }

            if plaintextPrefix == nil, decryptError == nil {
                if let pendingLength = pendingAppleEncryptedRecordLength() {
                    decryptError = "waiting for encrypted record: buffered=\(appleMediaControlBuffer.count) expected=\(pendingLength)"
                } else if let channel = appleEncryptedControlChannel,
                          let candidate = tryAppleMediaBlockStreamDecrypt(channel: channel) {
                    plaintextPrefix = candidate.plaintextPrefix
                    decryptError = candidate.diagnostic
                } else {
                    decryptError = describeAppleMediaEncryptedBuffer()
                }
            }

            if appleMediaControlBuffer.count > appleMediaControlBufferLimit {
                let retained = Data(appleMediaControlBuffer.suffix(4096))
                appleMediaControlBuffer = retained
                if decryptError == nil {
                    decryptError = "buffer exceeded \(appleMediaControlBufferLimit) bytes without a complete encrypted record"
                }
            }
        }

        emitAppleMediaControlDiagnostic(
            encryptedLength: chunk.count,
            encryptedPrefix: Data(chunk.prefix(64)),
            plaintextPrefix: plaintextPrefix,
            decryptError: decryptError
        )
        latestAppleMediaControlDiagnostic = decryptError

        if drainedAppleMediaControlBytes <= 4096 {
            log.debug("Drained Apple media TCP control stream chunk \(chunk.count) bytes")
        }
    }

    private func drainAppleDecryptedRFBBuffer() async throws {
        while true {
            guard appleDecryptedRFBBuffer.count >= 1 else { return }
            let base = appleDecryptedRFBBuffer.startIndex
            let messageType = appleDecryptedRFBBuffer[base]

            switch messageType {
            case 0:
                guard try await drainAppleDecryptedFramebufferUpdate() else { return }
            case 2:
                appleDecryptedRFBBuffer.removeSubrange(base..<base + 1)
                continuation?.yield(.bell)
            case 3:
                guard try drainAppleDecryptedServerCutText() else { return }
            case AppleClipboardProtocol.packedScrapMessageType:
                guard try drainAppleDecryptedPackedClipboard() else { return }
            case AppleFileTransferProtocol.uploadRequestMessageType,
                 AppleFileTransferProtocol.dragMessageType,
                 AppleFileTransferProtocol.fileCopyMessageType:
                guard try drainAppleDecryptedFileTransfer(messageType) else { return }
            case 0x14:
                guard base + 8 <= appleDecryptedRFBBuffer.endIndex else {
                    return
                }
                let body = appleDecryptedRFBBuffer[(base + 1)..<(base + 8)]
                appleDecryptedRFBBuffer.removeSubrange(base..<base + 8)
                await handleAppleStateChange(body)
            default:
                return
            }
        }
    }

    /// Feed one authenticated control-channel payload into the ordinary RFB
    /// message parser. Apple may split an update across encrypted records, so
    /// incomplete data remains buffered for the next call.
    func ingestAppleDecryptedRFBPayload(_ payload: Data) async throws {
        appleDecryptedRFBBuffer.append(payload)
        do {
            try await drainAppleDecryptedRFBBuffer()
        } catch {
            // Incomplete messages return normally. A failed message cannot
            // be resumed, so release its storage before the session closes.
            appleDecryptedRFBBuffer.removeAll(keepingCapacity: false)
            decryptedUpdate = nil
            throw error
        }
        let limit = appleDecryptedRFBBufferLimit
        if appleDecryptedRFBBuffer.count > limit {
            log.error(
                "Apple decrypted RFB buffer exceeded the protocol maximum of "
                    + "\(limit) bytes without draining "
                    + "(\(appleDecryptedRFBBuffer.count) buffered); "
                    + "discarding to restore progress")
            appleDecryptedRFBBuffer.removeAll(keepingCapacity: false)
            decryptedUpdate = nil
        }
    }

    private nonisolated func isAppleRFBServerMessageType(
        _ messageType: UInt8
    ) -> Bool {
        switch messageType {
        // File-transfer types are matched on their whole header instead
        // (`appleFileTransferMessageStarts`): media controls can start with them.
        case 0, 2, 3, 0x14,
             AppleClipboardProtocol.packedScrapMessageType:
            return true
        default:
            return false
        }
    }

    /// File-transfer records, including the rest of a message split across
    /// records, bypass the media scanners: file bytes can look like RTP.
    private func isAppleFileTransferRecord(_ payload: Data) -> Bool {
        if let pending = appleDecryptedRFBBuffer.first {
            return pending == AppleFileTransferProtocol.fileCopyMessageType
                || pending == AppleFileTransferProtocol.dragMessageType
                || pending == AppleFileTransferProtocol.uploadRequestMessageType
        }
        return appleFileTransferMessageStarts(in: payload)
    }

    /// Returns false until the whole message is buffered.
    private func drainAppleDecryptedFileTransfer(_ messageType: UInt8) throws -> Bool {
        let buffer = appleDecryptedRFBBuffer
        let base = buffer.startIndex
        let available = buffer.endIndex - base
        func slice(_ start: Int, _ end: Int) -> Data { Data(buffer[base + start..<base + end]) }

        let end: Int
        let event: SessionEvent?
        switch messageType {
        case AppleFileTransferProtocol.uploadRequestMessageType:
            let headerSize = AppleFileTransferProtocol.uploadRequestHeaderSize
            guard available >= headerSize else { return false }
            let header = slice(0, headerSize)
            end = headerSize + (try AppleFileTransferProtocol.uploadRequestPathLength(header: header))
            guard available >= end else { return false }
            event = AppleFileTransferProtocol.uploadRequest(header: header, path: slice(headerSize, end))
                .map { .appleUploadRequest($0) }
        case AppleFileTransferProtocol.dragMessageType:
            let headerSize = AppleFileTransferProtocol.dragHeaderSize
            guard available >= headerSize else { return false }
            let header = slice(0, headerSize)
            end = headerSize + (try AppleFileTransferProtocol.dragOutReplyLength(header: header))
            guard available >= end else { return false }
            event = .appleDragOutReply(AppleFileTransferProtocol.dragOutReply(
                header: header, compressed: slice(headerSize, end)))
        default:
            let prefixSize = AppleFileTransferProtocol.fileCopyPrefixSize
            guard available >= prefixSize else { return false }
            end = prefixSize + (try AppleFileTransferProtocol.fileCopyPayloadLength(
                prefix: slice(0, prefixSize)))
            guard available >= end else { return false }
            let message = AppleFileTransferProtocol.serverMessage(payload: slice(prefixSize, end))
            appleDecryptedRFBBuffer.removeSubrange(base..<base + end)
            if let message { yieldFileCopy(message) }
            return true
        }
        appleDecryptedRFBBuffer.removeSubrange(base..<base + end)
        if let event { continuation?.yield(event) }
        return true
    }

    /// Counts file data until the session reports it written.
    private func yieldFileCopy(_ message: AppleFileTransferProtocol.ServerMessage) {
        outstandingFileTransferBytes += message.dataByteCount
        continuation?.yield(.appleFileCopy(message))
    }

    /// The session wrote `count` bytes of file data from ``SessionEvent/appleFileCopy(_:)``.
    public func acknowledgeFileTransferBytes(_ count: Int) {
        outstandingFileTransferBytes = max(0, outstandingFileTransferBytes - count)
        guard outstandingFileTransferBytes <= Self.maximumOutstandingFileTransferBytes else { return }
        releaseFileTransferCreditWaiter()
    }

    /// Stops reading while disk writes lag behind, so the Mac's sender waits
    /// on TCP instead of the download piling up in memory.
    private func waitForFileTransferCredit() async {
        while outstandingFileTransferBytes > Self.maximumOutstandingFileTransferBytes,
              !Task.isCancelled {
            await withTaskCancellationHandler {
                await withCheckedContinuation { fileTransferCreditWaiter = $0 }
            } onCancel: {
                Task { await self.releaseFileTransferCreditWaiter() }
            }
        }
    }

    private func releaseFileTransferCreditWaiter() {
        fileTransferCreditWaiter?.resume()
        fileTransferCreditWaiter = nil
    }

    private func drainAppleDecryptedFramebufferUpdate() async throws -> Bool {
        let update = decryptedUpdate ?? (
            requestGeneration: displayRequestGeneration, budget: framebufferUpdateBudget)
        if decryptedUpdate == nil {
            decryptedUpdate = update
            await waitForPriorFramebufferUpdates()
        }
        // Replay reservations from zero on every pass over the buffered prefix.
        var budget = update.budget
        let requestGeneration = update.requestGeneration
        let base = appleDecryptedRFBBuffer.startIndex
        guard base + 4 <= appleDecryptedRFBBuffer.endIndex else { return false }

        let rectCount = Int(UInt16(appleDecryptedRFBBuffer[base + 2]) << 8
            | UInt16(appleDecryptedRFBBuffer[base + 3]))
        var offset = base + 4
        var rectsWithData: [(FramebufferRect, Data)] = []
        rectsWithData.reserveCapacity(rectCount)
        var pendingResize: FramebufferRect?

        for _ in 0..<rectCount {
            guard offset + FramebufferRect.wireSize <= appleDecryptedRFBBuffer.endIndex else { return false }
            var reader = MessageReader(data: Data(appleDecryptedRFBBuffer[offset..<offset + FramebufferRect.wireSize]))
            let rect = try readFramebufferRect(from: &reader, requestGeneration: requestGeneration)
            offset += FramebufferRect.wireSize

            let pixelDataLength: Int
            switch rect.encoding {
            case .raw:
                pixelDataLength = Int(rect.width) * Int(rect.height) * pixelFormat.bytesPerPixel
            case .zlib, .zrle:
                guard offset + 4 <= appleDecryptedRFBBuffer.endIndex else { return false }
                let b0 = UInt32(appleDecryptedRFBBuffer[offset]) << 24
                let b1 = UInt32(appleDecryptedRFBBuffer[offset + 1]) << 16
                let b2 = UInt32(appleDecryptedRFBBuffer[offset + 2]) << 8
                let b3 = UInt32(appleDecryptedRFBBuffer[offset + 3])
                let compressedLength = Int(b0 | b1 | b2 | b3)
                pixelDataLength = 4 + compressedLength
            case .copyRect:
                pixelDataLength = 4
            case .desktopSize:
                pixelDataLength = 0
            case .extendedDesktopSize:
                guard offset + ExtendedDesktopSizePayload.headerWireSize
                        <= appleDecryptedRFBBuffer.endIndex else { return false }
                pixelDataLength = ExtendedDesktopSizePayload.wireSize(
                    screenCount: appleDecryptedRFBBuffer[offset])
            case .mediaStreamOffer:
                pixelDataLength = AppleMediaStreamOffer.wirePayloadSize
            case .appleH264:
                guard offset + 2 <= appleDecryptedRFBBuffer.endIndex else {
                    return false
                }
                let length = Int(appleDecryptedRFBBuffer[offset]) << 8
                    | Int(appleDecryptedRFBBuffer[offset + 1])
                pixelDataLength = 2 + length
            case .encryptionInfo, .serverDisplayInfo, .mediaStreamAnswer:
                pixelDataLength = 0
            case .cursor:
                let pixelBytes = Int(rect.width) * Int(rect.height) * pixelFormat.bytesPerPixel
                let maskBytes = Int((Int(rect.width) + 7) / 8) * Int(rect.height)
                pixelDataLength = pixelBytes + maskBytes
            case .xCursor:
                let rowBytes = (Int(rect.width) + 7) / 8
                let bitmapBytes = rowBytes * Int(rect.height)
                pixelDataLength = bitmapBytes == 0 ? 0 : 6 + bitmapBytes * 2
            case .unknown(let value) where value == 1100:
                pixelDataLength = 0
            case .unknown(let value) where value == 1101:
                guard offset + 10 <= appleDecryptedRFBBuffer.endIndex else {
                    return false
                }
                let count = Int(appleDecryptedRFBBuffer[offset + 8]) << 8
                    | Int(appleDecryptedRFBBuffer[offset + 9])
                pixelDataLength = 10 + count * 28
            case .unknown(let value) where value == 1104:
                guard offset + 8 <= appleDecryptedRFBBuffer.endIndex else {
                    return false
                }
                let b0 = UInt32(appleDecryptedRFBBuffer[offset + 4]) << 24
                let b1 = UInt32(appleDecryptedRFBBuffer[offset + 5]) << 16
                let b2 = UInt32(appleDecryptedRFBBuffer[offset + 6]) << 8
                let b3 = UInt32(appleDecryptedRFBBuffer[offset + 7])
                pixelDataLength = 8 + Int(b0 | b1 | b2 | b3)
            case .unknown(let value)
                where value == 1105 || value == 1107
                    || value == 1109 || value == 1110:
                // Apple HEVC control rectangles carry a UInt16 byte count.
                // They can share a framebuffer update with CursorImageAlpha;
                // consuming every preceding rectangle is required to reach it.
                guard offset + 2 <= appleDecryptedRFBBuffer.endIndex else {
                    return false
                }
                let length = Int(appleDecryptedRFBBuffer[offset]) << 8
                    | Int(appleDecryptedRFBBuffer[offset + 1])
                pixelDataLength = 2 + length
            default:
                // `false` means "incomplete, wait for more bytes", which is
                // only true for an encoding whose framing we know. For a
                // content encoding we cannot frame, no amount of further data
                // resolves it: the drain wedges permanently and the decrypted
                // buffer grows forever behind it. Resynchronize instead: the
                // ingest heuristic only feeds records that begin with a known
                // RFB message type once the buffer is empty, so dropping the
                // wedged bytes lets the channel pick up the next clean record.
                if rect.encoding.isUnframeableContent {
                    log.error(
                        "Unsupported framebuffer encoding "
                            + "\(rect.encoding.rawValue) (\(rect.encoding.displayName)) "
                            + "on the Apple control channel for rect "
                            + "\(rect.width)x\(rect.height); "
                            + "dropping \(appleDecryptedRFBBuffer.count) buffered bytes to resynchronize")
                    appleDecryptedRFBBuffer.removeAll(keepingCapacity: true)
                    decryptedUpdate = nil
                }
                return false
            }

            try budget.reserve(pixelDataLength)
            guard offset + pixelDataLength <= appleDecryptedRFBBuffer.endIndex else { return false }
            let pixelData = Data(appleDecryptedRFBBuffer[offset..<offset + pixelDataLength])
            offset += pixelDataLength
            if rect.encoding == .extendedDesktopSize {
                let layout = try ExtendedDesktopSizePayload(data: pixelData)
                try await noteStandardDesktopSizeSupport(layout, in: rect)
            } else if rect.encoding == .mediaStreamOffer {
                try await handleAppleMediaStreamOfferPayload(pixelData)
            } else if rect.encoding == .appleH264,
                      pixelData.count == AppleMediaStreamOffer.wirePayloadSize + 2 {
                try await handleAppleMediaStreamOfferPayload(
                    Data(pixelData.dropFirst(2)))
            } else if case .unknown(let value) = rect.encoding {
                switch value {
                case 1104:
                    try await requestAppleMediaReconfigurationIfNeeded()
                case 1105:
                    try await handleAppleMediaDisplayInfo2(pixelData)
                case 1109:
                    try await sendAppleMediaInitialSetDisplayIfNeeded()
                    try await sendAppleMediaAutoFrameUpdateIfNeeded()
                case 1110:
                    try await sendAppleMediaInitialSetDisplayIfNeeded()
                    try await sendAppleMediaAutoFrameUpdateIfNeeded()
                    try await sendAppleMediaServerConfigurationIfRequested()
                default:
                    break
                }
            }
            rectsWithData.append((rect, pixelData))
            if rect.isSuccessfulDesktopResize {
                pendingResize = rect
            }
        }

        appleDecryptedRFBBuffer.removeSubrange(base..<offset)
        decryptedUpdate = nil
        if let resize = pendingResize, isCurrentResize(resize) {
            usesDeferredAppleDisplayLayout = false
            try await acceptFramebufferResize(width: resize.width, height: resize.height)
        }
        // Match the ordinary framebuffer path's single-update credit. The
        // consumer applies cursor/layout metadata, then finishFramebufferUpdate
        // sends the next encrypted incremental request.
        chargeFramebufferUpdate(payloadBytes: budget.used)
        deferredUpdateRequest = true
        continuation?.yield(.framebufferUpdate(rectsWithData))
        return true
    }

    /// Publish a stream offer to the session owner. Media for the offered
    /// stream can follow as soon as the offer is answered, so a sink scoped
    /// to the previous offer is detached first.
    private func publishAppleMediaStreamOffer(_ offer: AppleMediaStreamOffer) {
        if appleMediaPacketHandoff.retireOfferScopedSink() {
            log.info("Holding media packets until the sink for the new stream offer is installed")
        }
        continuation?.yield(.mediaStreamOffer(offer))
    }

    private func handleAppleMediaStreamOfferPayload(_ offerData: Data) async throws {
        if virtualDisplayReleaseRequested {
            // Not a stream to set up: the offer only confirms the request.
            finishVirtualDisplayRelease(confirmed: true)
            return
        }
        try refuseUnrequestedAppleMedia()
        guard !appleMediaInUse else { return }
        var offerReader = MessageReader(data: offerData)
        let offer = try AppleMediaStreamOffer(reader: &offerReader)
        if !isAppleMediaComCryptionTransition(offer.rawPayload) {
            // DisplayInfo2 is authoritative for the stream display count; keep
            // the offer-field interpretation only for old virtual-display servers.
            if appleMediaDisplayInfos.isEmpty,
               requestsVirtualDisplays {
                appleMediaDisplayCount = selectedAppleMediaDisplayCount(
                    offered: offer.videoStreamDisplayCount,
                    requested: requestedDisplayCount)
            }
            let offersHDR = offer.videoStream1Flags.map { flags in
                flags & 0x02 != 0
            } ?? false
            appleMediaHDRStreams = [offersHDR]
            log.info(
                "Apple media offer: video flags=\(offer.videoStream1Flags.map { String(format: "0x%02X", $0) } ?? "none") "
                    + "hdr=\(offersHDR)")
        }
        try configureAppleMediaComCryptionIfPresent(offer.rawPayload)
        try await configureAppleMediaUDP(for: offer)
        publishAppleMediaStreamOffer(offer)
        let actions = stateMachine.handle(event: .receivedMediaStreamOffer(offer))
        try await executeActions(actions)
    }

    /// A Standard session asks for no media stream, only for the release of a
    /// virtual display. Taking an offer would bring in another key, and
    /// pictures from outside the encrypted stream.
    private func refuseUnrequestedAppleMedia() throws {
        guard !requestAppleMediaStream else { return }
        throw VNCProtocolError.encryptionRefused(
            "the server started a media stream that was not asked for")
    }

    private func drainAppleDecryptedServerCutText() throws -> Bool {
        let base = appleDecryptedRFBBuffer.startIndex
        guard base + 8 <= appleDecryptedRFBBuffer.endIndex else { return false }
        let length = Int(UInt32(appleDecryptedRFBBuffer[base + 4]) << 24
            | UInt32(appleDecryptedRFBBuffer[base + 5]) << 16
            | UInt32(appleDecryptedRFBBuffer[base + 6]) << 8
            | UInt32(appleDecryptedRFBBuffer[base + 7]))
        guard base + 8 + length <= appleDecryptedRFBBuffer.endIndex else { return false }

        let textData = Data(appleDecryptedRFBBuffer[base + 8..<base + 8 + length])
        let text = String(data: textData, encoding: .utf8)
            ?? String(data: textData, encoding: .isoLatin1)
            ?? ""
        appleDecryptedRFBBuffer.removeSubrange(base..<base + 8 + length)
        continuation?.yield(.clipboardContent(.text(text)))
        return true
    }

    private func drainAppleDecryptedPackedClipboard() throws -> Bool {
        let base = appleDecryptedRFBBuffer.startIndex
        let headerSize = AppleClipboardProtocol.packedScrapHeaderSize
        guard base + headerSize <= appleDecryptedRFBBuffer.endIndex else {
            return false
        }

        let uncompressedLength = Int(
            AppleClipboardProtocol.uint32BE(
                appleDecryptedRFBBuffer, at: base + 8) ?? 0)
        let compressedLength = Int(
            AppleClipboardProtocol.uint32BE(
                appleDecryptedRFBBuffer, at: base + 12) ?? 0)
        guard uncompressedLength <= AppleClipboardProtocol.maximumClipboardSize,
              compressedLength <= AppleClipboardProtocol.maximumClipboardSize else {
            throw VNCProtocolError.protocolViolation(
                "Apple clipboard size is out of range")
        }

        let messageEnd = base + headerSize + compressedLength
        guard messageEnd <= appleDecryptedRFBBuffer.endIndex else {
            return false
        }
        let requestID = AppleClipboardProtocol.uint32BE(appleDecryptedRFBBuffer, at: base + 4)!
        let compressed = Data(appleDecryptedRFBBuffer[
            base + headerSize..<messageEnd])
        appleDecryptedRFBBuffer.removeSubrange(base..<messageEnd)
        decodeApplePackedClipboard(
            compressed, requestID: requestID,
            uncompressedLength: uncompressedLength)
        return true
    }

    /// The stream key and IV of a 0x44f ComCryption transition, each wrapped
    /// in AES-ECB under the session key.
    private nonisolated func wrappedAppleComCryptionKey(
        _ payload: Data
    ) -> (key: Data, iv: Data)? {
        guard isAppleMediaComCryptionTransition(payload) else { return nil }
        let base = payload.startIndex
        let encryptedKey = Data(payload[base + 4..<base + 20])
        let encryptedIV = Data(payload[base + 20..<base + 36])
        guard !encryptedKey.allSatisfy({ $0 == 0 }),
              !encryptedIV.allSatisfy({ $0 == 0 }) else {
            return nil
        }
        return (encryptedKey, encryptedIV)
    }

    /// The stream key and IV of a 0x44f payload, or nil when it carries none.
    /// Every key from the server passes here. Nothing authenticates the
    /// payload, so this ends the session for a block that this viewer
    /// encrypted itself, and for one block in both places.
    private func unwrappedAppleStreamKey(_ payload: Data) throws -> (key: Data, iv: Data)? {
        guard let wrapped = wrappedAppleComCryptionKey(payload) else { return nil }
        guard let sessionKey = appleSessionKey else {
            throw VNCProtocolError.protocolViolation("Apple session key is unavailable")
        }
        guard wrapped.key != wrapped.iv,
              !appleSentKeyBlocks.mayContain(wrapped.key),
              !appleSentKeyBlocks.mayContain(wrapped.iv) else {
            throw VNCProtocolError.encryptionRefused(
                "the server sent an encryption key that somebody else can know")
        }
        let unwrap = try AESCBCChannel(sendKey: sessionKey, recvKey: sessionKey)
        return (try unwrap.decryptECBBlock(wrapped.key), try unwrap.decryptECBBlock(wrapped.iv))
    }

    private func configureAppleMediaComCryptionIfPresent(_ payload: Data) throws {
        guard let (key, iv) = try unwrappedAppleStreamKey(payload) else { return }

        try ensureAppleEncryptedControlChannel()
        applePreviousMediaComCryptionChannel = appleMediaComCryptionChannel
        applePreviousMediaServerPacketID = appleMediaServerPacketID
        appleMediaComCryptionChannel = try AppleComCryptionChannel(key: key, iv: iv)
        // From here the Mac decrypts input events with the stream key too.
        appleInputEncryptionKey = key
        appleMediaServerPacketID = 0
        appleMediaClientPacketID = 0
        // Encrypted session: SRTP keys will follow on the control channel, so
        // early media datagrams must be buffered, not dropped as undecryptable.
        appleMediaExpectsSRTP = true
        appleMediaSRTPDecryptor.setExpectsSRTP(true)
        log.debug("Configured Apple media ComCryption from 0x44f encryption info")
    }

    private nonisolated func isAppleMediaComCryptionTransition(_ payload: Data) -> Bool {
        guard payload.count >= 36 else { return false }
        let base = payload.startIndex
        let mode = UInt32(payload[base]) << 24
            | UInt32(payload[base + 1]) << 16
            | UInt32(payload[base + 2]) << 8
            | UInt32(payload[base + 3])
        return mode == 1
    }

    private func decryptAppleMediaComCryptionRecord(
        _ encryptedRecord: Data
    ) throws -> AppleComCryptionChannel.Record {
        if let previous = applePreviousMediaComCryptionChannel {
            do {
                let record = try previous.decryptRecord(
                    encryptedRecord,
                    expectedPacketID: applePreviousMediaServerPacketID)
                applePreviousMediaServerPacketID = record.packetID &+ 1
                return record
            } catch let error as VNCProtocolError where error.isEncryptionRefusal {
                throw error
            } catch {
                // Old-channel records are contiguous. Its first authentication
                // failure is the generation boundary; discard the now-advanced
                // CBC state and try the untouched replacement channel.
                applePreviousMediaComCryptionChannel = nil
            }
        }
        guard let channel = appleMediaComCryptionChannel else {
            throw VNCProtocolError.protocolViolation("Apple media ComCryption channel is unavailable")
        }

        let record = try channel.decryptRecord(encryptedRecord, expectedPacketID: appleMediaServerPacketID)
        appleMediaServerPacketID = record.packetID &+ 1
        return record
    }

    private nonisolated func dumpAppleMediaTCPChunkIfRequested(_ chunk: Data) {
        #if DEBUG
        guard let path = VNCDiagnostics.value(
            for: "ROOTSHELL_VNC_DUMP_MEDIA_TCP",
            environment: runtimeEnvironment) else { return }
        appendPrivateDiagnosticData(chunk, to: path)
        #endif
    }

    private nonisolated func dumpAppleMediaPlaintextIfRequested(_ payload: Data) {
        #if DEBUG
        guard let path = VNCDiagnostics.value(
            for: "ROOTSHELL_VNC_DUMP_MEDIA_PLAINTEXT",
            environment: runtimeEnvironment) else { return }
        appendPrivateDiagnosticData(payload, to: path)
        #endif
    }

    /// Append each decrypted server control record to a file, length-framed
    /// (4-byte big-endian length prefix + payload) so individual records can be
    /// split back out. Use to capture the exact server->client media-config
    /// records (0x451/0x455/0x456 and the AVC media message) from a real server.
    private nonisolated func dumpAppleMediaServerRecordIfRequested(_ payload: Data) {
        #if DEBUG
        guard let path = VNCDiagnostics.value(
            for: "ROOTSHELL_VNC_DUMP_SERVER_RECORDS",
            environment: runtimeEnvironment) else { return }
        let framed = appleMediaDumpFrame(direction: 0x53 /* 'S' */, payload: payload)
        appendPrivateDiagnosticData(framed, to: path)
        #endif
    }

    /// Frame a dumped media record: [dir:1][monotonic ns:8 BE][len:4 BE][payload].
    /// The timestamp lets the client- and server-record dumps be merge-sorted
    /// into the exact bidirectional wire order.
    private nonisolated func appleMediaDumpFrame(direction: UInt8, payload: Data) -> Data {
        let ts = DispatchTime.now().uptimeNanoseconds
        let count = UInt32(payload.count)
        var framed = Data([direction])
        for shift in stride(from: 56, through: 0, by: -8) {
            framed.append(UInt8((ts >> UInt64(shift)) & 0xff))
        }
        for shift in [24, 16, 8, 0] {
            framed.append(UInt8((count >> UInt32(shift)) & 0xff))
        }
        framed.append(payload)
        return framed
    }

    /// Append each outgoing client media record (plaintext, before encryption)
    /// to a file, length-framed, so the full bidirectional media negotiation
    /// order can be reconstructed alongside the server-record dump.
    private nonisolated func dumpAppleMediaClientRecordIfRequested(_ payload: Data) {
        #if DEBUG
        guard let path = VNCDiagnostics.value(
            for: "ROOTSHELL_VNC_DUMP_CLIENT_RECORDS",
            environment: runtimeEnvironment) else { return }
        let framed = appleMediaDumpFrame(direction: 0x43 /* 'C' */, payload: payload)
        appendPrivateDiagnosticData(framed, to: path)
        #endif
    }

    private func tryAppleMediaBlockStreamDecrypt(
        channel: AESCBCChannel
    ) -> (plaintextPrefix: Data, diagnostic: String)? {
        guard appleMediaControlBuffer.count >= 32 else { return nil }

        for offset in 0..<min(16, appleMediaControlBuffer.count) {
            let start = appleMediaControlBuffer.startIndex + offset
            let candidateLength = appleMediaControlBuffer.endIndex - start
            guard candidateLength >= 32, candidateLength % 16 == 0 else { continue }

            let encrypted = Data(appleMediaControlBuffer[start..<appleMediaControlBuffer.endIndex])
            guard let plaintext = try? channel.decryptNoPadding(encrypted) else { continue }

            let candidatePackets = extractAppleMediaRTPPackets(from: plaintext)
            let packets = confirmedAppleMediaRTPPackets(from: candidatePackets)
            for packet in packets {
                emitAppleMediaRTPPacket(packet)
            }

            let diagnostic = describeAppleMediaPlaintext(plaintext)
                ?? "plaintext scan: \(plaintext.count) bytes"
            if !packets.isEmpty {
                appleMediaControlBuffer.removeSubrange(
                    appleMediaControlBuffer.startIndex..<appleMediaControlBuffer.endIndex)
                return (Data(plaintext.prefix(64)), "block stream offset=\(offset) \(diagnostic)")
            }

            if looksLikeAppleMediaPlaintext(plaintext) {
                return (Data(plaintext.prefix(64)), "block stream offset=\(offset) \(diagnostic)")
            }
        }

        return nil
    }

    private func pendingAppleEncryptedRecordLength() -> Int? {
        guard appleMediaControlBuffer.count >= 2 else { return nil }
        let base = appleMediaControlBuffer.startIndex
        let length = Int(UInt16(appleMediaControlBuffer[base]) << 8
            | UInt16(appleMediaControlBuffer[base + 1]))
        guard length >= 32, length % 16 == 0 else { return nil }
        let totalLength = 2 + length
        return appleMediaControlBuffer.count < totalLength ? totalLength : nil
    }

    private func looksLikeAppleMediaPlaintext(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        let bytes = [UInt8](data.prefix(min(data.count, 512)))
        for offset in bytes.indices where offset + 12 <= bytes.count {
            if bytes[offset] == 0x80 || bytes[offset] == 0x90 {
                let payloadType = bytes[offset + 1] & 0x7F
                if payloadType >= 96 {
                    return true
                }
            }
        }
        return false
    }

    private func nextAppleEncryptedControlRecord() -> Data? {
        while appleMediaControlBuffer.count >= 2 {
            let base = appleMediaControlBuffer.startIndex
            let length = Int(UInt16(appleMediaControlBuffer[base]) << 8
                | UInt16(appleMediaControlBuffer[base + 1]))

            guard length >= 32,
                  length <= UInt16.max,
                  length % 16 == 0 else {
                return nil
            }

            let recordEnd = base + 2 + length
            guard recordEnd <= appleMediaControlBuffer.endIndex else {
                return nil
            }

            let encrypted = Data(appleMediaControlBuffer[base + 2..<recordEnd])
            appleMediaControlBuffer.removeSubrange(base..<recordEnd)
            return encrypted
        }

        return nil
    }

    private func describeAppleMediaEncryptedBuffer() -> String {
        guard !appleMediaControlBuffer.isEmpty else {
            return "encrypted stream scan: empty buffer"
        }

        let bytes = [UInt8](appleMediaControlBuffer.prefix(min(appleMediaControlBuffer.count, 2048)))
        let firstU16: String
        if bytes.count >= 2 {
            let value = UInt16(bytes[0]) << 8 | UInt16(bytes[1])
            firstU16 = "\(value)"
        } else {
            firstU16 = "n/a"
        }

        let firstU32: String
        if bytes.count >= 4 {
            let value = UInt32(bytes[0]) << 24
                | UInt32(bytes[1]) << 16
                | UInt32(bytes[2]) << 8
                | UInt32(bytes[3])
            firstU32 = "\(value)"
        } else {
            firstU32 = "n/a"
        }

        var rawRTPOffsets: [String] = []
        for offset in bytes.indices where offset + 12 <= bytes.count && (bytes[offset] == 0x80 || bytes[offset] == 0x90) {
            let payloadType = bytes[offset + 1] & 0x7F
            if payloadType >= 96 {
                let sequence = UInt16(bytes[offset + 2]) << 8 | UInt16(bytes[offset + 3])
                rawRTPOffsets.append("@\(offset):pt=\(payloadType),seq=\(sequence)")
                if rawRTPOffsets.count == 4 { break }
            }
        }

        return "encrypted stream scan: buffered=\(appleMediaControlBuffer.count) "
            + "firstU16=\(firstU16) firstU32=\(firstU32) "
            + "blockAligned=\(appleMediaControlBuffer.count % 16 == 0) "
            + "rawRTP=\(rawRTPOffsets.isEmpty ? "none" : rawRTPOffsets.joined(separator: ";"))"
    }

    private func describeAppleMediaPlaintext(_ data: Data) -> String? {
        if let mediaControlDescription = describeAppleAVCMediaControlPlaintext(data) {
            return mediaControlDescription
        }
        if let control = appleMediaServerControl(data) {
            return "Apple media server control: encoding=0x\(String(control.encoding, radix: 16)) bodyLength=\(control.body.count)"
        }
        if let shortControlDescription = describeAppleMediaShortControlPayload(data) {
            return shortControlDescription
        }

        guard data.count >= 12 else {
            return "plaintext scan: too short for RTP"
        }

        let bytes = [UInt8](data.prefix(min(data.count, 2048)))
        var rtpOffsets: [String] = []
        for offset in bytes.indices where offset + 12 <= bytes.count && (bytes[offset] & 0xC0) == 0x80 {
            let payloadType = bytes[offset + 1] & 0x7F
            let sequence = UInt16(bytes[offset + 2]) << 8 | UInt16(bytes[offset + 3])
            let timestamp = UInt32(bytes[offset + 4]) << 24
                | UInt32(bytes[offset + 5]) << 16
                | UInt32(bytes[offset + 6]) << 8
                | UInt32(bytes[offset + 7])
            rtpOffsets.append("@\(offset):pt=\(payloadType),seq=\(sequence),ts=\(timestamp)")
            if rtpOffsets.count == 4 { break }
        }

        var framedOffsets: [String] = []
        for offset in bytes.indices {
            if offset + 2 + 12 <= bytes.count {
                let length = Int(UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1]))
                let start = offset + 2
                if length >= 12,
                   start + length <= bytes.count,
                   (bytes[start] & 0xC0) == 0x80 {
                    framedOffsets.append("u16@\(offset):len=\(length)")
                }
            }
            if offset + 4 + 12 <= bytes.count {
                let length = Int(UInt32(bytes[offset]) << 24
                    | UInt32(bytes[offset + 1]) << 16
                    | UInt32(bytes[offset + 2]) << 8
                    | UInt32(bytes[offset + 3]))
                let start = offset + 4
                if length >= 12,
                   length <= 4096,
                   start + length <= bytes.count,
                   (bytes[start] & 0xC0) == 0x80 {
                    framedOffsets.append("u32@\(offset):len=\(length)")
                }
            }
            if framedOffsets.count == 4 { break }
        }

        var parts = ["plaintext scan: \(data.count) bytes"]
        parts.append("rtpOffsets=\(rtpOffsets.isEmpty ? "none" : rtpOffsets.joined(separator: ";"))")
        parts.append("framed=\(framedOffsets.isEmpty ? "none" : framedOffsets.joined(separator: ";"))")
        return parts.joined(separator: " ")
    }

    private nonisolated func describeAppleMediaShortControlPayload(_ data: Data) -> String? {
        guard data.count == 8 else { return nil }
        let bytes = [UInt8](data)
        let messageType = bytes[0]
        guard messageType == 0x14 else { return nil }

        let field1 = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        let field2 = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        let field3 = UInt16(bytes[6]) << 8 | UInt16(bytes[7])
        return "Apple media short control: type=0x14 field1=\(field1) field2=\(field2) field3=\(field3)"
    }

    private func describeAppleAVCMediaControlPlaintext(_ data: Data) -> String? {
        guard data.count >= 36 else { return nil }

        let plistMagic = Data("bplist00".utf8)
        let plistOffsets = ranges(of: plistMagic, in: data).map(\.lowerBound)
        guard !plistOffsets.isEmpty else { return nil }

        let firstPlistOffset = plistOffsets[0]
        let messageType = readUInt16BE(data, at: firstPlistOffset - 18)
        let streamCount = readUInt16BE(data, at: firstPlistOffset - 16)
        let prefixLength = readUInt16BE(data, at: 0)

        var parts = [
            "AVC media control: \(data.count) bytes",
            "prefixLength=\(prefixLength.map(String.init) ?? "n/a")",
            "messageType=\(messageType.map(String.init) ?? "n/a")",
            "streams=\(streamCount.map(String.init) ?? "n/a")",
            "plistOffsets=\(plistOffsets.map(String.init).joined(separator: ","))",
        ]

        var parsedEnd = data.startIndex
        for (index, offset) in plistOffsets.enumerated() {
            let upperBound = index + 1 < plistOffsets.count ? plistOffsets[index + 1] : data.endIndex
            guard let range = validPropertyListRange(in: data, from: offset, upperBound: upperBound) else {
                parts.append("plist\(index)=invalid")
                continue
            }
            parsedEnd = max(parsedEnd, range.upperBound)
            parts.append("plist\(index)=\(describeAVCAnswerPlist(Data(data[range])))")
        }

        if parsedEnd < data.endIndex {
            parts.append("trailerBytes=\(data.distance(from: parsedEnd, to: data.endIndex))")
        }

        return parts.joined(separator: " ")
    }

    private func isAppleAVCMediaAnswerPayload(_ data: Data) -> Bool {
        guard data.count >= 36 else { return false }
        let plistMagic = Data("bplist00".utf8)
        guard let firstPlistOffset = ranges(of: plistMagic, in: data).first?.lowerBound,
              let messageType = readUInt16BE(data, at: firstPlistOffset - 18) else {
            return false
        }
        return messageType == 2
    }

    private nonisolated func appleAVCMediaAnswerStreamLengths(_ payload: Data) -> [Int]? {
        guard let message = findAppleAVCMediaMessage(in: payload),
              message.messageType == 2,
              let audio = readUInt16BE(message.body, at: 8),
              let video = readUInt16BE(message.body, at: 10),
              let video2 = readUInt16BE(message.body, at: 12) else {
            return nil
        }
        return [Int(audio), Int(video), Int(video2)]
    }

    private nonisolated func validPropertyListRange(
        in data: Data,
        from offset: Data.Index,
        upperBound: Data.Index
    ) -> Range<Data.Index>? {
        guard offset < upperBound else { return nil }
        if (try? PropertyListSerialization.propertyList(
            from: Data(data[offset..<upperBound]),
            options: [],
            format: nil
        )) != nil {
            return offset..<upperBound
        }

        var end = upperBound
        while data.distance(from: offset, to: end) >= 8 {
            if (try? PropertyListSerialization.propertyList(
                from: Data(data[offset..<end]),
                options: [],
                format: nil
            )) != nil {
                return offset..<end
            }
            end = data.index(before: end)
        }
        return nil
    }

    private nonisolated func describeAVCAnswerPlist(_ data: Data) -> String {
        guard let plist = try? PropertyListSerialization.propertyList(
            from: data,
            options: [],
            format: nil
        ) as? [String: Any] else {
            return "invalidPlist(\(data.count) bytes)"
        }

        let mediaBlobLength = (plist["avcMediaStreamNegotiatorMediaBlob"] as? Data)?.count
        let endpointLength = (plist["avcMediaStreamOptionRemoteEndpointInfo"] as? Data)?.count
        let mode = plist["avcMediaStreamNegotiatorMode"] as? Int
        var fields: [String] = ["plistBytes=\(data.count)"]
        if let mediaBlobLength { fields.append("mediaBlob=\(mediaBlobLength)") }
        if let endpointLength { fields.append("endpoint=\(endpointLength)") }
        if let mode { fields.append("mode=\(mode)") }
        return fields.joined(separator: ",")
    }

    private nonisolated func ranges(of needle: Data, in haystack: Data) -> [Range<Data.Index>] {
        guard !needle.isEmpty, haystack.count >= needle.count else { return [] }
        var ranges: [Range<Data.Index>] = []
        var searchStart = haystack.startIndex
        while searchStart < haystack.endIndex,
              let range = haystack[searchStart..<haystack.endIndex].range(of: needle) {
            ranges.append(range)
            searchStart = range.lowerBound + 1
        }
        return ranges
    }

    private nonisolated func readUInt16BE(_ data: Data, at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 1 < data.count else { return nil }
        let index = data.startIndex + offset
        return UInt16(data[index]) << 8 | UInt16(data[index + 1])
    }

    private func confirmedAppleMediaRTPPackets(from packets: [Data]) -> [Data] {
        var confirmedPackets: [Data] = []

        for packet in packets {
            guard let header = parseAppleMediaRTPHeader(packet) else { continue }

            if var stream = confirmedAppleMediaRTPStream {
                guard header.ssrc == stream.ssrc,
                      header.payloadType == stream.payloadType,
                      isPlausibleNextRTPSequence(header.sequenceNumber, after: stream.lastSequenceNumber) else {
                    continue
                }

                stream.lastSequenceNumber = header.sequenceNumber
                confirmedAppleMediaRTPStream = stream
                confirmedPackets.append(packet)
                continue
            }

            if var pending = pendingAppleMediaRTPStream,
               header.ssrc == pending.ssrc,
               header.payloadType == pending.payloadType,
               isPlausibleNextRTPSequence(header.sequenceNumber, after: pending.lastSequenceNumber) {
                pending.lastSequenceNumber = header.sequenceNumber
                pending.packets.append(packet)

                if pending.packets.count >= 2 {
                    confirmedAppleMediaRTPStream = ConfirmedAppleMediaRTPStream(
                        payloadType: pending.payloadType,
                        ssrc: pending.ssrc,
                        lastSequenceNumber: pending.lastSequenceNumber
                    )
                    confirmedPackets.append(contentsOf: pending.packets)
                    pendingAppleMediaRTPStream = nil
                } else {
                    pendingAppleMediaRTPStream = pending
                }
            } else {
                pendingAppleMediaRTPStream = PendingAppleMediaRTPStream(
                    payloadType: header.payloadType,
                    ssrc: header.ssrc,
                    lastSequenceNumber: header.sequenceNumber,
                    packets: [packet]
                )
            }
        }

        return confirmedPackets
    }

    private func isPlausibleNextRTPSequence(_ sequence: UInt16, after previous: UInt16) -> Bool {
        let distance = sequence &- previous
        return distance > 0 && distance < 256
    }

    private func extractAppleMediaRTPPackets(from data: Data) -> [Data] {
        if looksLikeRTPPacket(data) {
            return [data]
        }

        for offset in 0...min(16, data.count) {
            let start = data.startIndex + offset
            if let packets = parseLengthPrefixedAppleMediaPackets(data[start..<data.endIndex], lengthByteCount: 2),
               !packets.isEmpty {
                return packets
            }
            if let packets = parseLengthPrefixedAppleMediaPackets(data[start..<data.endIndex], lengthByteCount: 4),
               !packets.isEmpty {
                return packets
            }
        }

        return []
    }

    private func parseLengthPrefixedAppleMediaPackets(
        _ slice: Data.SubSequence,
        lengthByteCount: Int
    ) -> [Data]? {
        guard lengthByteCount == 2 || lengthByteCount == 4 else { return nil }

        var packets: [Data] = []
        var offset = slice.startIndex

        while offset < slice.endIndex {
            guard offset + lengthByteCount <= slice.endIndex else { return nil }

            let length: Int
            if lengthByteCount == 2 {
                length = Int(UInt16(slice[offset]) << 8 | UInt16(slice[offset + 1]))
            } else {
                length = Int(UInt32(slice[offset]) << 24
                    | UInt32(slice[offset + 1]) << 16
                    | UInt32(slice[offset + 2]) << 8
                    | UInt32(slice[offset + 3]))
            }

            guard length >= 12, length <= 16_384 else { return nil }
            let packetStart = offset + lengthByteCount
            let packetEnd = packetStart + length
            guard packetEnd <= slice.endIndex else { return nil }

            let packet = Data(slice[packetStart..<packetEnd])
            guard looksLikeRTPPacket(packet) else { return nil }
            packets.append(packet)
            offset = packetEnd
        }

        return offset == slice.endIndex ? packets : nil
    }

    private func looksLikeRTPPacket(_ data: Data) -> Bool {
        parseAppleMediaRTPHeader(data) != nil
    }

    private func parseAppleMediaRTPHeader(_ data: Data) -> AppleMediaRTPHeader? {
        guard data.count >= 12 else { return nil }
        let base = data.startIndex
        // This RTP/SRTP profile uses the minimal RTP header
        // (`0x80`) and payload type in the dynamic/video range. A loose
        // version-bit check has too many false positives in encrypted media.
        guard data[base] == 0x80 || data[base] == 0x90 else { return nil }

        let csrcCount = Int(data[base] & 0x0F)
        let hasExtension = (data[base] >> 4) & 0x01 == 1
        let payloadType = data[base + 1] & 0x7F
        guard payloadType >= 96 else { return nil }

        var payloadOffset = 12 + csrcCount * 4
        guard data.count >= payloadOffset else { return nil }

        if hasExtension {
            guard data.count >= payloadOffset + 4 else { return nil }
            let extensionLength = Int(UInt16(data[base + payloadOffset + 2]) << 8
                | UInt16(data[base + payloadOffset + 3]))
            payloadOffset += 4 + extensionLength * 4
            guard data.count >= payloadOffset else { return nil }
        }

        guard data.count > payloadOffset else { return nil }

        let sequenceNumber = UInt16(data[base + 2]) << 8
            | UInt16(data[base + 3])
        let timestamp = UInt32(data[base + 4]) << 24
            | UInt32(data[base + 5]) << 16
            | UInt32(data[base + 6]) << 8
            | UInt32(data[base + 7])
        let ssrc = UInt32(data[base + 8]) << 24
            | UInt32(data[base + 9]) << 16
            | UInt32(data[base + 10]) << 8
            | UInt32(data[base + 11])

        return AppleMediaRTPHeader(
            payloadType: payloadType,
            sequenceNumber: sequenceNumber,
            timestamp: timestamp,
            ssrc: ssrc,
            marker: (data[base + 1] & 0x80) != 0
        )
    }

    private func emitAppleMediaControlDiagnostic(
        encryptedLength: Int,
        encryptedPrefix: Data,
        plaintextPrefix: Data?,
        decryptError: String?
    ) {
        guard emittedAppleMediaControlDiagnostics < 8 else { return }
        emittedAppleMediaControlDiagnostics += 1
        continuation?.yield(.appleMediaControlRecord(
            encryptedLength: encryptedLength,
            encryptedPrefix: encryptedPrefix,
            plaintextPrefix: plaintextPrefix,
            decryptError: decryptError
        ))
    }

    /// Execute an action without throwing, swallowing any errors.
    /// Used in contexts where we cannot propagate errors (e.g., disconnect, bell).
    private func executeActionNoThrow(_ action: ConnectionAction) async {
        do {
            try await executeAction(action)
        } catch {
            log.error("Action execution failed (non-throwing context): \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private func emitState() {
        continuation?.yield(.stateChanged(stateMachine.state))
    }

    private func configuredAppleMediaUDPPort() -> UInt16? {
        guard let value = runtimeEnvironment["ROOTSHELL_VNC_MEDIA_LOCAL_UDP_PORT"],
               let port = UInt16(value) else {
            return nil
        }
        return port
    }

    private func appleMediaConfigurationUDPPort() -> UInt16 {
        configuredAppleMediaUDPPort() ?? 5900
    }

    private func configureAppleMediaUDP(for offer: AppleMediaStreamOffer) async throws {
        if let overridePort = configuredAppleMediaUDPPort() {
            await openAppleMediaUDPOrReportUnavailable(bindings: [
                AppleMediaUDPBinding(localPort: overridePort, remotePort: overridePort)
            ])
            return
        }

        let remotePorts = isAppleMediaComCryptionTransition(offer.rawPayload)
            ? []
            : uniqueNonZeroPorts(
                offer.videoStream1UDPPort,
                offer.audioStreamUDPPort,
                offer.videoStream2UDPPort
            )
        let bindings = (remotePorts.isEmpty ? [5900] : remotePorts).map { remotePort in
            AppleMediaUDPBinding(
                localPort: remotePort,
                remotePort: remotePort
            )
        }
        if remotePorts.isEmpty {
            log.debug("Binding Apple media UDP on default port 5900")
        } else {
            log.debug("Binding Apple media UDP on offered ports \(remotePorts)")
        }
        await openAppleMediaUDPOrReportUnavailable(bindings: bindings)
    }

    private nonisolated func uniqueNonZeroPorts(_ values: UInt16?...) -> [UInt16] {
        var ports: [UInt16] = []
        for value in values {
            guard let port = value, port != 0, !ports.contains(port) else { continue }
            ports.append(port)
        }
        return ports
    }

    private func appleMediaStreamConfiguration(localPort: UInt16) -> Data {
        var data = ClientMessage.appleMediaStreamConfiguration.serialize()
        guard let offsetValue = runtimeEnvironment["ROOTSHELL_VNC_MEDIA_CONFIG_PORT_OFFSET"],
              let offset = Int(offsetValue),
              offset >= 0,
              offset + 1 < data.count else {
            return data
        }

        data[offset] = UInt8((localPort >> 8) & 0xFF)
        data[offset + 1] = UInt8(localPort & 0xFF)
        log.debug("Patched Apple media configuration UDP port \(localPort) at byte offset \(offset)")
        return data
    }

    private func sendAppleMediaStreamSetupIfNeeded() async throws {
        guard !sentAppleMediaStreamConfiguration else { return }

        // VNC Authentication enters Pro Mode through encoding 1010 itself.
        // After the ClientInit/session-selection exchange,
        // the native viewer advertises its encodings and requests a frame; the
        // server then supplies AVC media message 1 in an encoding-1010
        // rectangle. The legacy 66-byte viewer-info message and 16-byte media
        // request belong to the keyed Apple authentication handshake. Sending
        // them here makes a password-only server reject the session before it
        // can emit message 1.
        if stateMachine.selectedSecurityType == .vncAuthentication {
            sentAppleMediaStreamConfiguration = true
            log.debug("Awaiting password-only Apple AVC media message 1")
            return
        }

        let mediaUDPPort = appleMediaConfigurationUDPPort()
        try await sendControlChannel(appleMediaStreamConfiguration(localPort: mediaUDPPort))
        try await sendControlChannel(ClientMessage.appleMediaStreamRequest.serialize())
        sentAppleMediaStreamConfiguration = true
        log.debug("Sent Apple media stream configuration and request udpPort=\(mediaUDPPort)")
    }

    /// Ask the server to restart the Apple media stream. Every stream offer
    /// bootstraps a fresh generation with parameter sets and an IRAP, so this
    /// is the recovery of last resort when the initial bootstrap was damaged
    /// on a server that never re-sends an IDR for FIR.
    public func restartAppleMediaStream() async {
        guard !terminalDisconnectHandled, sentAppleMediaStreamConfiguration else { return }
        do {
            // Must go through the payload dispatcher, not the raw channel.
            // Once the media stream is accepted the control channel carries
            // length-framed ComCryption records, so writing a bare client
            // message into it desynchronizes the stream: the server does not
            // see a restart request, and may drop the session outright.
            // `sendClientPayload` picks plaintext or encrypted from
            // `acceptedAppleMediaStream`, which is exactly the distinction
            // that matters here, and matches how the equivalent
            // renegotiation request is sent.
            try await sendClientPayload(ClientMessage.appleMediaStreamRequest.serialize())
            log.warning("Re-requested Apple media stream (bootstrap recovery)")
        } catch {
            log.error("Could not re-request Apple media stream: \(error.localizedDescription)")
        }
    }

    /// Record 0x456 asks for the configuration too. A resume writes its own once
    /// the media sockets are open.
    private func sendAppleMediaServerConfigurationIfRequested() async throws {
        guard appleMediaPause == .off else { return }
        try await sendAppleMediaServerConfigurationIfNeeded()
    }

    private func sendAppleMediaServerConfigurationIfNeeded() async throws {
        guard !appleMediaInUse, !sentAppleMediaServerConfiguration else { return }

        let configuration = try appleMediaServerConfigurationMessage()
        if rateControlEnabled, appleMediaRateController == nil {
            appleMediaRateController = makeAppleMediaRateController()
        }
        rebuildAppleMediaSRTPContexts()
        // Before the write: the answer can arrive, and even start the next
        // generation, while this call is still suspended.
        sentAppleMediaServerConfiguration = true
        appleMediaRequests.append(.stream)
        do {
            try await sendAppleMediaControlPayload(configuration)
        } catch {
            sentAppleMediaServerConfiguration = false
            appleMediaRequests.removeLast(.stream)
            throw error
        }
        log.debug("Sent Apple media server configuration message length=\(configuration.count)")
    }

    private func appleMediaServerConfigurationMessage() throws -> Data {
        // Apple's compound media configuration requires a mode-8 receiver in
        // its first slot. This is a wire-protocol requirement, independent of
        // whether the client renders the received audio. Playback policy
        // belongs to VNCSession and must not change this offer: omitting or
        // disabling the slot causes the server to reject the whole compound
        // configuration, including UDP HEVC video.
        let generatedAudioOffer = try appleAVCMediaStreamOffer(mode: 8)
        let screenMode = effectiveAppleMediaBandwidthProfile.screenNegotiatorMode
        let generatedVideoOffer = try appleAVCMediaStreamOffer(
            mode: screenMode,
            displayIndex: 0)
        let generatedVideo2Offer = appleMediaDisplayCount > 1
            ? try appleAVCMediaStreamOffer(mode: screenMode, displayIndex: 1)
            : nil
        let audioOffer = generatedAudioOffer.data
        let videoOffer = generatedVideoOffer.data
        let video2Offer = generatedVideo2Offer?.data

        // The FIR sender field uses the receiver's negotiated local RTP SSRC.
        // Using an unrelated random SSRC produces a valid
        // SRTCP packet that the server does not associate with this receiver.
        appleMediaAudioLocalSSRC = generatedAudioOffer.ssrc
        appleMediaVideoLocalSSRCs = [generatedVideoOffer.ssrc]
        if let generatedVideo2Offer {
            appleMediaVideoLocalSSRCs.append(generatedVideo2Offer.ssrc)
        }
        appleMediaLocalSSRC = generatedVideoOffer.ssrc
        log.debug(
            "Using negotiated screen receiver SSRCs "
                + appleMediaVideoLocalSSRCs.map { "0x\(String($0, radix: 16))" }
                    .joined(separator: ", ")
                + " for RTCP")
        let audioSendKey = try randomBytes(count: 46)
        let audioReceiveKey = try randomBytes(count: 46)
        let videoSendKey = try randomBytes(count: 46)
        let videoReceiveKey = try randomBytes(count: 46)
        let video2SendKey: Data? = video2Offer == nil ? nil : try randomBytes(count: 46)
        let video2ReceiveKey: Data? = video2Offer == nil ? nil : try randomBytes(count: 46)
        appleMediaSRTPKeys = AppleMediaSRTPKeys(
            audioViewerToServer: audioSendKey,
            audioServerToViewer: audioReceiveKey,
            videoViewerToServer: videoSendKey,
            videoServerToViewer: videoReceiveKey,
            video2ViewerToServer: video2SendKey,
            video2ServerToViewer: video2ReceiveKey
        )
        dumpAppleMediaSRTPKeysIfRequested(
            [audioSendKey, audioReceiveKey, videoSendKey, videoReceiveKey,
             video2SendKey ?? Data(), video2ReceiveKey ?? Data()])

        let fixedHeaderLength = 0xdc
        let video2Length = (video2Offer?.count ?? 0)
        let video2KeyLength = video2Offer == nil ? 0 : 92
        let totalLength = fixedHeaderLength + audioOffer.count + videoOffer.count + video2KeyLength + video2Length
        guard totalLength <= Int(UInt16.max) else {
            throw VNCProtocolError.protocolViolation("Apple media server configuration too large: \(totalLength)")
        }
        guard audioOffer.count <= Int(UInt16.max),
              videoOffer.count <= Int(UInt16.max),
              video2Length <= Int(UInt16.max) else {
            throw VNCProtocolError.protocolViolation("Apple media offer too large")
        }

        var message = Data(count: totalLength)
        message[0] = 0x1c
        writeUInt16BE(UInt16(totalLength - 4), into: &message, at: 2)
        writeUInt16BE(3, into: &message, at: 4)
        let receiverFlags = appleMediaReceiverFlags(
            displayCount: appleMediaDisplayCount,
            supports60FPS: requestedFrameRate >= 60,
            sendsCursor: serverRendersCursor)
        writeUInt32BE(receiverFlags, into: &message, at: 6)
        writeUInt16BE(UInt16(audioOffer.count), into: &message, at: 10)
        writeUInt16BE(UInt16(videoOffer.count), into: &message, at: 12)
        writeUInt16BE(UInt16(video2Length), into: &message, at: 14)

        let uuidBytes = UUID().bytes
        message.replaceSubrange(0x14..<0x24, with: uuidBytes)
        message.replaceSubrange(0x24..<0x52, with: audioSendKey)
        message.replaceSubrange(0x52..<0x80, with: audioReceiveKey)

        var offset = 0x80
        message.replaceSubrange(offset..<offset + audioOffer.count, with: audioOffer)
        offset += audioOffer.count
        message.replaceSubrange(offset..<offset + 46, with: videoSendKey)
        offset += 46
        message.replaceSubrange(offset..<offset + 46, with: videoReceiveKey)
        offset += 46
        message.replaceSubrange(offset..<offset + videoOffer.count, with: videoOffer)
        offset += videoOffer.count
        if let video2Offer, let video2SendKey, let video2ReceiveKey {
            message.replaceSubrange(offset..<offset + 46, with: video2SendKey)
            offset += 46
            message.replaceSubrange(offset..<offset + 46, with: video2ReceiveKey)
            offset += 46
            message.replaceSubrange(offset..<offset + video2Offer.count, with: video2Offer)
        }
        log.debug(
            "Apple media receiver flags=0x\(String(receiverFlags, radix: 16)) "
                + "client=RemoteDesktopScreenSharing displays=\(appleMediaDisplayCount) "
                + "targetFPS=\(requestedFrameRate)")
        return message
    }

    private struct GeneratedAppleMediaOffer {
        let data: Data
        let ssrc: UInt32
    }

    private func appleAVCMediaStreamOffer(
        mode: Int,
        displayIndex: Int? = nil
    ) throws -> GeneratedAppleMediaOffer {
        // Mode 8 is Apple's system-audio profile and mode 7 is its screen-video
        // profile. Full Quality is not another media mode; it leaves AVC and
        // requests lossless RFB encodings.
        var negotiatorMode = mode
        if mode != 8, let override = runtimeEnvironment["ROOTSHELL_VNC_AVC_MODE"]
            .flatMap(Int.init) {
            negotiatorMode = override
        }

        let random = try randomBytes(count: 4)
        var ssrc = random.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        if ssrc == 0 { ssrc = 1 }
        let displayInfo = displayIndex.flatMap { index in
            appleMediaDisplayInfos.indices.contains(index)
                ? appleMediaDisplayInfos[index]
                : nil
        }
        let profileWidth = displayInfo.map { UInt16(clamping: $0.width) }
            ?? fbWidth
        let profileHeight = displayInfo.map { UInt16(clamping: $0.height) }
            ?? fbHeight
        // Answer what the server's message 1 said about this stream, not the
        // viewer's latest choice: a later display change can still be queued.
        let advertisesHDR = appleMediaHDRStreams.indices.contains(displayIndex ?? 0)
            ? appleMediaHDRStreams[displayIndex ?? 0]
            : appleMediaHDRStreams.first ?? false
        let profile = AppleMediaNegotiationProfile(
            framebufferWidth: profileWidth,
            framebufferHeight: profileHeight,
            supportsHDR: advertisesHDR,
            tilesPerFrame: UInt64(selectedAppleMediaTilesPerFrame(
                pixelWidth: Int(profileWidth),
                pixelHeight: Int(profileHeight)))
        )
        log.debug(
            "Generated Apple media \(mode == 8 ? "audio" : "screen") offer "
                + "ssrc=\(ssrc) aspect=\(profile.aspectRatio.landscapeWidth)/"
                + "\(profile.aspectRatio.landscapeHeight) "
                + "display=\(displayIndex.map { String($0 + 1) } ?? "audio") "
                + "hdr=\(advertisesHDR) tiles=\(profile.tilesPerFrame)"
        )
        let data = try profile.makeOffer(
            kind: mode == 8 ? .audio : .screen,
            mode: negotiatorMode,
            ssrc: ssrc,
            ntpTimestamp: AppleMediaNegotiationProfile.ntpTimestamp()
        )
        return GeneratedAppleMediaOffer(data: data, ssrc: ssrc)
    }

    private func selectedAppleMediaTilesPerFrame(
        pixelWidth: Int,
        pixelHeight: Int
    ) -> Int {
        // A Mac encodes one picture in mode 5 whatever the offer asks for.
        if effectiveAppleMediaBandwidthProfile == .constrained {
            return 1
        }
        if let override = appleMediaTilesPerFrameOverride,
           (1...4).contains(override) {
            return Int(override)
        }
        // wayshare encodes exactly four strips and drops a one-tile offer.
        if SecurityType.offersAppleSRPWithoutMacTypes(stateMachine.offeredSecurityTypes) {
            return 4
        }
        if pixelWidth > 0, pixelHeight > 0,
           pixelWidth <= Int.max / pixelHeight {
            let selectedDisplayLumaSamples = pixelWidth * pixelHeight
            return Int(AppleMediaVideoMode.negotiatedTilesPerFrame(
                totalLumaSamples: max(
                    selectedDisplayLumaSamples,
                    appleMediaActiveCaptureLumaSamples)))
        }
        return 4
    }

    private func randomBytes(count: Int) throws -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, count, buffer.baseAddress!)
        }
        guard status == errSecSuccess else {
            throw VNCProtocolError.ioError("SecRandomCopyBytes failed: \(status)")
        }
        return data
    }

    private func writeUInt16BE(_ value: UInt16, into data: inout Data, at offset: Int) {
        data[offset] = UInt8((value >> 8) & 0xff)
        data[offset + 1] = UInt8(value & 0xff)
    }

    private func writeUInt32BE(_ value: UInt32, into data: inout Data, at offset: Int) {
        data[offset] = UInt8((value >> 24) & 0xff)
        data[offset + 1] = UInt8((value >> 16) & 0xff)
        data[offset + 2] = UInt8((value >> 8) & 0xff)
        data[offset + 3] = UInt8(value & 0xff)
    }

    /// Server-offered media ports override, e.g. `ROOTSHELL_VNC_MEDIA_PORTS=5900,5901`.
    private nonisolated func configuredAppleMediaPortOverride() -> [UInt16]? {
        guard let value = runtimeEnvironment["ROOTSHELL_VNC_MEDIA_PORTS"] else {
            return nil
        }
        let ports = value.split(separator: ",").compactMap { UInt16($0.trimmingCharacters(in: .whitespaces)) }
        return ports.isEmpty ? nil : ports
    }

    /// Detect the server's AVC media message (`0x3f2` pseudo-rectangle) inside a
    /// decrypted ComCryption payload. Message type 1 carries the server's per-
    /// stream UDP ports; when present we (re)open the media UDP sockets to those
    /// ports. Type 3 is an error. Returns true if either was consumed.
    private func handleAppleAVCServerMediaMessageIfPresent(_ payload: Data) async throws -> Bool {
        guard let message = findAppleAVCMediaMessage(in: payload) else { return false }
        guard message.messageType == 1 || message.messageType == 3 else { return false }
        if virtualDisplayReleaseRequested {
            finishVirtualDisplayRelease(confirmed: true)
            return true
        }
        try refuseUnrequestedAppleMedia()

        // A Mac with an active High Performance viewer replies with this
        // short, portless encoding-1010 record before the ordinary offers.
        // Match the observed reply exactly: an unfamiliar port layout or a
        // display reconfiguration alone is not evidence of contention.
        if requestAppleMediaStream, appleMediaGenerationTracker.generation == 0,
           message.body == Data([0, 3, 0, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1]) {
            if !appleMediaInUse {
                appleMediaInUse = true
                continuation?.yield(.appleMediaInUse)
            }
            return true
        }
        guard !appleMediaInUse else { return true }

        // Until a resume has its answer, only the resume may start a stream.
        let isPaused = appleMediaPause == .stopped || appleMediaPause == .resuming
        if message.messageType == 3 {
            if try await finishAppleMediaRequest(withError: message.body) { return true }
            log.warning("Apple media error: \(hexDump(message.body.prefix(16)))")
            // Nobody asked: the server lost its stream (wayshare does this).
            // Begin a generation that gets no video. Its watchdog reconnects,
            // with a fresh rate estimate and the tile count that fits.
        } else if isPaused, !appleMediaServerPorts(from: message.body).isEmpty {
            log.info("Holding a media offer until the stream resumes")
            heldAppleMediaMessageOne = message.body
        }
        if !isPaused { try await answerAppleMediaMessageOne(message.body) }
        return true
    }

    /// Returns false if no request of ours was open.
    private func finishAppleMediaRequest(withError body: Data) async throws -> Bool {
        switch appleMediaRequests.finishWithError() {
        case .stop:
            log.info("The Mac stopped the media stream")
            if appleMediaPause == .stopped { stopAppleMediaFeedback() }
        case .stream:
            log.warning("The Mac refused a media configuration: \(hexDump(body.prefix(16)))")
            // A newer configuration keeps the negotiation open.
            guard !appleMediaRequests.pending.contains(.stream) else { return true }
            _ = appleMediaGenerationTracker.finishMessageTwo()
            try await finishAppleMediaResumeRequest()
        case nil:
            return false
        }
        return true
    }

    private func answerAppleMediaMessageOne(_ body: Data) async throws {
        // No 1103 offer preceded this: password-only Macs and servers that
        // skip the 1103 exchange (wayshare) enter High Performance here.
        let entersThroughMessageOne = !acceptedAppleMediaStream

        guard let transition = appleMediaGenerationTracker.beginMessageOne() else {
            log.warning("Ignoring duplicate AVC media message 1 while its answer is pending")
            return
        }
        beginAppleMediaGeneration(transition)

        // Without the earlier encrypted RFBMediaStreamOffer/Answer exchange,
        // encoding-1010 message 1 is the point at which the native viewer
        // enters High Performance mode.
        // Keep the ordinary RFB stream in that mode while the AVC messages and
        // UDP media negotiation continue in plaintext.
        if !acceptedAppleMediaStream {
            acceptedAppleMediaStream = true
            appleMediaEnteredThroughMessageOne = true
            emittedAppleMediaControlDiagnostics = 0
            appleMediaServerPacketID = 0
            appleMediaClientPacketID = 0
        }

        // Each message 1 says whether its video is HDR. A body without the
        // known layout falls back to what the viewer asked for.
        appleMediaHDRStreams = appleMediaServerHDRStreams(from: body)
            ?? [virtualDisplayHDR]

        let ports = configuredAppleMediaPortOverride() ?? appleMediaServerPorts(from: body)
        guard !ports.isEmpty else {
            log.debug("Server AVC media type-1 had no usable UDP ports (body=\(body.count) bytes)")
            return
        }
        lastAppleMediaMessageOne = body

        let bindings = ports.map { AppleMediaUDPBinding(localPort: $0, remotePort: $0) }
        log.debug("Server AVC media type-1 offered UDP ports \(ports); opening symmetric sockets"
            + " body=\(hexDump(body.prefix(64)))")
        await openAppleMediaUDPOrReportUnavailable(bindings: bindings)

        if entersThroughMessageOne {
            // Keyed Apple authentication publishes an earlier encoding-1103
            // RFBMediaStreamOffer, which is what creates VNCSession's decoder
            // and installs its direct RTP sink. This path enters the same media
            // protocol at encoding 1010 message 1 and never sees 1103. Publish
            // the equivalent semantic event here; without it transport
            // successfully receives/decrypts RTP while the UI remains at
            // "Waiting for first screen update" forever.
            let audioPort = ports.first
            let videoPort = ports.count > 1 ? ports[1] : ports.first
            let offer = AppleMediaStreamOffer(
                streamID: 0,
                codecType: 0x6876_6331, // 'hvc1'
                width: UInt32(fbWidth),
                height: UInt32(fbHeight),
                frameRate: UInt32(clamping: requestedFrameRate),
                rawPayload: body,
                messageVersion: 1,
                messageType: 1,
                audioStreamUDPPort: audioPort,
                videoStream1UDPPort: videoPort,
                videoStreamDisplayCount: appleMediaDisplayCount)
            publishAppleMediaStreamOffer(offer)
            log.info("Published password-only Apple media offer for decoder startup")
        }

        // A type-1 AVC media message is the request for a fresh client media
        // configuration. The client must create its offers and keys, then
        // enqueue that configuration before message 2 arrives. Waiting
        // for the separate 0x456 control record happened to work at startup,
        // where it follows type 1 almost immediately, but a display resize
        // does not send 0x456 first: the server retransmits type 1 while it is
        // waiting for this response. Keep the 0x456 call site as an idempotent
        // compatibility path; this call owns the actual negotiation response.
        try await sendAppleMediaServerConfigurationIfNeeded()
    }

    // MARK: - Stopping the media stream

    /// Use the caller's order even if tasks reach the actor out of order.
    /// Direct transport callers can use the order in which calls arrive.
    private func beginMediaPauseRequest(_ sequence: UInt64?) -> UInt64? {
        let request = sequence ?? (latestMediaPauseRequest + 1)
        guard request > latestMediaPauseRequest else { return nil }
        latestMediaPauseRequest = request
        return request
    }

    /// Stop the Mac's video and sound while nothing shows them. The connection
    /// and input stay. The protocol has no message for this: a configuration
    /// makes the Mac end the running stream first, and one without video gives
    /// it nothing to start. The Mac answers it with an error.
    ///
    /// `generation` is the one that shows a picture, counted from 1 on this
    /// connection. Check ``appleMediaPause`` afterwards: a stream that is just
    /// starting, or a server that is not a Mac, is left alone.
    package func stopAppleMedia(generation: UInt64, sequence: UInt64? = nil) async throws {
        guard let request = beginMediaPauseRequest(sequence),
              canStopAppleMedia(generation: generation) else { return }
        pendingAppleMediaStop = request
        defer {
            if pendingAppleMediaStop == request { pendingAppleMediaStop = nil }
        }
        var isStop = false
        do {
            try await sendAppleMediaControlPayload { [self] in
                // Earlier writes went first: a new offer may have arrived, or
                // another call has stopped the stream.
                guard pendingAppleMediaStop == request,
                      canStopAppleMedia(generation: generation) else { throw CancellationError() }
                let message = try appleMediaStopMessage()
                pendingAppleMediaStop = nil
                isStop = true
                appleMediaPause = .stopped
                appleMediaRequests.append(.stop)
                return message
            }
        } catch where isStop {
            throw await endConnection(afterFailedMediaRequest: error)
        }
        log.info("Asked the Mac to stop the media stream")
    }

    /// Start the stream again, without waiting for the answer to the stop.
    @discardableResult
    package func resumeAppleMedia(sequence: UInt64? = nil) async throws -> Bool {
        guard beginMediaPauseRequest(sequence) != nil else { return false }
        if pendingAppleMediaStop != nil {
            pendingAppleMediaStop = nil
            return true
        }
        // The configuration may already be on the wire while the reply or
        // first picture is pending. Do not start another generation.
        switch appleMediaPause {
        case .off: return false
        case .resuming, .awaitingPicture: return true
        case .stopped: break
        }
        appleMediaPause = .resuming
        do {
            try await requestResumedAppleMedia()
            return true
        } catch {
            throw await endConnection(afterFailedMediaRequest: error)
        }
    }

    /// A part of the message may have gone out, so nobody can tell what the
    /// Mac does now. A new connection starts with a picture.
    private func endConnection(afterFailedMediaRequest error: Error) async -> VNCProtocolError {
        let failure = (error as? VNCProtocolError) ?? .ioError(error.localizedDescription)
        await terminateUnexpectedConnection(failure, origin: "media-pause")
        return failure
    }

    private func requestResumedAppleMedia() async throws {
        // The Mac's display may have fallen asleep, and then the new stream
        // has sound but no video. SetEncodings wakes it.
        try await sendAppleMediaControlPayload(
            ClientMessage.setEncodings(appleMediaPostAcceptEncodings()).serialize())
        // The stop before it may have failed and ended the connection.
        guard !terminalDisconnectHandled else { throw VNCProtocolError.connectionClosed }
        // A NAT may have dropped the flow while the app was suspended.
        for channel in udpChannels {
            try? await channel.send(Self.appleMediaUDPKeepaliveDatagram)
        }
        guard let messageOne = heldAppleMediaMessageOne ?? lastAppleMediaMessageOne else { return }
        heldAppleMediaMessageOne = nil
        try await answerAppleMediaMessageOne(messageOne)
    }

    package enum AppleMediaResumeResult: Sendable {
        case resumed
        case awaitingAnswer
        case obsolete
    }

    /// UDP can overtake the control reply. Only a picture of the current
    /// generation with an outstanding answer should keep its watchdog alive.
    package func noteAppleMediaDecoded(generation: UInt64) async -> AppleMediaResumeResult {
        guard generation == appleMediaGenerationTracker.generation,
              appleMediaPause == .resuming || appleMediaPause == .awaitingPicture,
              !disconnectRequested, !terminalDisconnectHandled else { return .obsolete }
        guard appleMediaPause == .awaitingPicture,
              !appleMediaGenerationTracker.isAwaitingAnswer else { return .awaitingAnswer }
        appleMediaPause = .off
        await applyQueuedVirtualDisplayAfterMediaReady()
        return .resumed
    }

    /// Only a Mac is known to stop, and only Macs offer security type 33.
    private func canStopAppleMedia(generation: UInt64) -> Bool {
        requestAppleMediaStream && acceptedAppleMediaStream && !appleMediaInUse
            && !disconnectRequested && !isDisconnecting && !terminalDisconnectHandled
            && stateMachine.offeredSecurityTypes.contains(.macAuthentication)
            && requestedDisplayCount == 1 && isAppleRemoteDisplayResizeSettled
            && appleMediaPause == .off && !appleMediaIgnoredStop && lastAppleMediaMessageOne != nil
            && appleMediaRequests.pending.isEmpty
            && !appleMediaGenerationTracker.isAwaitingAnswer
            && appleMediaGenerationTracker.generation == generation
    }

    /// The Mac answered the resumed stream. A message 1 that came meanwhile
    /// describes a newer one.
    private func finishAppleMediaResumeRequest() async throws {
        guard appleMediaPause == .resuming else { return }
        appleMediaPause = .awaitingPicture
        guard let messageOne = heldAppleMediaMessageOne else { return }
        heldAppleMediaMessageOne = nil
        try await answerAppleMediaMessageOne(messageOne)
    }

    /// A media configuration with the audio offer the Mac insists on and no
    /// video offer. Its keys are never used, and those of the running stream
    /// stay as they are.
    private func appleMediaStopMessage() throws -> Data {
        let audioOffer = try appleAVCMediaStreamOffer(mode: 8).data
        var message = Data(count: 0x80)
        message[0] = 0x1c
        writeUInt16BE(UInt16(0x80 + audioOffer.count + 92 - 4), into: &message, at: 2)
        writeUInt16BE(3, into: &message, at: 4)
        writeUInt32BE(
            appleMediaReceiverFlags(
                displayCount: appleMediaDisplayCount,
                supports60FPS: requestedFrameRate >= 60,
                sendsCursor: serverRendersCursor),
            into: &message, at: 6)
        writeUInt16BE(UInt16(audioOffer.count), into: &message, at: 10)
        message.replaceSubrange(0x14..<0x24, with: UUID().bytes)
        message.replaceSubrange(0x24..<0x80, with: try randomBytes(count: 92))
        message.append(audioOffer)
        // The video keys keep their place without an offer.
        message.append(try randomBytes(count: 92))
        return message
    }

    /// The periodic reports about a stream that has ended. Both loops start
    /// again with the first packet of the next one.
    private func stopAppleMediaFeedback() {
        appleRCTLFeedbackTask?.cancel()
        appleRCTLFeedbackTask = nil
        appleMediaAudioRTCPTask?.cancel()
        appleMediaAudioRTCPTask = nil
    }

    /// Begin one message-1/answer media cycle. All fields reset here are
    /// scoped to the encoded media generation; the TCP/RFB connection, input
    /// path, UDP sockets, and installed RTP sink remain intact.
    private func beginAppleMediaGeneration(
        _ transition: AppleMediaNegotiationGenerationTracker.Transition
    ) {
        negotiatedMediaTilesPerFrame = activeAppleMediaTilesPerFrame
        appleMediaPacketHandoff.discardBufferedPackets()
        sentAppleMediaServerConfiguration = false
        sentAppleMediaPostAnswerViewerInfo = false
        sentAppleMediaInitialSetDisplay = false
        sentAppleMediaAutoFrameUpdate = false

        appleMediaRTPReorderFlushTask?.cancel()
        appleMediaRTPReorderFlushTask = nil
        appleMediaRTPReorderScheduledDeadlineNanos = nil
        appleMediaRTPReorderBuffer.reset()
        appleMediaLastVideoIngestNanos = 0
        appleMediaLastVideoReleaseNanos = 0
        pendingAppleMediaRTPStream = nil
        confirmedAppleMediaRTPStream = nil

        // Message 2 installs fresh keys. Clear the old contexts now so an
        // early new-generation IRAP is buffered instead of being rejected by
        // authentication against the previous generation's keys.
        appleMediaSRTPKeys = nil
        appleMediaSRTPContexts.removeAll(keepingCapacity: true)
        appleMediaSRTPContextBySSRC.removeAll(keepingCapacity: true)
        appleMediaSRTPReceiveContexts.removeAll()
        appleMediaSRTPDecryptorGeneration = appleMediaSRTPDecryptor.configure(
            contexts: [],
            expectsSRTP: true)
        appleMediaFeedbackRoutes.removeAll(keepingCapacity: true)
        appleMediaFeedbackRouteByRemoteSSRC.removeAll(keepingCapacity: true)
        appleMediaAudioFeedbackRoute = nil
        appleMediaAudioRemoteSSRC = nil
        appleMediaAudioChannel = nil
        appleMediaAudioLocalSSRC = 0
        appleMediaVideoLocalSSRCs.removeAll(keepingCapacity: true)
        appleMediaExpectsSRTP = true
        appleMediaPreKeyDatagrams.removeAll(keepingCapacity: true)
        appleMediaUnprotectFailures = 0

        appleMediaVideoSSRCChannels.removeAll(keepingCapacity: true)
        appleMediaSentBootstrapVideoReceiverReport = false
        appleMediaLTRFrameCompletionTracker.reset()
        appleMediaLTRAcknowledgementsSinceDiagnostic = 0
        appleMediaReceptionStats.removeAll(keepingCapacity: true)
        appleMediaLastFrameLossFeedback.removeAll(keepingCapacity: true)
        appleMediaMostRecentFrameLossSSRC = nil
        appleMediaSenderReports.removeAll(keepingCapacity: true)
        appleMediaLastRTPEchoTimestampQ10 = 0
        appleRCTLPreviousRTPTimestamp = nil
        appleRCTLEchoArrivalNanos = 0
        appleRCTLEchoPacketCount = 0
        appleMediaReceiveBandwidthEstimator = AppleMediaReceiveBandwidthEstimator()
        appleMediaQualityWindowStartNanos = 0
        appleMediaQualityWindowReceived = 0
        appleMediaQualityWindowLost = 0
        appleMediaConsecutiveLossyWindows = 0
        appleRCTLTotalPacketsReceived = 0
        appleRCTLAudioPacketsReceived = 0
        appleRCTLTotalBytesReceived = 0
        appleRCTLPacketsInterval = 0
        appleRCTLLostInterval = 0
        appleRCTLBurstLostInterval = 0
        appleRCTLLastDiagnosticNanos = 0
        appleMediaIngressPacketsSinceDiagnostic = 0
        appleMediaIngressProcessingNanosSinceDiagnostic = 0
        appleMediaIngressMaximumBatchSinceDiagnostic = 0
        // A display resize installs fresh media keys and SSRCs but does not
        // change the network path. Preserve the capacity learned by generation
        // one; resetting to the route prior here can immediately lose the new
        // generation's reference picture on a constrained path.
        if transition.isReconfiguration {
            appleMediaRateController?.resetMediaGenerationMeasurements()
        } else {
            appleMediaRateController = nil
        }
        appleMediaKeyframeTargets.reset()
        appleMediaLocalSSRC = 0

        if transition.isReconfiguration {
            log.info(
                "Beginning in-session Apple media generation \(transition.generation)")
            appleMediaGenerationSink?(
                transition.generation,
                negotiatedMediaTilesPerFrame)
        }
    }

    /// Locate a `0x3f2` AVC media pseudo-rectangle body inside a payload. The
    /// body starts with the message type and its version. They are equal in
    /// messages 1 and 2; an error is type 3, version 1.
    private nonisolated func findAppleAVCMediaMessage(in payload: Data) -> (messageType: UInt16, body: Data)? {
        let marker = Data([0x00, 0x00, 0x03, 0xf2])
        guard let markerRange = payload.range(of: marker) else { return nil }
        let lengthStart = markerRange.upperBound
        guard lengthStart + 2 <= payload.endIndex else { return nil }
        let bodyLength = Int(payload[lengthStart]) << 8 | Int(payload[lengthStart + 1])
        let bodyStart = lengthStart + 2
        let bodyEnd = bodyStart + bodyLength
        guard bodyLength >= 4, bodyEnd <= payload.endIndex else { return nil }
        let body = Data(payload[bodyStart..<bodyEnd])
        let messageType = UInt16(body[body.startIndex]) << 8 | UInt16(body[body.startIndex + 1])
        return (messageType, body)
    }

    /// HDR bit (0x02) of each video stream in a type-1 media message body:
    /// a port and 32-bit flags per stream, with video at 0x0e and 0x14. Nil
    /// when the body does not have that layout.
    private nonisolated func appleMediaServerHDRStreams(from body: Data) -> [Bool]? {
        func word(_ offset: Int) -> UInt16? {
            guard offset + 1 < body.count else { return nil }
            let index = body.startIndex + offset
            return UInt16(body[index]) << 8 | UInt16(body[index + 1])
        }
        guard let port = word(0x0e), port >= 1024, let flags = word(0x12) else {
            return nil
        }
        var streams = [flags & 0x02 != 0]
        if let secondPort = word(0x14), secondPort >= 1024,
           let secondFlags = word(0x18) {
            streams.append(secondFlags & 0x02 != 0)
        }
        return streams
    }

    /// Extract plausible per-stream UDP ports from a type-1 media message body.
    /// The message variants place 16-bit ports at two stride schemes
    /// (0x08/0x0e/0x14 and 0x0a/0x10/0x16); collect every nonzero
    /// candidate so we bind whichever the server actually uses.
    private nonisolated func appleMediaServerPorts(from body: Data) -> [UInt16] {
        let candidateOffsets = [0x08, 0x0a, 0x0e, 0x10, 0x14, 0x16]
        var ports: [UInt16] = []
        for offset in candidateOffsets {
            guard offset + 1 < body.count else { continue }
            let index = body.startIndex + offset
            let port = UInt16(body[index]) << 8 | UInt16(body[index + 1])
            if port >= 1024, !ports.contains(port) {
                ports.append(port)
            }
        }
        return ports
    }

    /// Media sockets only accumulate until teardown: the 1103 offer and the
    /// type-1 port message announce ports in either order, and closing a socket
    /// the server still targets leaves video sent to an unreachable port.
    private func startAppleMediaStreamUDPIfNeeded(bindings: [AppleMediaUDPBinding]) async throws {
        for binding in bindings where !appleMediaUDPBindings.contains(binding) {
            // Claim before suspending so a reentrant call cannot open it twice.
            appleMediaUDPBindings.append(binding)
            do {
                try await startAppleMediaUDPChannel(binding: binding)
            } catch {
                appleMediaUDPBindings.removeAll { $0 == binding }
                throw error
            }
        }
    }

    /// A media socket that cannot open (for example, a tunnel port still held)
    /// leaves the control channel healthy; report it instead of dropping it.
    private func openAppleMediaUDPOrReportUnavailable(
        bindings: [AppleMediaUDPBinding]
    ) async {
        do {
            try await startAppleMediaStreamUDPIfNeeded(bindings: bindings)
        } catch {
            reportAppleMediaUnavailable(
                "media socket failed: \(error.localizedDescription)")
        }
    }

    private func reportAppleMediaUnavailable(_ reason: String) {
        guard !reportedAppleMediaUnavailable else { return }
        reportedAppleMediaUnavailable = true
        log.error("High Performance media unavailable: \(reason)")
        continuation?.yield(.appleMediaUnavailable(reason: reason))
    }

    /// Whether this path likely cannot carry the current profile's floor: a
    /// cellular bearer under the full profile, or a measured rate under it.
    public var appleMediaPathBelowHighPerformanceFloor: Bool {
        let profile = effectiveAppleMediaBandwidthProfile
        if profile == .full, appleMediaNetworkProfile.radioClass != .none { return true }
        let estimate = appleMediaReceiveBandwidthEstimator.estimateBps
        return estimate > 0 && estimate < profile.minimumBitrateBps
    }

    static func appleMediaQualityWindowElapsed(startNanos: UInt64, nowNanos: UInt64) -> Bool {
        // A queued packet can predate the clock sample used to record a gap.
        nowNanos >= startNanos && nowNanos - startNanos >= 5_000_000_000
    }

    /// Unrepaired-loss windows: two consecutive 5 s windows of at least 200
    /// packets with 20% or more lost mean High Performance is unusable.
    private func noteAppleMediaQualityWindow(
        received: Int,
        lost: Int,
        nowNanos: UInt64
    ) {
        appleMediaQualityWindowReceived += received
        appleMediaQualityWindowLost += lost
        if appleMediaQualityWindowStartNanos == 0 {
            appleMediaQualityWindowStartNanos = nowNanos
            return
        }
        guard Self.appleMediaQualityWindowElapsed(
            startNanos: appleMediaQualityWindowStartNanos, nowNanos: nowNanos) else {
            return
        }
        let expected = appleMediaQualityWindowReceived + appleMediaQualityWindowLost
        let lossy = expected >= 200 && appleMediaQualityWindowLost * 5 >= expected
        appleMediaConsecutiveLossyWindows = lossy ? appleMediaConsecutiveLossyWindows + 1 : 0
        if appleMediaConsecutiveLossyWindows >= 2 {
            appleMediaConsecutiveLossyWindows = 0
            let reason = "sustained loss \(appleMediaQualityWindowLost)/\(expected) packets"
            log.error("High Performance media unavailable: \(reason)")
            continuation?.yield(.appleMediaUnavailable(reason: reason))
        }
        appleMediaQualityWindowStartNanos = nowNanos
        appleMediaQualityWindowReceived = 0
        appleMediaQualityWindowLost = 0
    }

    private func startAppleMediaUDPChannel(binding: AppleMediaUDPBinding) async throws {
        // Configure the symmetric-port media socket (address family follows
        // the selected media peer: normally TCP's exact numeric endpoint, or
        // TCP-family-constrained resolution for a Tailscale hostname):
        //   socket(family, DGRAM) + SO_REUSEADDR + SO_REUSEPORT
        //   + bind(wildcard:port) + connect(serverIP:port)
        // Symmetric RTP uses the same port both ends; SO_REUSEPORT is what lets
        // the viewer bind a UDP port the server already holds (loopback / same
        // machine). Network.framework does not reliably expose SO_REUSEPORT,
        // which is why the previous unconnected listener never received on
        // loopback.
        let channel: PosixUDPChannel
        if let datagramProvider {
            let fd = try await datagramProvider(
                appleMediaRemoteHost,
                binding.remotePort,
                binding.localPort ?? binding.remotePort)
            channel = PosixUDPChannel(
                adoptingConnectedDescriptor: fd,
                label: "\(appleMediaRemoteHost):\(binding.remotePort)")
        } else {
            channel = PosixUDPChannel(
                localPort: binding.localPort,
                remoteHost: appleMediaRemoteHost,
                remotePort: binding.remotePort,
                remoteAddressFamily: appleMediaRemoteAddressFamily,
                enableReusePort: true
            )
        }
        try await channel.start()
        // Must leave before this returns: the caller answers the offer next,
        // and server media that reaches a NAT first takes the port mapping.
        try? await channel.send(Self.appleMediaUDPKeepaliveDatagram)
        udpChannels.append(channel)
        let actualPort = await channel.localPort ?? binding.localPort ?? 0
        continuation?.yield(.appleMediaUDPStarted(localPort: actualPort))
        log.debug("Started Apple media UDP localPort=\(actualPort) remotePort=\(binding.remotePort)")

        let decryptor = appleMediaSRTPDecryptor
        let captureRawUDPDump = appleMediaUDPDatagramDumpPath != nil
        let readTask = Task { [weak self, channel, decryptor, captureRawUDPDump] in
            while !Task.isCancelled {
                do {
                    let datagrams = try await channel.receiveDatagramBatch()
                    if captureRawUDPDump {
                        await self?.handleAppleMediaUDPDatagrams(
                            datagrams,
                            from: channel)
                    } else {
                        let decryptedBatch = decryptor.decryptBatch(datagrams)
                        await self?.handleAppleMediaDecryptedBatch(
                            decryptedBatch,
                            from: channel)
                    }
                } catch is CancellationError {
                    break
                } catch {
                    self?.log.warning("UDP media receive ended: \(error.localizedDescription)")
                    break
                }
            }
        }
        udpReadTasks.append(readTask)
        startAppleMediaUDPKeepalive(on: channel)
    }

    /// An empty Receiver Report with no SRTCP trailer: the peer discards it,
    /// but a NAT or stateful firewall on the path records the flow.
    private nonisolated static let appleMediaUDPKeepaliveDatagram = Data(
        [0x80, 0xC9, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])

    /// The server addresses media to the TCP peer on the offered port and
    /// every other send here answers a received packet, so behind a NAT
    /// nothing would open the return path. Channel setup sends the first
    /// datagram; this repeats it twice a second until media arrives, then
    /// only when the channel has been silent for 15 s.
    private func startAppleMediaUDPKeepalive(on channel: PosixUDPChannel) {
        let task = Task { [channel] in
            let started = DispatchTime.now().uptimeNanoseconds
            var opening = true
            while !Task.isCancelled {
                try? await Task.sleep(for: opening ? .milliseconds(500) : .seconds(5))
                if Task.isCancelled { return }
                let age = DispatchTime.now().uptimeNanoseconds &- started
                let received = await channel.hasReceivedDatagram
                opening = age < 10_000_000_000 && !received
                let idle = await channel.nanosecondsSinceLastSend
                if opening || idle.map({ $0 >= 15_000_000_000 }) ?? true {
                    try? await channel.send(Self.appleMediaUDPKeepaliveDatagram)
                }
            }
        }
        udpKeepaliveTasks.append(task)
    }

    /// Keep a socket-drain batch on this actor until every packet has been
    /// authenticated and delivered. This preserves wire order while amortizing
    /// actor scheduling across the hundreds of RTP fragments in a Retina tile.
    private func handleAppleMediaUDPDatagrams(
        _ datagrams: [PosixUDPDatagram],
        from channel: PosixUDPChannel
    ) {
        let processingStart = DispatchTime.now().uptimeNanoseconds
        for datagram in datagrams {
            handleAppleMediaUDPDatagram(
                datagram.data,
                arrivalNanos: datagram.arrivalNanos,
                from: channel)
        }
        let processingEnd = DispatchTime.now().uptimeNanoseconds
        appleMediaIngressPacketsSinceDiagnostic += datagrams.count
        appleMediaIngressProcessingNanosSinceDiagnostic &+= processingEnd &- processingStart
        appleMediaIngressMaximumBatchSinceDiagnostic = max(
            appleMediaIngressMaximumBatchSinceDiagnostic,
            datagrams.count)
    }

    /// Process a batch whose SRTP decryption already ran off-actor on the UDP
    /// read task. Collects released RTP packets and schedules the reorder timer
    /// once per batch to minimize lock/timer churn and actor hold time.
    private func handleAppleMediaDecryptedBatch(
        _ batch: AppleMediaSRTPDecryptor.DecryptedBatch,
        from channel: PosixUDPChannel
    ) {
        let items = batch.items
        guard !items.isEmpty else { return }
        let generationMatches = batch.generation == appleMediaSRTPDecryptorGeneration
        let processingStart = DispatchTime.now().uptimeNanoseconds
        var batchClockNanos = processingStart
        var releasedBatch: [(data: Data, displayIndex: Int?)] = []
        releasedBatch.reserveCapacity(items.count)
        var needsReorderSchedule = false
        var latestArrivalNanos = processingStart
        var reauthenticatedCount = 0
        var replacedKeyRejectCount = 0
        var retiredKeyDropCount = 0

        for (index, item) in items.enumerated() {
            if index > 0 && (index & 63) == 0 {
                batchClockNanos = DispatchTime.now().uptimeNanoseconds
            }
            switch item {
            case .decrypted(let packet, let wire, let ssrc, let context, let arrivalNanos):
                let disposition: AppleMediaSRTPDecryptor.Disposition = generationMatches
                    ? .accept
                    : AppleMediaSRTPDecryptor.disposition(
                        ofPacketAuthenticatedBy: context,
                        batchGeneration: batch.generation,
                        activeGeneration: appleMediaSRTPDecryptorGeneration,
                        activeContexts: appleMediaSRTPContexts)
                switch disposition {
                case .accept:
                    if appleMediaFeedbackRouteByRemoteSSRC[ssrc] == nil {
                        bindAppleMediaFeedbackRouteIfAvailable(
                            receiveContext: context,
                            remoteSSRC: ssrc)
                    }
                    acceptAppleMediaRTPPacket(
                        packet,
                        wireByteCount: wire.count,
                        arrivalNanos: arrivalNanos,
                        processingNanos: batchClockNanos,
                        from: channel,
                        releasedBatch: &releasedBatch,
                        deferReorderSchedule: true)
                    needsReorderSchedule = true
                    latestArrivalNanos = arrivalNanos
                case .reauthenticate:
                    // The context that authenticated this packet was replaced
                    // while the batch waited for the actor. A rebuild with
                    // unchanged keys keeps its contexts, so this is a key
                    // change, but the decision belongs to the current keys:
                    // offer them the wire datagram. Packets from retired keys
                    // fail that check and never reach the replacement
                    // stream's reorder buffer.
                    if !releasedBatch.isEmpty {
                        emitAppleMediaRTPBatch(releasedBatch)
                        releasedBatch.removeAll(keepingCapacity: true)
                    }
                    let failuresBefore = appleMediaUnprotectFailures
                    handleAppleMediaUDPDatagram(
                        wire,
                        arrivalNanos: arrivalNanos,
                        from: channel)
                    if appleMediaUnprotectFailures == failuresBefore {
                        reauthenticatedCount += 1
                    } else {
                        replacedKeyRejectCount += 1
                    }
                case .drop:
                    // Authenticated by keys a renegotiation or teardown has
                    // since retired, with no replacement installed yet.
                    retiredKeyDropCount += 1
                }
            case .raw(let datagram, let arrivalNanos):
                if !releasedBatch.isEmpty {
                    emitAppleMediaRTPBatch(releasedBatch)
                    releasedBatch.removeAll(keepingCapacity: true)
                }
                handleAppleMediaUDPDatagram(
                    datagram,
                    arrivalNanos: arrivalNanos,
                    from: channel)
            }
        }

        if !releasedBatch.isEmpty {
            emitAppleMediaRTPBatch(releasedBatch)
        }
        if needsReorderSchedule {
            scheduleAppleMediaReorderFlush(nowNanos: latestArrivalNanos)
        }
        if reauthenticatedCount > 0 {
            log.info(
                "Re-authenticated \(reauthenticatedCount) media packets decrypted "
                    + "before an SRTP context rebuild")
        }
        if replacedKeyRejectCount > 0 {
            log.info(
                "Rejected \(replacedKeyRejectCount) media packets decrypted with "
                    + "SRTP keys that have since been replaced")
        }
        if retiredKeyDropCount > 0 {
            log.info(
                "Dropped \(retiredKeyDropCount) media packets authenticated by "
                    + "retired SRTP keys")
        }

        let processingEnd = DispatchTime.now().uptimeNanoseconds
        appleMediaIngressPacketsSinceDiagnostic += items.count
        appleMediaIngressProcessingNanosSinceDiagnostic &+= processingEnd &- processingStart
        appleMediaIngressMaximumBatchSinceDiagnostic = max(
            appleMediaIngressMaximumBatchSinceDiagnostic,
            items.count)
    }

    private nonisolated func isLoopbackHost(_ host: String) -> Bool {
        host == "localhost" || host == "127.0.0.1" || host == "::1"
    }

    private func stopAppleMediaUDP() async {
        appleMediaRTPReorderFlushTask?.cancel()
        appleMediaRTPReorderFlushTask = nil
        appleMediaRTPReorderScheduledDeadlineNanos = nil
        appleMediaRTPReorderBuffer.reset()
        appleMediaPacketHandoff.reset()
        appleKeyframeRequestTask?.cancel()
        appleKeyframeRequestTask = nil
        appleRTCPReportTask?.cancel()
        appleRTCPReportTask = nil
        appleMediaAudioRTCPTask?.cancel()
        appleMediaAudioRTCPTask = nil
        appleRCTLFeedbackTask?.cancel()
        appleRCTLFeedbackTask = nil
        appleRCTLPacketsInterval = 0
        appleRCTLLostInterval = 0
        appleRCTLBurstLostInterval = 0
        appleRCTLLastDiagnosticNanos = 0
        appleMediaIngressPacketsSinceDiagnostic = 0
        appleMediaIngressProcessingNanosSinceDiagnostic = 0
        appleMediaIngressMaximumBatchSinceDiagnostic = 0
        appleMediaRateController = nil
        appleMediaLastRTPEchoTimestampQ10 = 0
        appleRCTLPreviousRTPTimestamp = nil
        appleRCTLEchoArrivalNanos = 0
        appleRCTLEchoPacketCount = 0
        appleMediaReceiveBandwidthEstimator = AppleMediaReceiveBandwidthEstimator()
        appleMediaQualityWindowStartNanos = 0
        appleMediaQualityWindowReceived = 0
        appleMediaQualityWindowLost = 0
        appleMediaConsecutiveLossyWindows = 0
        appleRCTLTotalPacketsReceived = 0
        appleRCTLAudioPacketsReceived = 0
        appleRCTLTotalBytesReceived = 0
        appleMediaVideoSSRCChannels.removeAll()
        appleMediaSentBootstrapVideoReceiverReport = false
        appleMediaLTRFrameCompletionTracker.reset()
        appleMediaLTRAcknowledgementsSinceDiagnostic = 0
        appleMediaReceptionStats.removeAll()
        appleMediaSenderReports.removeAll()
        appleMediaLastFrameLossFeedback.removeAll()
        appleMediaMostRecentFrameLossSSRC = nil
        appleMediaPreKeyDatagrams.removeAll()
        appleMediaSRTPKeys = nil
        appleMediaSRTPContexts.removeAll()
        appleMediaSRTPContextBySSRC.removeAll()
        appleMediaSRTPReceiveContexts.removeAll()
        appleMediaSRTPDecryptorGeneration = appleMediaSRTPDecryptor.clear()
        appleMediaFeedbackRoutes.removeAll()
        appleMediaFeedbackRouteByRemoteSSRC.removeAll()
        appleMediaAudioFeedbackRoute = nil
        appleMediaAudioLocalSSRC = 0
        appleMediaAudioRemoteSSRC = nil
        appleMediaAudioChannel = nil
        appleMediaVideoLocalSSRCs.removeAll()
        appleMediaLocalSSRC = 0
        appleMediaKeyframeTargets.reset()
        for task in udpReadTasks {
            task.cancel()
        }
        udpReadTasks.removeAll()
        for task in udpKeepaliveTasks {
            task.cancel()
        }
        udpKeepaliveTasks.removeAll()

        for channel in udpChannels {
            await channel.close()
        }
        udpChannels.removeAll()
        appleMediaUDPBindings.removeAll()
    }

    /// Build one SRTP receive context per server-to-viewer key so every media
    /// stream (audio, video, video2) can be decrypted; contexts are matched to
    /// packets by SSRC on first use.
    private func rebuildAppleMediaSRTPContexts() {
        guard let keys = appleMediaSRTPKeys else { return }
        // This runs twice per negotiation with the same keys (before the
        // server configuration, then after the stream answer) while media may
        // already be flowing. Receive contexts for unchanged keys are kept so
        // their rollover counters, and packets the read task has already
        // decrypted with them, stay valid.
        appleMediaSRTPReceiveContexts.beginRebuild()
        defer { appleMediaSRTPReceiveContexts.finishRebuild() }
        appleMediaSRTPContexts.removeAll(keepingCapacity: true)
        appleMediaSRTPContextBySSRC.removeAll(keepingCapacity: true)
        appleMediaFeedbackRoutes.removeAll(keepingCapacity: true)
        appleMediaFeedbackRouteByRemoteSSRC.removeAll(keepingCapacity: true)

        func addVideoRoute(
            streamIndex: Int,
            serverToViewer: Data?,
            viewerToServer: Data?,
            localSSRC: UInt32?
        ) {
            guard let serverToViewer,
                  let viewerToServer,
                  let localSSRC,
                  serverToViewer.count >= 46,
                  viewerToServer.count >= 46,
                  let receiveContext = try? appleMediaSRTPReceiveContexts.context(
                    forMediaKey: serverToViewer),
                  let sendRTCPContext = try? AppleSRTCPContext(mediaKey: viewerToServer),
                  let receiveRTCPContext = try? AppleSRTCPContext(mediaKey: serverToViewer)
            else { return }
            appleMediaSRTPContexts.append(receiveContext)
            appleMediaFeedbackRoutes.append(AppleMediaFeedbackRoute(
                receiveContext: receiveContext,
                sendRTCPContext: sendRTCPContext,
                receiveRTCPContext: receiveRTCPContext,
                localSSRC: localSSRC,
                streamIndex: streamIndex))
        }

        addVideoRoute(
            streamIndex: 1,
            serverToViewer: keys.videoServerToViewer,
            viewerToServer: keys.videoViewerToServer,
            localSSRC: appleMediaVideoLocalSSRCs.first)
        addVideoRoute(
            streamIndex: 2,
            serverToViewer: keys.video2ServerToViewer,
            viewerToServer: keys.video2ViewerToServer,
            localSSRC: appleMediaVideoLocalSSRCs.count > 1
                ? appleMediaVideoLocalSSRCs[1]
                : nil)

        if keys.audioServerToViewer.count >= 46,
           keys.audioViewerToServer.count >= 46,
           appleMediaAudioLocalSSRC != 0,
           let audioContext = try? appleMediaSRTPReceiveContexts.context(
                forMediaKey: keys.audioServerToViewer),
           let sendRTCPContext = try? AppleSRTCPContext(
                mediaKey: keys.audioViewerToServer),
           let receiveRTCPContext = try? AppleSRTCPContext(
                mediaKey: keys.audioServerToViewer) {
            appleMediaSRTPContexts.append(audioContext)
            appleMediaAudioFeedbackRoute = AppleMediaFeedbackRoute(
                receiveContext: audioContext,
                sendRTCPContext: sendRTCPContext,
                receiveRTCPContext: receiveRTCPContext,
                localSSRC: appleMediaAudioLocalSSRC,
                streamIndex: 0)
        }
        if appleMediaLocalSSRC == 0 {
            appleMediaLocalSSRC = generateAppleMediaLocalSSRC()
        }
        appleMediaSRTPDecryptorGeneration = appleMediaSRTPDecryptor.configure(
            contexts: appleMediaSRTPContexts,
            expectsSRTP: appleMediaExpectsSRTP)
        log.debug(
            "Configured \(appleMediaSRTPContexts.count) Apple media SRTP receive contexts, "
                + "videoFeedbackRoutes=\(appleMediaFeedbackRoutes.count)")

        // Replay any media that raced ahead of the keys, in arrival order.
        // This is what makes startup deterministic: the burst right after the
        // key record carries every band's ONLY IRAP, and losing any prefix of
        // it left that band dead for the whole session.
        if !appleMediaPreKeyDatagrams.isEmpty, !appleMediaSRTPContexts.isEmpty {
            let buffered = appleMediaPreKeyDatagrams
            appleMediaPreKeyDatagrams.removeAll()
            log.info("Replaying \(buffered.count) media datagrams buffered before SRTP keys arrived")
            for (datagram, channel) in buffered {
                handleAppleMediaUDPDatagram(
                    datagram,
                    // Waiting for the control-plane key record is not receiver
                    // congestion. Start arrival accounting when replay begins.
                    arrivalNanos: DispatchTime.now().uptimeNanoseconds,
                    from: channel)
            }
        }
    }

    private func generateAppleMediaLocalSSRC() -> UInt32 {
        guard let bytes = try? randomBytes(count: 4) else { return 0x5253_4801 }
        let base = bytes.startIndex
        var value: UInt32 = 0
        value = (value << 8) | UInt32(bytes[base])
        value = (value << 8) | UInt32(bytes[base + 1])
        value = (value << 8) | UInt32(bytes[base + 2])
        value = (value << 8) | UInt32(bytes[base + 3])
        return value
    }

    private var appleMediaFIRSeq: UInt8 = 0

    /// No-video-displayed recovery uses reduced-size PSFB FIR, followed by a
    /// reset of expected decoding order. Do not layer PLI and legacy FIR
    /// variants into the same packet; this profile uses RFC 5104 FIR.
    private func sendAppleMediaKeyframeRequest(mediaSSRC: UInt32, on channel: PosixUDPChannel) async {
        guard let route = appleMediaFeedbackRoute(forRemoteSSRC: mediaSSRC) else { return }
        let sender = route.localSSRC
        appleMediaFIRSeq &+= 1
        let packet = appleMediaFullIntraRequestPacket(
            senderSSRC: sender,
            mediaSSRC: mediaSSRC,
            sequenceNumber: appleMediaFIRSeq)

        guard let protected = try? route.sendRTCPContext.protect(
            packet,
            senderSSRC: sender) else { return }
        dumpAppleMediaOutgoingRTCPIfRequested(plaintext: packet, protected: protected)
        try? await channel.send(protected)
        log.warning("Sent native no-video-displayed FIR media ssrc=0x\(String(mediaSSRC, radix: 16)) "
            + "feedbackStream=\(route.streamIndex) sequence=\(self.appleMediaFIRSeq)")
    }


    /// Emit a media RTP packet (post-SRTP for UDP, post-extraction for TCP),
    /// optionally dumping the exact bytes the video decoder will receive.
    /// Install a fast-path sink for decrypted video RTP. Pass `nil` to revert to
    /// buffering packets until a new sink is installed.
    public func setAppleMediaRTPSink(_ sink: (@Sendable (Data) -> Void)?) {
        let routedSink: (@Sendable (Data, Int?) -> Void)?
        if let sink {
            routedSink = { packet, _ in
                sink(packet)
            }
        } else {
            routedSink = nil
        }
        setAppleMediaRoutedRTPSink(routedSink)
    }

    /// Install a media sink that also identifies which negotiated display owns
    /// each video packet. Audio packets have no display index.
    public func setAppleMediaRoutedRTPSink(
        _ sink: (@Sendable (Data, Int?) -> Void)?
    ) {
        let drained = appleMediaPacketHandoff.installSink(sink)
        if drained.packetCount > 0 {
            log.info("Drained \(drained.packetCount) ordered startup RTP packets "
                + "(\(drained.byteCount) bytes) into the media sink")
        }
        if drained.overflowed {
            log.error("Media startup buffer overflowed; dropped \(drained.droppedPacketCount) newest packets")
            requestAppleMediaRecoveryAfterIngressOverflow()
        }
    }

    /// Install a media sink that receives bursts of routed RTP packets in one
    /// callback, minimizing cross-queue lock overhead during HEVC keyframes.
    public func setAppleMediaRoutedRTPBatchSink(
        _ sink: (@Sendable ([(data: Data, displayIndex: Int?)]) -> Void)?
    ) {
        setAppleMediaRoutedRTPBatchSink(sink, retiresOnStreamOffer: false)
    }

    /// Install a batch sink, optionally scoped to the current stream offer.
    ///
    /// An owner that rebuilds its decoder for every `.mediaStreamOffer` event
    /// and then installs a fresh sink should pass `retiresOnStreamOffer:
    /// true`. The transport then detaches the sink as it publishes the next
    /// offer, before answering it, and holds the new stream's packets in
    /// order until the replacement is installed. Otherwise the first packets
    /// of the new stream (its parameter sets and keyframe) reach the old sink
    /// while the owner is still tearing that stream down.
    public func setAppleMediaRoutedRTPBatchSink(
        _ sink: (@Sendable ([(data: Data, displayIndex: Int?)]) -> Void)?,
        retiresOnStreamOffer: Bool
    ) {
        let drained = appleMediaPacketHandoff.installBatchSink(
            sink,
            retiresOnStreamOffer: retiresOnStreamOffer)
        if drained.packetCount > 0 {
            log.info("Drained \(drained.packetCount) ordered startup RTP packets "
                + "(\(drained.byteCount) bytes) into the media batch sink")
        }
        if drained.overflowed {
            log.error("Media startup buffer overflowed; dropped \(drained.droppedPacketCount) newest packets")
            requestAppleMediaRecoveryAfterIngressOverflow()
        }
    }

    /// Preserve the live control/media session across app suspension while
    /// teaching the RTP reorderer that the next sequence can legitimately be
    /// more than half a UInt16 space ahead.
    public func noteAppleMediaInterruption() {
        appleMediaRTPReorderFlushTask?.cancel()
        appleMediaRTPReorderFlushTask = nil
        appleMediaRTPReorderScheduledDeadlineNanos = nil
        appleMediaRTPReorderBuffer.markMediaInterruption()
        log.warning("Marked Apple media RTP stream interrupted; awaiting measured resume gap")
    }

    private func emitAppleMediaRTPPacket(_ packet: Data) {
        dumpAppleMediaDecodedRTPIfRequested(packet)
        let displayIndex = appleMediaRTPSSRC(packet)
            .flatMap { appleMediaFeedbackRouteByRemoteSSRC[$0] }
            .map { max(0, $0.streamIndex - 1) }
        if appleMediaPacketHandoff.deliver(
            packet,
            displayIndex: displayIndex
        ) == .overflow {
            log.error("Media ingress overflow while waiting for decoder sink")
        }
    }

    private func emitAppleMediaRTPBatch(_ packets: [(data: Data, displayIndex: Int?)]) {
        guard !packets.isEmpty else { return }
        #if DEBUG
        if appleMediaDecodedRTPDumpPath != nil {
            for packet in packets {
                dumpAppleMediaDecodedRTPIfRequested(packet.data)
            }
        }
        #endif
        if appleMediaPacketHandoff.deliverBatch(packets) == .overflow {
            log.error("Media ingress overflow while waiting for decoder sink")
        }
    }

    private func requestAppleMediaRecoveryAfterIngressOverflow() {
        requestAppleMediaKeyframeRateLimited()
        Task { [weak self] in
            try? await self?.requestFramebufferUpdate(incremental: false)
        }
    }

    private nonisolated func dumpAppleMediaOutgoingRTCPIfRequested(plaintext: Data, protected: Data) {
        #if DEBUG
        guard let path = appleMediaOutgoingRTCPDumpPath else { return }
        let line = "RTCP plaintext=\(plaintext.map { String(format: "%02x", $0) }.joined()) "
            + "protected=\(protected.map { String(format: "%02x", $0) }.joined())\n"
        if let data = line.data(using: .utf8) {
            appendPrivateDiagnosticData(data, to: path)
        }
        #endif
    }

    private nonisolated func dumpAppleMediaDecodedRTPIfRequested(_ packet: Data) {
        #if DEBUG
        guard let path = appleMediaDecodedRTPDumpPath else { return }
        var framed = Data()
        // Optional 8-byte big-endian nanosecond timestamp prefix for bitrate-over-
        // time analysis (ROOTSHELL_VNC_DUMP_RTP_TIMED=1).
        if appleMediaDecodedRTPDumpIncludesTimestamps {
            let t = DispatchTime.now().uptimeNanoseconds
            for shift in stride(from: 56, through: 0, by: -8) {
                framed.append(UInt8((t >> UInt64(shift)) & 0xFF))
            }
        }
        framed.append(UInt8((packet.count >> 8) & 0xFF))
        framed.append(UInt8(packet.count & 0xFF))
        framed.append(packet)
        appendPrivateDiagnosticData(framed, to: path)
        #endif
    }

    private func handleAppleMediaUDPDatagram(
        _ datagram: Data,
        arrivalNanos: UInt64,
        from channel: PosixUDPChannel
    ) {
        dumpAppleMediaUDPDatagramIfRequested(datagram)

        if isAppleMediaRTCPPacket(datagram) {
            handleAppleMediaServerSenderReport(
                datagram,
                arrivalNanos: arrivalNanos)
            continuation?.yield(.udpDatagram(datagram))
            return
        }

        guard let ssrc = appleMediaRTPSSRC(datagram) else {
            continuation?.yield(.udpDatagram(datagram))
            return
        }

        // STARTUP RACE: the server begins blasting the initial media burst —
        // parameter sets plus each band's one-and-only IRAP — immediately
        // after it sends the key control record, racing our processing of that
        // record. Any RTP that lands before the SRTP contexts exist used to be
        // undecryptable and lost; when a band's IRAP was in that prefix, the
        // band stayed dead/corrupt for the ENTIRE session (this stream never
        // repeats an IRAP), intermittently by pure timing. Buffer pre-key
        // datagrams and replay them in arrival order the moment keys arrive.
        if appleMediaSRTPContexts.isEmpty, appleMediaExpectsSRTP {
            if appleMediaPreKeyDatagrams.count >= 4096 {
                appleMediaPreKeyDatagrams.removeFirst()
            }
            appleMediaPreKeyDatagrams.append((datagram, channel))
            return
        }

        // Fast path: SSRC already bound to a context.
        if let context = appleMediaSRTPContextBySSRC[ssrc],
           let packet = try? context.unprotect(datagram) {
            bindAppleMediaFeedbackRouteIfAvailable(
                receiveContext: context,
                remoteSSRC: ssrc)
            acceptAppleMediaRTPPacket(
                packet,
                wireByteCount: datagram.count,
                arrivalNanos: arrivalNanos,
                from: channel)
            return
        }

        // Otherwise find the context whose key authenticates this SSRC.
        for context in appleMediaSRTPContexts {
            if let packet = try? context.unprotect(datagram) {
                appleMediaSRTPContextBySSRC[ssrc] = context
                bindAppleMediaFeedbackRouteIfAvailable(
                    receiveContext: context,
                    remoteSSRC: ssrc)
                acceptAppleMediaRTPPacket(
                    packet,
                    wireByteCount: datagram.count,
                    arrivalNanos: arrivalNanos,
                    from: channel)
                return
            }
        }

        // SRTP is configured but no key authenticates this packet: it is
        // ciphertext (or noise) and must NEVER travel toward the decoder —
        // VNCSession's .udpDatagram path used to feed these to the demuxer,
        // where the encrypted payload parsed as garbage NAL units and
        // permanently re-corrupted the video (~2 pkts/s on a live server).
        // Only a session with no SRTP contexts (plaintext/loopback debugging)
        // still forwards raw datagrams.
        if !appleMediaSRTPContexts.isEmpty {
            appleMediaUnprotectFailures &+= 1
            if appleMediaUnprotectFailures & 0xFF == 1 { // log 1st, then every 256th
                log.warning("Dropped undecryptable media datagram ssrc=0x\(String(ssrc, radix: 16)) "
                    + "count=\(self.appleMediaUnprotectFailures)")
            }
            return
        }

        acceptAppleMediaRTPPacket(
            datagram,
            wireByteCount: datagram.count,
            arrivalNanos: arrivalNanos,
            from: channel)
    }

    private func bindAppleMediaFeedbackRouteIfAvailable(
        receiveContext: AppleSRTPContext,
        remoteSSRC: UInt32
    ) {
        guard appleMediaFeedbackRouteByRemoteSSRC[remoteSSRC] == nil,
              let route = appleMediaFeedbackRoutes.first(where: {
                  $0.receiveContext === receiveContext
              }) else { return }
        appleMediaFeedbackRouteByRemoteSSRC[remoteSSRC] = route
        log.info(
            "Bound remote video ssrc=0x\(String(remoteSSRC, radix: 16)) "
                + "to feedback stream=\(route.streamIndex) localSSRC=0x"
                + String(route.localSSRC, radix: 16))
    }

    private func appleMediaFeedbackRoute(
        forRemoteSSRC remoteSSRC: UInt32
    ) -> AppleMediaFeedbackRoute? {
        appleMediaFeedbackRouteByRemoteSSRC[remoteSSRC]
            ?? appleMediaFeedbackRoutes.first
    }

    /// Test-only deterministic loss injection
    /// (`ROOTSHELL_VNC_TEST_DROP_VIDEO_AFTER_PACKETS=N` or `N:K`): after N
    /// accepted video packets, drop the next K (default 1), upstream of all
    /// reception bookkeeping, so the full native recovery chain runs as for
    /// real loss. A single dropped packet is healed silently by RTP
    /// retransmission; a burst defeats RTX and exercises confirmed-loss
    /// feedback plus keyframe recovery.
    private lazy var testVideoPacketDropCountdown: Int = {
        guard let spec = runtimeEnvironment[
            "ROOTSHELL_VNC_TEST_DROP_VIDEO_AFTER_PACKETS"] else { return Int.min }
        // One injection per process: a recovery reconnect must not be
        // re-damaged, or the recovery loop under test could never converge.
        guard !Self.testVideoPacketDropConsumed else { return Int.min }
        Self.testVideoPacketDropConsumed = true
        let parts = spec.split(separator: ":")
        if parts.count == 2, let after = Int(parts[0]), let burst = Int(parts[1]) {
            testVideoPacketDropBurst = max(1, burst)
            return after
        }
        return Int(spec) ?? Int.min
    }()
    private var testVideoPacketDropBurst = 1
    private nonisolated(unsafe) static var testVideoPacketDropConsumed = false

    /// Accept one decrypted RTP packet. Video packets pass through the bounded
    /// per-SSRC jitter buffer; non-video media can be delivered immediately.
    private func acceptAppleMediaRTPPacket(
        _ packet: Data,
        wireByteCount: Int,
        arrivalNanos: UInt64,
        processingNanos: UInt64? = nil,
        from channel: PosixUDPChannel
    ) {
        var ignored: [(data: Data, displayIndex: Int?)] = []
        acceptAppleMediaRTPPacket(
            packet,
            wireByteCount: wireByteCount,
            arrivalNanos: arrivalNanos,
            processingNanos: processingNanos,
            from: channel,
            releasedBatch: &ignored,
            deferReorderSchedule: false)
        if !ignored.isEmpty {
            emitAppleMediaRTPBatch(ignored)
        }
    }

    private func acceptAppleMediaRTPPacket(
        _ packet: Data,
        wireByteCount: Int,
        arrivalNanos: UInt64,
        processingNanos: UInt64?,
        from channel: PosixUDPChannel,
        releasedBatch: inout [(data: Data, displayIndex: Int?)],
        deferReorderSchedule: Bool
    ) {
        guard let header = parseAppleMediaRTPHeader(packet) else { return }
        guard header.payloadType == 100 else {
            // The only non-video RTP source in this profile is remote audio.
            // Native acknowledges it with a one-source RR+empty-CNAME SDES
            // compound packet every second; without that heartbeat the sender
            // logs an RTCP timeout with a NaN last-receive timestamp.
            appleMediaAudioRemoteSSRC = header.ssrc
            appleMediaAudioChannel = channel
            if updateAppleMediaReceptionStats(
                ssrc: header.ssrc,
                sequence: header.sequenceNumber) {
                appleRCTLAudioPacketsReceived &+= 1
                appleRCTLTotalBytesReceived &+= UInt64(max(0, wireByteCount))
                startAppleMediaAudioRTCPFeedbackLoop()
            }
            releasedBatch.append((packet, nil))
            return
        }
        if testVideoPacketDropCountdown != Int.min {
            if testVideoPacketDropCountdown > 0 {
                testVideoPacketDropCountdown -= 1
            } else {
                testVideoPacketDropBurst -= 1
                if testVideoPacketDropBurst <= 0 {
                    testVideoPacketDropCountdown = Int.min
                }
                log.warning("TEST loss injection: dropping video RTP packet pre-ingress "
                    + "(remaining burst \(max(0, testVideoPacketDropBurst)))")
                return
            }
        }

        let isNew = appleMediaVideoSSRCChannels[header.ssrc] == nil
        appleMediaVideoSSRCChannels[header.ssrc] = channel
        if isNew {
            log.info("First video RTP for ssrc=0x\(String(header.ssrc, radix: 16))")
        }
        let requiredInitialSources = activeAppleMediaTilesPerFrame
            * appleMediaDisplayCount
        if !completedInitialAppleMediaNegotiation,
           appleMediaVideoSSRCChannels.count >= requiredInitialSources {
            completedInitialAppleMediaNegotiation = true
            Task { [weak self] in
                await self?.applyStagedVirtualDisplayAfterInitialVideo()
            }
        }
        if let awaitedGeneration = appleDisplayReconfigurationGeneration,
           appleMediaGenerationTracker.generation >= awaitedGeneration,
           appleMediaVideoSSRCChannels.count
                >= activeAppleMediaTilesPerFrame * appleMediaDisplayCount {
            appleDisplayReconfigurationGeneration = nil
            if let pendingRemoteDisplaySize,
               pendingRemoteDisplaySize != lastSentRemoteDisplaySize {
                Task { [weak self] in
                    await self?.applyQueuedVirtualDisplayAfterMediaReady()
                }
            } else {
                emitAppleRemoteDisplayResizeSettled()
            }
        }

        let clockNowNanos = processingNanos ?? DispatchTime.now().uptimeNanoseconds
        let ingressQueueDelayNanos = clockNowNanos >= arrivalNanos
            ? clockNowNanos - arrivalNanos
            : 0
        let nowNanos = arrivalNanos
        let unique = updateAppleMediaReceptionStats(
            ssrc: header.ssrc,
            sequence: header.sequenceNumber)
        if unique {
            appleRCTLTotalPacketsReceived &+= 1
            appleRCTLTotalBytesReceived &+= UInt64(max(0, wireByteCount))
            appleRCTLPacketsInterval += 1
            updateAppleRCTLEchoTimestamp(
                header.timestamp,
                arrivalNanos: arrivalNanos)
            appleMediaReceiveBandwidthEstimator.notePacket(
                arrivalSeconds: Double(arrivalNanos) / 1_000_000_000,
                rtpTimestamp: header.timestamp,
                sizeBytes: packet.count,
                marker: header.marker,
                startsProbe: AppleMediaReceiveBandwidthEstimator
                    .rtpPayloadFirstByte(packet)
                    .map(AppleMediaReceiveBandwidthEstimator.startsProbe) ?? false)
            noteAppleMediaQualityWindow(received: 1, lost: 0, nowNanos: arrivalNanos)
            startAppleTestFIRLoopIfRequested()
            startAppleRCTLFeedbackLoop()

            if rateControlEnabled {
                let controller = appleMediaRateController ?? {
                    let created = makeAppleMediaRateController()
                    appleMediaRateController = created
                    return created
                }()
                let now = Double(arrivalNanos) / 1_000_000_000
                controller.onVideoPacket(
                    ssrc: header.ssrc,
                    rtpTimestamp: header.timestamp,
                    bytes: wireByteCount,
                    endOfFrame: header.marker,
                    queueDelaySeconds: Double(ingressQueueDelayNanos) / 1_000_000_000,
                    now: now)
                controller.update(now: now)
            }

            // Wait until the complete compound source set is known. Apple's
            // client then emits three 58-byte RR+SDES packets for a four-tile
            // display: one for each source after the base (lowest) SSRC. Our
            // previous first-packet shortcut reported only the base tile,
            // leaving all dependent bands without their native bootstrap.
            if !appleMediaSentBootstrapVideoReceiverReport,
               appleMediaVideoSSRCChannels.count >= requiredInitialSources {
                appleMediaSentBootstrapVideoReceiverReport = true
                let sourcesByStream = Dictionary(grouping:
                    appleMediaVideoSSRCChannels.keys.compactMap { remoteSSRC in
                        appleMediaFeedbackRouteByRemoteSSRC[remoteSSRC].map {
                            ($0.streamIndex, remoteSSRC)
                        }
                    },
                    by: { $0.0 })
                let dependentSources = sourcesByStream.values.flatMap { sources in
                    sources.map(\.1).sorted().dropFirst()
                }
                Task { [weak self] in
                    await self?.sendAppleMediaBootstrapReceiverReports(
                        mediaSSRCs: dependentSources)
                }
            }
        }

        appleMediaLastVideoIngestNanos = clockNowNanos
        if appleMediaLastVideoReleaseNanos == 0 {
            // Arm the dead-man from first ingest so a from-birth stall (never
            // a single released packet) is also detected.
            appleMediaLastVideoReleaseNanos = clockNowNanos
        }
        let result = appleMediaRTPReorderBuffer.insert(
            packet: packet,
            ssrc: header.ssrc,
            sequence: header.sequenceNumber,
            nowNanos: nowNanos)
        processAppleMediaReorderResult(
            result,
            clockNowNanos: clockNowNanos,
            releasedBatch: &releasedBatch)
        if !deferReorderSchedule {
            scheduleAppleMediaReorderFlush(nowNanos: nowNanos)
        }
    }

    private func processAppleMediaReorderResult(
        _ result: AppleMediaRTPReorderBuffer.Result,
        clockNowNanos: UInt64? = nil
    ) {
        var releasedBatch: [(data: Data, displayIndex: Int?)] = []
        processAppleMediaReorderResult(
            result,
            clockNowNanos: clockNowNanos,
            releasedBatch: &releasedBatch)
        if !releasedBatch.isEmpty {
            emitAppleMediaRTPBatch(releasedBatch)
        }
    }

    private func processAppleMediaReorderResult(
        _ result: AppleMediaRTPReorderBuffer.Result,
        clockNowNanos: UInt64?,
        releasedBatch: inout [(data: Data, displayIndex: Int?)]
    ) {
        for request in result.retransmissionRequests {
            guard let channel = appleMediaVideoSSRCChannels[request.ssrc] else { continue }
            Task { [weak self] in
                await self?.sendAppleMediaNACK(
                    missingSequences: request.missingSequences,
                    mediaSSRC: request.ssrc,
                    on: channel)
            }
        }

        for gap in result.gaps {
            let nowNanos = clockNowNanos ?? DispatchTime.now().uptimeNanoseconds
            appleRCTLLostInterval += gap.missingPacketCount
            noteAppleMediaQualityWindow(
                received: 0,
                lost: gap.missingPacketCount,
                nowNanos: nowNanos)
            appleRCTLBurstLostInterval = max(
                appleRCTLBurstLostInterval,
                gap.missingPacketCount)
            if var stats = appleMediaReceptionStats.removeValue(forKey: gap.ssrc) {
                stats.confirmedLost &+= UInt32(clamping: gap.missingPacketCount)
                appleMediaReceptionStats[gap.ssrc] = stats
            }

            if rateControlEnabled {
                let controller = appleMediaRateController ?? {
                    let created = makeAppleMediaRateController()
                    appleMediaRateController = created
                    return created
                }()
                let now = Double(nowNanos) / 1_000_000_000
                controller.onConfirmedLoss(count: gap.missingPacketCount, now: now)
                controller.update(now: now)
            }

            guard let channel = appleMediaVideoSSRCChannels[gap.ssrc] else { continue }
            let feedback = AppleMediaFrameLossFeedback(
                frameRTPTimestamp: gap.frameRTPTimestamp,
                frameSequenceNumber: gap.frameSequenceNumber ?? 0,
                framePacketCount: UInt8(clamping: max(
                    gap.missingPacketCount,
                    gap.estimatedFramePacketCount)),
                lostPacketCount: UInt8(clamping: gap.missingPacketCount))
            appleMediaLastFrameLossFeedback[gap.ssrc] = feedback
            appleMediaMostRecentFrameLossSSRC = gap.ssrc
            log.warning("Confirmed video RTP loss ssrc=0x\(String(gap.ssrc, radix: 16)) "
                + "missing=\(gap.missingPacketCount) framePackets=\(feedback.framePacketCount) "
                + "frameTimestamp=\(feedback.frameRTPTimestamp) "
                + "frameSequence=\(gap.frameSequenceNumber.map(String.init) ?? "unknown")")
            Task { [weak self] in
                await self?.sendAppleMediaFrameLossFeedback(
                    feedback,
                    mediaSSRC: gap.ssrc,
                    on: channel)
            }
        }

        let packets = result.packets
        if !packets.isEmpty {
            appleMediaLastVideoReleaseNanos = clockNowNanos ?? DispatchTime.now().uptimeNanoseconds
        }
        for packet in packets {
            acknowledgeAppleMediaLTRIfNeeded(packet)
            let displayIndex = appleMediaRTPSSRC(packet)
                .flatMap { appleMediaFeedbackRouteByRemoteSSRC[$0] }
                .map { max(0, $0.streamIndex - 1) }
            releasedBatch.append((packet, displayIndex))
        }
    }

    /// Acknowledge a fully received, ordered LTR-marked tile subframe. Apple
    /// does not set RTP's marker bit for this profile; packet count and frame
    /// sequence in its public wire extension define completion instead.
    private func acknowledgeAppleMediaLTRIfNeeded(_ packet: Data) {
        guard let acknowledgement =
                appleMediaLTRFrameCompletionTracker.insert(packet),
              let channel = appleMediaVideoSSRCChannels[acknowledgement.ssrc]
        else {
            return
        }
        Task { [weak self] in
            await self?.sendAppleMediaLTRAcknowledgement(
                rtpTimestamp: acknowledgement.rtpTimestamp,
                mediaSSRC: acknowledgement.ssrc,
                on: channel)
        }
    }

    private func sendAppleMediaLTRAcknowledgement(
        rtpTimestamp: UInt32,
        mediaSSRC: UInt32,
        on channel: PosixUDPChannel
    ) async {
        guard let route = appleMediaFeedbackRoute(forRemoteSSRC: mediaSSRC)
        else { return }
        let app = appleMediaLTRAcknowledgementPacket(
            senderSSRC: route.localSSRC,
            rtpTimestamp: rtpTimestamp)
        guard let protected = try? route.sendRTCPContext.protect(
            app,
            senderSSRC: route.localSSRC) else { return }
        dumpAppleMediaOutgoingRTCPIfRequested(
            plaintext: app,
            protected: protected)
        do {
            try await channel.send(protected)
            appleMediaLTRAcknowledgementsSinceDiagnostic += 1
        } catch {
            return
        }
    }

    /// Send negotiated frame-loss feedback (PSFB AFB type 6). This identifies
    /// the damaged frame so an LTR-enabled sender can repair or refresh the
    /// shared reference chain; that recovery need not be a conventional IDR.
    private func sendAppleMediaFrameLossFeedback(
        _ feedback: AppleMediaFrameLossFeedback,
        mediaSSRC: UInt32,
        on channel: PosixUDPChannel
    ) async {
        guard let route = appleMediaFeedbackRoute(forRemoteSSRC: mediaSSRC) else { return }
        let sender = route.localSSRC
        let packet = appleMediaFrameLossPacket(
            senderSSRC: sender,
            mediaSSRC: mediaSSRC,
            feedback: feedback)

        guard let protected = try? route.sendRTCPContext.protect(
            packet,
            senderSSRC: sender) else { return }
        dumpAppleMediaOutgoingRTCPIfRequested(plaintext: packet, protected: protected)
        try? await channel.send(protected)
        log.warning("Sent media frame-loss feedback ssrc=0x\(String(mediaSSRC, radix: 16)) "
            + "frameSequence=\(feedback.frameSequenceNumber) "
            + "framePackets=\(feedback.framePacketCount) "
            + "lost=\(feedback.lostPacketCount) feedbackStream=\(route.streamIndex)")
    }

    /// Confirm that a decode gate corresponds to transport-observed packet
    /// loss before arming the no-video-displayed FIR fail-safe.
    public func hasObservedVideoLossFeedback(ssrc requestedSSRC: UInt32? = nil) -> Bool {
        if let requestedSSRC,
           appleMediaLastFrameLossFeedback[requestedSSRC] != nil {
            return appleMediaVideoSSRCChannels[requestedSSRC] != nil
        }
        guard let recent = appleMediaMostRecentFrameLossSSRC else { return false }
        return appleMediaLastFrameLossFeedback[recent] != nil
            && appleMediaVideoSSRCChannels[recent] != nil
    }

    /// Whether the receive controller considers the path quiet enough for a
    /// large recovery IDR. Sending FIR while packets are still being lost just
    /// creates another undecodable burst and prolongs the black screen.
    /// `displayGated` relaxes the quiet requirement: with every band gated the
    /// screen is frozen anyway, so recovery latency dominates the tradeoff.
    public func isReadyForVideoKeyframeRecovery(displayGated: Bool = false) -> Bool {
        guard let controller = appleMediaRateController else { return true }
        return controller.isReadyForKeyframeRecovery(
            now: Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000,
            displayGated: displayGated)
    }

    /// Proactively step the advertised receive capacity down before retrying a
    /// recovery IDR, and flush one RCTL packet so the reduced estimate is on
    /// the wire ahead of the FIR rather than up to 50 ms behind it.
    public func applyVideoRecoveryBackoff() async {
        guard rateControlEnabled, let controller = appleMediaRateController else { return }
        let now = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
        guard controller.forceRecoveryBackoff(now: now) else { return }
        log.warning(
            "Recovery backoff before FIR retry: advertising "
                + "\(controller.bandwidthEstimateBps / 1_000) kbps "
                + "(attempt \(controller.recoveryAttemptCount))")
        await sendAppleMediaRCTLFeedback()
    }

    /// The recovery gate cleared; end the controller's recovery episode so the
    /// normal floor and utilization-gated ramp resume.
    public func noteVideoRecoveryComplete() {
        appleMediaRateController?.noteRecoveryComplete()
    }

    /// Ask the server to retransmit missing RTP packets while the per-SSRC
    /// jitter buffer holds newer packets. The media profile supports NACK and
    /// retransmission; without this step a single lost fragment
    /// becomes a missing HEVC picture and corrupts its dependent pictures.
    private func sendAppleMediaNACK(
        missingSequences: [UInt16],
        mediaSSRC: UInt32,
        on channel: PosixUDPChannel
    ) async {
        guard let route = appleMediaFeedbackRoute(forRemoteSSRC: mediaSSRC) else { return }
        let entries = appleMediaGenericNACKEntries(missingSequences: missingSequences)
        guard !entries.isEmpty else { return }

        let sender = route.localSSRC
        var packet = Data()
        packet.append(0x81) // V=2, P=0, FMT=1 (Generic NACK)
        packet.append(0xcd) // PT=205 (RTPFB)
        let length = UInt16(2 + entries.count)
        packet.append(UInt8(length >> 8))
        packet.append(UInt8(length & 0xff))
        appendUInt32BE(sender, to: &packet)
        appendUInt32BE(mediaSSRC, to: &packet)
        for entry in entries {
            packet.append(UInt8(entry.packetID >> 8))
            packet.append(UInt8(entry.packetID & 0xff))
            packet.append(UInt8(entry.bitmask >> 8))
            packet.append(UInt8(entry.bitmask & 0xff))
        }

        guard let protected = try? route.sendRTCPContext.protect(
            packet,
            senderSSRC: sender) else { return }
        dumpAppleMediaOutgoingRTCPIfRequested(plaintext: packet, protected: protected)
        try? await channel.send(protected)
        log.debug("Requested RTP retransmission ssrc=0x\(String(mediaSSRC, radix: 16)) "
            + "missing=\(missingSequences.count) feedbackStream=\(route.streamIndex)")
    }

    private func scheduleAppleMediaReorderFlush(nowNanos: UInt64) {
        guard let deadline = appleMediaRTPReorderBuffer.nextDeadlineNanos else {
            appleMediaRTPReorderFlushTask?.cancel()
            appleMediaRTPReorderFlushTask = nil
            appleMediaRTPReorderScheduledDeadlineNanos = nil
            return
        }
        if let scheduled = appleMediaRTPReorderScheduledDeadlineNanos,
           scheduled <= deadline,
           appleMediaRTPReorderFlushTask != nil {
            return
        }

        appleMediaRTPReorderFlushTask?.cancel()
        appleMediaRTPReorderScheduledDeadlineNanos = deadline
        // `nowNanos` is the socket arrival time. When ingress is catching up it
        // may be far behind the monotonic clock, so an already-expired loss
        // deadline must fire immediately instead of sleeping another 300 ms.
        let clockNow = DispatchTime.now().uptimeNanoseconds
        let delay = deadline > clockNow ? deadline - clockNow : 0
        appleMediaRTPReorderFlushTask = Task { [weak self] in
            try? await Task.sleep(for: .nanoseconds(Int64(min(delay, UInt64(Int64.max)))))
            guard !Task.isCancelled else { return }
            await self?.flushAppleMediaRTPReorderBuffer()
        }
    }

    private func flushAppleMediaRTPReorderBuffer() {
        appleMediaRTPReorderFlushTask = nil
        appleMediaRTPReorderScheduledDeadlineNanos = nil
        let now = DispatchTime.now().uptimeNanoseconds
        let result = appleMediaRTPReorderBuffer.flushExpired(nowNanos: now)
        processAppleMediaReorderResult(result)
        scheduleAppleMediaReorderFlush(nowNanos: now)
    }

    /// Request a fresh IDR for the video stream, from outside the transport.
    /// Used by the decode pipeline's recovery paths when startup, a damaged
    /// reference chain, or an asynchronous decoder failure needs a fresh IRAP.
    ///
    /// Compound HEVC has one shared reference timeline per display. Apple
    /// emits its recovery IDR on the display's base (lowest) remote SSRC even
    /// when RTP was lost on a sibling band; sending FIR to the sibling leaves
    /// the shared decoder chain poisoned indefinitely. The affected SSRC only
    /// tells which display to repair. `display` is used when it is unknown.
    /// A light 150 ms floor guards against concurrent recovery triggers.
    public func requestVideoKeyframe(
        ssrc requestedSSRC: UInt32? = nil,
        display: Int = 0
    ) async {
        guard let (ssrc, channel) = appleMediaCompoundBaseVideoSource(
            affectedSSRC: requestedSSRC,
            display: display) else { return }
        if let requestedSSRC, requestedSSRC != ssrc {
            log.debug(
                "Routing compound HEVC recovery from affected ssrc=0x"
                    + "\(String(requestedSSRC, radix: 16)) to base ssrc=0x"
                    + "\(String(ssrc, radix: 16))")
        }
        guard appleMediaKeyframeTargets.claim(
            ssrc,
            nowNanos: DispatchTime.now().uptimeNanoseconds,
            intervalNanos: 150_000_000) else { return }
        await sendAppleMediaKeyframeRequest(mediaSSRC: ssrc, on: channel)
    }

    /// A static display may send no more packets after a foreground resume.
    package func requestVideoKeyframesForAllDisplays() async {
        for route in appleMediaFeedbackRoutes {
            await requestVideoKeyframe(display: route.streamIndex - 1)
        }
    }

    /// Send each display a keyframe request at most once per second so bursty
    /// loss doesn't trigger a flood of IDRs.
    private func requestAppleMediaKeyframeRateLimited() {
        for display in 0..<max(1, appleMediaFeedbackRoutes.count) {
            guard let (ssrc, channel) = appleMediaCompoundBaseVideoSource(
                affectedSSRC: nil,
                display: display),
                  appleMediaKeyframeTargets.claim(
                    ssrc,
                    nowNanos: DispatchTime.now().uptimeNanoseconds,
                    intervalNanos: 1_000_000_000) else { continue }
            Task { [weak self] in
                await self?.sendAppleMediaKeyframeRequest(mediaSSRC: ssrc, on: channel)
            }
        }
    }

    private func appleMediaCompoundBaseVideoSource(
        affectedSSRC: UInt32? = nil,
        display: Int = 0
    ) -> (UInt32, PosixUDPChannel)? {
        guard let ssrc = AppleMediaKeyframeTargets.base(
            affectedSSRC: affectedSSRC,
            display: display,
            sources: Array(appleMediaVideoSSRCChannels.keys),
            displayBySSRC: appleMediaFeedbackRouteByRemoteSSRC.mapValues {
                max(0, $0.streamIndex - 1)
            }),
              let channel = appleMediaVideoSSRCChannels[ssrc] else {
            return nil
        }
        return (ssrc, channel)
    }

    // MARK: - RTCP Receiver Reports (bitrate feedback)

    /// Update per-SSRC reception counters used to build Receiver Reports.
    @discardableResult
    private func updateAppleMediaReceptionStats(ssrc: UInt32, sequence: UInt16) -> Bool {
        // Remove before mutating so `stats.recentSequences` stays uniquely
        // referenced (avoids O(N) Set+Array CoW copy on every RTP packet).
        var stats = appleMediaReceptionStats.removeValue(forKey: ssrc)
            ?? AppleMediaReceptionStats()
        defer { appleMediaReceptionStats[ssrc] = stats }
        if !stats.recentSequences.insert(sequence) {
            return false
        }

        if !stats.initialized {
            stats.baseSeq = UInt32(sequence)
            stats.maxSeq = sequence
            stats.received = 1
            stats.initialized = true
        } else {
            let forwardDelta = sequence &- stats.maxSeq // UInt16 wraparound
            if forwardDelta < 0x8000 {
                if sequence < stats.maxSeq { stats.cycles &+= 0x1_0000 } // wrapped past 0xffff
                stats.maxSeq = sequence
            }
            stats.received &+= 1
        }
        return true
    }

    /// Parse the server's SRTCP Sender Report to capture the LSR/DLSR round-trip
    /// timestamp the server needs to estimate RTT.
    private func handleAppleMediaServerSenderReport(
        _ datagram: Data,
        arrivalNanos: UInt64
    ) {
        var decoded: Data?
        var routes = appleMediaFeedbackRoutes
        if let appleMediaAudioFeedbackRoute {
            routes.append(appleMediaAudioFeedbackRoute)
        }
        for route in routes {
            if let rtcp = try? route.receiveRTCPContext.unprotect(datagram) {
                decoded = rtcp
                break
            }
        }
        guard let rtcp = decoded,
              let timing = appleMediaSenderReportTiming(
                from: rtcp,
                arrivalNanos: arrivalNanos) else { return }
        appleMediaSenderReports[timing.remoteSSRC] = timing
        appleMediaSenderClockSink?(AppleMediaSenderClockMapping(
            remoteSSRC: timing.remoteSSRC,
            ntpTimestamp: timing.ntpTimestamp,
            rtpTimestamp: timing.rtpTimestamp))
    }

    /// Native's feedback-only screen profile does not layer periodic RFC 3550
    /// Receiver Reports on top of RCTL. The wire capture contains one 46-byte
    /// protected RCTL packet every 50 ms and no additional one-second burst;
    /// sending one RR per compound SSRC created four same-sized packets at
    /// once and periodically perturbed the sender. Keep only the opt-in FIR
    /// diagnostic timer here.
    private func startAppleTestFIRLoopIfRequested() {
        guard appleRTCPReportTask == nil else { return }
        guard runtimeEnvironment["ROOTSHELL_VNC_TEST_FIR"] == "1" else { return }
        appleRTCPReportTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                await self?.sendTestKeyframeRequest()
            }
        }
    }

    /// Diagnostic: force a keyframe request so we can verify the server honors
    /// our FIR (a fresh IDR should appear in the stream after each one).
    private func sendTestKeyframeRequest() async {
        guard let (ssrc, channel) = appleMediaCompoundBaseVideoSource() else { return }
        await sendAppleMediaKeyframeRequest(mediaSSRC: ssrc, on: channel)
    }

    /// Start the RTCP APP "RCTL" rate-control feedback loop. Native Screen
    /// Sharing sends this timer-driven feedback every 50 ms while media is
    /// active. Keep the diagnostic override for controlled wire experiments.
    private func startAppleRCTLFeedbackLoop() {
        guard appleRCTLFeedbackTask == nil, appleMediaPause != .stopped else { return }
        guard rctlEnabled else { return }
        let intervalMilliseconds = max(
            50,
            runtimeEnvironment["ROOTSHELL_VNC_RCTL_INTERVAL_MS"]
                .flatMap(Int.init) ?? 50)
        let intervalNanos = UInt64(intervalMilliseconds) * 1_000_000
        appleRCTLFeedbackTask = Task { [weak self] in
            var nextDeadline = DispatchTime.now().uptimeNanoseconds &+ intervalNanos
            while !Task.isCancelled {
                let beforeSleep = DispatchTime.now().uptimeNanoseconds
                if nextDeadline > beforeSleep {
                    try? await Task.sleep(
                        nanoseconds: nextDeadline - beforeSleep)
                }
                if Task.isCancelled { return }
                await self?.recoverWedgedAppleMediaReorderBufferIfNeeded()
                await self?.sendAppleMediaRCTLFeedback()

                // Keep the native timer's absolute 20 Hz phase instead of
                // adding actor/serialization time to every 50 ms sleep. If a
                // large RTP burst made us miss slots, skip those deadlines;
                // emitting a catch-up feedback burst would itself perturb the
                // encoder's rate controller.
                let afterSend = DispatchTime.now().uptimeNanoseconds
                repeat {
                    nextDeadline &+= intervalNanos
                } while nextDeadline <= afterSend
            }
        }
    }

    /// Timestamps for the video release dead-man below.
    private var appleMediaLastVideoIngestNanos: UInt64 = 0
    private var appleMediaLastVideoReleaseNanos: UInt64 = 0

    /// Dead-man for a wedged jitter buffer: video RTP is being ingested but
    /// nothing has been released downstream for well over the maximum gap
    /// wait. This can occur when a confirmed loss lands inside a media
    /// renegotiation window: subsequent packets remain queued and
    /// the display stayed black while audio continued. Resetting the buffer
    /// re-anchors sequence tracking; the resulting jump surfaces as a normal
    /// loss and heals through keyframe recovery.
    private func recoverWedgedAppleMediaReorderBufferIfNeeded() {
        let now = DispatchTime.now().uptimeNanoseconds
        guard appleMediaLastVideoIngestNanos != 0,
              now &- appleMediaLastVideoIngestNanos < 500_000_000,
              appleMediaLastVideoReleaseNanos != 0,
              now &- appleMediaLastVideoReleaseNanos > 1_500_000_000 else { return }
        log.error(
            "Video jitter buffer stalled (ingest live, no release for >1.5 s, "
                + "\(appleMediaRTPReorderBuffer.queuedPacketCount) queued); resetting")
        appleMediaRTPReorderFlushTask?.cancel()
        appleMediaRTPReorderFlushTask = nil
        appleMediaRTPReorderScheduledDeadlineNanos = nil
        appleMediaRTPReorderBuffer.reset()
        appleMediaLastVideoReleaseNanos = now
    }

    /// Feedback-only receive accounting: each forward-moving RTP timestamp
    /// latches the echo, its first packet's arrival, and the count before it.
    private func updateAppleRCTLEchoTimestamp(
        _ timestamp: UInt32,
        arrivalNanos: UInt64
    ) {
        if let previous = appleRCTLPreviousRTPTimestamp {
            let distance = timestamp &- previous
            guard distance != 0, distance < 0x8000_0000 else { return }
        }
        appleRCTLPreviousRTPTimestamp = timestamp
        appleMediaLastRTPEchoTimestampQ10 =
            appleMediaRCTLLowPrecisionEchoTimestamp(timestamp)
        appleRCTLEchoArrivalNanos = arrivalNanos
        // The caller has already counted this packet; the peer expects it excluded.
        appleRCTLEchoPacketCount = appleRCTLTotalPacketsReceived &- 1
    }

    /// Build and send one RTCP APP "RCTL" rate-control feedback packet:
    /// `80 CC 00 07 [SSRC] "RCTL" [20-byte payload]`, SRTCP-protected. The
    /// 20-byte payload carries our measured received bitrate (kbps), loss,
    /// one-way delay and timestamps so the server can size its encoder to us.
    private func sendAppleMediaRCTLFeedback() async {
        guard !appleMediaFeedbackRoutes.isEmpty,
              !appleMediaFeedbackRouteByRemoteSSRC.isEmpty else { return }

        let targets: [(AppleMediaFeedbackRoute, [PosixUDPChannel])]
        // Compound HEVC exposes four remote SSRCs for one display, but all
        // four map to the same feedback route. RCTL is a receiver/display
        // report, not a per-tile report. Resolve exactly one observed video
        // channel per feedback stream. Native waits for the first video RTP
        // before sending its first RCTL; sending an unresolved route to every
        // UDP channel also feeds video control data to the audio parser.
        var resolvedByStream:
            [Int: (AppleMediaFeedbackRoute, [PosixUDPChannel])] = [:]
        for (remoteSSRC, route) in appleMediaFeedbackRouteByRemoteSSRC {
            guard resolvedByStream[route.streamIndex] == nil,
                  let channel = appleMediaVideoSSRCChannels[remoteSSRC]
            else { continue }
            resolvedByStream[route.streamIndex] = (route, [channel])
        }
        targets = resolvedByStream.values.sorted {
            $0.0.streamIndex < $1.0.streamIndex
        }
        guard targets.contains(where: { !$0.1.isEmpty }) else { return }

        let now = DispatchTime.now().uptimeNanoseconds
        let intervalPackets = appleRCTLPacketsInterval
        let intervalLost = appleRCTLLostInterval
        let burst = appleRCTLBurstLostInterval
        appleRCTLPacketsInterval = 0
        appleRCTLLostInterval = 0
        appleRCTLBurstLostInterval = 0

        let nowSeconds = Double(now) / 1_000_000_000
        if let controller = appleMediaRateController {
            controller.update(now: nowSeconds)
        }

        // Native reports its packet-train estimate (zero until the first
        // probe); the peer's own controller reacts to OWRD, RTT, and loss.
        let estimatedKbps: Double = rateControlEnabled
            ? Double(appleMediaReceiveBandwidthEstimator.rctlKbps)
            : 65_535
        let bweKbps = runtimeEnvironment["ROOTSHELL_VNC_RCTL_BWE_KBPS"]
            .flatMap(Double.init) ?? estimatedKbps
        let bwe = UInt16(min(65_535, max(0, bweKbps.rounded())))

        let burstyLoss = UInt8(min(15, burst))
        let expectedPackets = max(0, intervalPackets) + max(0, intervalLost)
        let lossPercent: UInt8 = expectedPackets == 0
            ? 0
            : UInt8(min(100, Int((Double(max(0, intervalLost)) * 100
                / Double(expectedPackets)).rounded())))
        // Native latches the count at the echoed frame's first packet; the peer
        // pairs it with the echo, so counting later packets hides real loss.
        let cumulativeVideoReceivedPacketCount = UInt16(
            truncatingIfNeeded: appleRCTLEchoPacketCount)
        let owrdSeconds = appleMediaRateController?.owrdSeconds ?? 0
        let owrd = UInt16(min(65535, (owrdSeconds * 8192).rounded()))
        let ts = UInt16(truncatingIfNeeded: Int(nowSeconds * 1024))          // Q10 s
        let echo = appleMediaLastRTPEchoTimestampQ10
        // Hold time since the echoed packet arrived; the peer subtracts it
        // when deriving RTT from the echo.
        let holdNanos = appleRCTLEchoArrivalNanos != 0 && now > appleRCTLEchoArrivalNanos
            ? now - appleRCTLEchoArrivalNanos
            : 0
        let queuingDelayMilliseconds = UInt16(min(
            UInt64(UInt16.max),
            holdNanos / 1_000_000))
        // Native's feedback-only collector leaves the queue target, byte
        // count, and audio statistics zero.
        let feedback = AppleMediaRCTLFeedback(
            receiveQueueTargetMilliseconds: 0,
            echoTimestamp: echo,
            totalReceivedKBytes: 0,
            audioBurstyLoss: 0,
            cumulativeAudioReceivedPacketCount: 0,
            queuingDelayMilliseconds: queuingDelayMilliseconds,
            sendTimestampQ10: ts,
            owrdQ13: owrd,
            videoBurstyLoss: burstyLoss,
            cumulativeVideoReceivedPacketCount: cumulativeVideoReceivedPacketCount,
            bandwidthEstimateKbps: bwe)

        if intervalLost > 0 {
            log.warning(
                "RCTL congestion feedback bwe=\(bwe)kbps receivedPackets="
                    + "\(intervalPackets) lostPackets=\(intervalLost) "
                    + "loss=\(lossPercent)% burst=\(burstyLoss)")
        }

        if appleRCTLLastDiagnosticNanos == 0
            || now &- appleRCTLLastDiagnosticNanos >= 1_000_000_000 {
            appleRCTLLastDiagnosticNanos = now
            let receivedKbps = Int(
                (appleMediaRateController?.throughputBps(now: nowSeconds) ?? 0) / 1_000)
            let queuePeakMilliseconds = Int(
                (appleMediaRateController?.peakQueueDelaySeconds ?? 0) * 1_000)
            let ingressPackets = appleMediaIngressPacketsSinceDiagnostic
            let ingressProcessingMilliseconds =
                appleMediaIngressProcessingNanosSinceDiagnostic / 1_000_000
            let ingressMaximumBatch = appleMediaIngressMaximumBatchSinceDiagnostic
            let ltrAcknowledgements = appleMediaLTRAcknowledgementsSinceDiagnostic
            appleMediaIngressPacketsSinceDiagnostic = 0
            appleMediaIngressProcessingNanosSinceDiagnostic = 0
            appleMediaIngressMaximumBatchSinceDiagnostic = 0
            appleMediaLTRAcknowledgementsSinceDiagnostic = 0
            log.info(
                "RCTL bwe=\(bwe)kbps received=\(receivedKbps)kbps "
                    + "echoQ10=\(echo) queue=\(queuingDelayMilliseconds)ms "
                    + "loss=\(lossPercent)% "
                    + "burst=\(burstyLoss) "
                    + "packetCount=\(cumulativeVideoReceivedPacketCount & 0x0fff) "
                    + "ingressQueuePeak=\(queuePeakMilliseconds)ms "
                    + "ingressPackets=\(ingressPackets) ingressCPU="
                    + "\(ingressProcessingMilliseconds)ms maxBatch=\(ingressMaximumBatch) "
                    + "ltrACKs=\(ltrAcknowledgements) "
                    + "reorderQueued=\(appleMediaRTPReorderBuffer.queuedPacketCount)")
        }

        // The feedback-only profile sends an RCTL APP packet by itself;
        // ordinary Receiver Reports have their own 1 Hz loop below.
        for (route, channels) in targets {
            let app = appleMediaRCTLPacket(
                senderSSRC: route.localSSRC,
                feedback: feedback)
            guard let protected = try? route.sendRTCPContext.protect(
                app,
                senderSSRC: route.localSSRC) else { continue }
            dumpAppleMediaOutgoingRTCPIfRequested(
                plaintext: app,
                protected: protected)
            // Before RTP identifies the display socket, send each display's
            // own SRTCP packet on every candidate. Afterwards the authenticated
            // receive mapping selects one route and one channel.
            for channel in channels {
                try? await channel.send(protected)
            }
        }

    }

    /// wayshare is not a Mac: it keeps mode 7 and its four strips.
    private var effectiveAppleMediaBandwidthProfile: AppleMediaBandwidthProfile {
        SecurityType.offersAppleSRPWithoutMacTypes(stateMachine.offeredSecurityTypes)
            ? .full
            : appleMediaBandwidthProfile
    }

    private func makeAppleMediaRateController() -> AppleMediaRateController {
        let profile = effectiveAppleMediaBandwidthProfile
        return AppleMediaRateController(
            minTargetBps: profile.minimumBitrateBps,
            maxTargetBps: profile.maximumBitrateBps,
            initialTargetBps: min(
                profile.maximumBitrateBps,
                appleMediaNetworkProfile.initialCapacityBps))
    }

    private func startAppleMediaAudioRTCPFeedbackLoop() {
        guard appleMediaAudioRTCPTask == nil, appleMediaPause != .stopped else { return }
        appleMediaAudioRTCPTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled else { return }
                await self?.sendAppleMediaAudioReceiverReport()
            }
        }
    }

    /// Audio retains ordinary RTCP liveness even though screen video uses
    /// standalone RCTL. This is the native 58-byte protected UDP packet:
    /// 32-byte RR + 12-byte empty-CNAME SDES + 14-byte SRTCP trailer.
    private func sendAppleMediaAudioReceiverReport() async {
        guard let route = appleMediaAudioFeedbackRoute,
              let remoteSSRC = appleMediaAudioRemoteSSRC,
              let channel = appleMediaAudioChannel,
              let rr = buildAppleMediaReceiverReport(
                senderSSRC: route.localSSRC,
                mediaSSRC: remoteSSRC) else { return }
        let compound = appleMediaReceiverReportCompound(
            receiverReport: rr,
            senderSSRC: route.localSSRC)
        guard let protected = try? route.sendRTCPContext.protect(
            compound,
            senderSSRC: route.localSSRC) else { return }
        dumpAppleMediaOutgoingRTCPIfRequested(
            plaintext: compound,
            protected: protected)
        try? await channel.send(protected)
    }

    private func sendAppleMediaReceiverReport() async {
        for (mediaSSRC, channel) in appleMediaVideoSSRCChannels {
            guard let route = appleMediaFeedbackRoute(forRemoteSSRC: mediaSSRC),
                  let rr = buildAppleMediaReceiverReport(
                    senderSSRC: route.localSSRC,
                    mediaSSRC: mediaSSRC),
                  let protected = try? route.sendRTCPContext.protect(
                    rr,
                    senderSSRC: route.localSSRC) else { continue }
            try? await channel.send(protected)
        }
    }

    /// Match the peer-compatible compound generation bootstrap: each
    /// dependent source gets a one-source Receiver Report followed by the
    /// 12-byte empty-CNAME SDES packet. Standalone aggregate RCTL then runs at
    /// 20 Hz.
    private func sendAppleMediaBootstrapReceiverReports(
        mediaSSRCs: [UInt32]
    ) async {
        for mediaSSRC in mediaSSRCs {
            guard let route = appleMediaFeedbackRoute(forRemoteSSRC: mediaSSRC),
                  let channel = appleMediaVideoSSRCChannels[mediaSSRC],
                  let rr = buildAppleMediaReceiverReport(
                    senderSSRC: route.localSSRC,
                    mediaSSRC: mediaSSRC) else { continue }
            let compound = appleMediaReceiverReportCompound(
                receiverReport: rr,
                senderSSRC: route.localSSRC)
            guard let protected = try? route.sendRTCPContext.protect(
                compound,
                senderSSRC: route.localSSRC) else { continue }
            dumpAppleMediaOutgoingRTCPIfRequested(
                plaintext: compound,
                protected: protected)
            try? await channel.send(protected)
            log.debug(
                "Sent Apple media dependent-tile bootstrap RR+SDES ssrc=0x"
                    + "\(String(mediaSSRC, radix: 16)) feedbackStream="
                    + "\(route.streamIndex)")
        }
    }

    /// Build an RTCP Receiver Report (RFC 3550) reporting reception quality for
    /// each video source, so the server's congestion controller can size the
    /// bitrate to the link.
    private func buildAppleMediaReceiverReport(
        senderSSRC: UInt32,
        mediaSSRC: UInt32? = nil
    ) -> Data? {
        let sources = appleMediaReceptionStats.filter { ssrc, stats in
            stats.initialized && (mediaSSRC == nil || mediaSSRC == ssrc)
        }
        guard !sources.isEmpty else { return nil }

        let now = DispatchTime.now().uptimeNanoseconds

        let reportCount = min(sources.count, 31)
        let lengthWords = 1 + 6 * reportCount // total 32-bit words - 1

        var rr = Data()
        rr.append(0x80 | UInt8(reportCount)) // V=2, P=0, RC
        rr.append(201) // PT = Receiver Report
        rr.append(UInt8((lengthWords >> 8) & 0xff))
        rr.append(UInt8(lengthWords & 0xff))
        appendUInt32BE(senderSSRC, to: &rr)

        for (ssrc, original) in sources.prefix(reportCount) {
            var stats = original
            let srTiming = appleMediaReceiverReportTiming(
                for: ssrc,
                senderReports: appleMediaSenderReports,
                nowNanos: now)
            let extendedMax = stats.cycles | UInt32(stats.maxSeq)
            let expected = extendedMax &- stats.baseSeq &+ 1
            let expectedInterval = expected &- stats.expectedPrior
            let confirmedLostInterval = stats.confirmedLost &- stats.confirmedLostPrior
            var fraction: UInt8 = 0
            if expectedInterval != 0 && confirmedLostInterval > 0 {
                let ratio = (UInt64(confirmedLostInterval) << 8)
                    / UInt64(expectedInterval)
                fraction = UInt8(min(UInt64(255), ratio))
            }
            let cumulativeLost = min(stats.confirmedLost, 0xff_ffff)

            stats.expectedPrior = expected
            stats.confirmedLostPrior = stats.confirmedLost
            appleMediaReceptionStats[ssrc] = stats

            appendUInt32BE(ssrc, to: &rr)
            appendUInt32BE((UInt32(fraction) << 24) | cumulativeLost, to: &rr)
            appendUInt32BE(extendedMax, to: &rr)
            appendUInt32BE(0, to: &rr) // interarrival jitter (RTP timestamps are 0; not meaningful)
            appendUInt32BE(srTiming.lsr, to: &rr)
            appendUInt32BE(srTiming.dlsr, to: &rr)
        }
        return rr
    }

    private nonisolated func appendUInt32BE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xff))
        data.append(UInt8((value >> 16) & 0xff))
        data.append(UInt8((value >> 8) & 0xff))
        data.append(UInt8(value & 0xff))
    }

    private nonisolated func appleMediaRTPSSRC(_ datagram: Data) -> UInt32? {
        guard datagram.count >= 12 else { return nil }
        let base = datagram.startIndex
        guard (datagram[base] >> 6) == 2 else { return nil }
        return UInt32(datagram[base + 8]) << 24
            | UInt32(datagram[base + 9]) << 16
            | UInt32(datagram[base + 10]) << 8
            | UInt32(datagram[base + 11])
    }

    private nonisolated func dumpAppleMediaSRTPKeysIfRequested(_ keys: [Data]) {
        #if DEBUG
        guard let path = VNCDiagnostics.value(
            for: "ROOTSHELL_VNC_DUMP_SRTP_KEYS",
            environment: runtimeEnvironment) else { return }
        var blob = Data()
        for key in keys {
            blob.append(UInt8(key.count))
            blob.append(key)
        }
        writePrivateDiagnosticData(blob, to: path)
        #endif
    }

    private nonisolated func dumpAppleMediaUDPDatagramIfRequested(_ datagram: Data) {
        #if DEBUG
        guard let path = appleMediaUDPDatagramDumpPath else { return }
        var framed = Data()
        framed.append(UInt8((datagram.count >> 8) & 0xFF))
        framed.append(UInt8(datagram.count & 0xFF))
        framed.append(datagram)
        appendPrivateDiagnosticData(framed, to: path)
        #endif
    }

    #if DEBUG
    private nonisolated func appendPrivateDiagnosticData(_ data: Data, to path: String) {
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: path) {
            guard fileManager.createFile(
                atPath: path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]) else { return }
        }
        guard let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path)) else {
            return
        }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
        try? handle.close()
    }

    private nonisolated func writePrivateDiagnosticData(_ data: Data, to path: String) {
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: path) {
            guard fileManager.createFile(
                atPath: path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]) else { return }
        }
        guard let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path)) else {
            return
        }
        try? handle.truncate(atOffset: 0)
        try? handle.write(contentsOf: data)
        try? handle.close()
    }
    #endif

    private nonisolated func isAppleMediaRTCPPacket(_ data: Data) -> Bool {
        guard data.count >= 2 else { return false }
        let packetType = data[data.startIndex + 1]
        return packetType >= 192 && packetType <= 223
    }
}

private extension UUID {
    var bytes: [UInt8] {
        withUnsafeBytes(of: uuid) { Array($0) }
    }
}

/// Delivers session events. While ServerInit waits for the encryption
/// outcome, app-facing events wait behind it and keep their order, so the
/// app never sees the first update's events before it is connected.
private final class SessionEventGate {
    private let continuation: AsyncStream<SessionEvent>.Continuation
    private var held: [SessionEvent]?

    init(_ continuation: AsyncStream<SessionEvent>.Continuation) {
        self.continuation = continuation
    }

    func yield(_ event: SessionEvent) {
        if held != nil, Self.waits(event) {
            held?.append(event)
        } else {
            continuation.yield(event)
        }
    }

    func finish() {
        held = nil
        continuation.finish()
    }

    func hold() {
        held = []
    }

    func release(leadingWith event: SessionEvent) {
        let pending = held ?? []
        held = nil
        continuation.yield(event)
        pending.forEach { continuation.yield($0) }
    }

    /// Teardown: what waited belonged to a session the app never saw.
    func drop() {
        held = nil
    }

    /// State, failures and the disconnect always pass straight through.
    private static func waits(_ event: SessionEvent) -> Bool {
        switch event {
        case .stateChanged, .error, .disconnected, .appleUserClosedConnection: false
        default: true
        }
    }
}
