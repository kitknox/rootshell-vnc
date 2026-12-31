import SwiftUI
import CoreImage
import CoreVideo
import RFBProtocol
import RFBTransport
import RFBRendering
#if canImport(UIKit)
import UIKit
#endif

actor MediaRecoveryCoordinator {
    private var active = false

    func begin() -> Bool {
        guard !active else { return false }
        active = true
        return true
    }

    func finish() {
        active = false
    }
}

/// Union the selected leading displays and translate the result into the
/// framebuffer's normalized coordinate space. A framebuffer that has been
/// resized to the selection alone, as after a Standard SetDisplay, already
/// holds it at the origin.
func normalizedSelectedDisplayRegion(
    _ regions: [CGRect],
    displayCount: Int,
    framebufferSize: CGSize? = nil
) -> CGRect? {
    guard let first = regions.first else { return nil }
    let all = regions.dropFirst().reduce(first) { $0.union($1) }
    let count = min(max(1, displayCount), regions.count)
    let selected = regions.prefix(count).dropFirst().reduce(first) {
        $0.union($1)
    }
    if let framebufferSize,
       framebufferSize == selected.size,
       framebufferSize != all.size {
        return CGRect(origin: .zero, size: selected.size)
    }
    return selected.offsetBy(dx: -all.minX, dy: -all.minY)
}

/// Edge detector for Apple Login Window announcements. DisplayInfo2 is sent
/// repeatedly while a layout is stable, but a password prompt should only be
/// offered once per entry into the login or lock-screen state.
struct AppleLoginPromptTransitionTracker {
    private(set) var state: AppleRemoteSessionState?
    var isLoginActive: Bool { state?.requiresLogin == true }
    private var receivedPicture = false
    private var awaitingPicture = false

    mutating func update(
        state newState: AppleRemoteSessionState,
        promptEnabled: Bool,
        canSendPassword: Bool,
        waitForFirstPicture: Bool = false
    ) -> Bool {
        let enteredLogin = newState.requiresLogin && !isLoginActive
        state = newState
        guard newState.requiresLogin, promptEnabled, canSendPassword else {
            awaitingPicture = false
            return false
        }
        guard enteredLogin else { return false }
        awaitingPicture = waitForFirstPicture && !receivedPicture
        return !awaitingPicture
    }

    /// Match Client can report a lock before its virtual display accepts input.
    /// Defer the offer, never an approved password or a password retry.
    mutating func notePicture() -> Bool {
        guard !receivedPicture else { return false }
        receivedPicture = true
        defer { awaitingPicture = false }
        return awaitingPicture
    }

    mutating func reset() {
        self = Self()
    }
}

private enum AppleLoginVisionFrame: @unchecked Sendable {
    case image(CGImage)
    case pixelBuffer(CVPixelBuffer)
}

private struct AppleLoginVisionOutcome: Sendable {
    let analysis: AppleLoginTextAnalysis?
    let errorDescription: String?
    let elapsedMilliseconds: UInt64
}

/// Tracks the portions of Apple DCT type-0 base images that have not yet been
/// covered by type-1 refinement rectangles. A large base is commonly followed
/// by many horizontal bands, not one refinement message.
struct AppleDCTRefinementTracker {
    private(set) var uncoveredRegions: [CGRect] = []

    var isAwaitingRefinement: Bool { !uncoveredRegions.isEmpty }

    mutating func reset() {
        uncoveredRegions.removeAll(keepingCapacity: true)
    }

    @discardableResult
    mutating func ingest(
        _ rects: [(FramebufferRect, Data)]
    ) -> Bool {
        for (rect, payload) in rects {
            let region = CGRect(
                x: Int(rect.x), y: Int(rect.y),
                width: Int(rect.width), height: Int(rect.height))
            guard !region.isEmpty else { continue }

            if rect.encoding == .appleMultiVariantScreenshare,
               payload.count >= 5 {
                switch payload[payload.startIndex + 4] {
                case 0: markBase(region)
                case 1: markRefined(region)
                default: break
                }
                continue
            }

            switch rect.encoding {
            case .raw, .zlib, .zrle, .tight, .copyRect:
                // A portable pixel rectangle supersedes any coarse DCT pixels
                // in the same region and needs no progressive refinement.
                markRefined(region)
            case .desktopSize, .extendedDesktopSize:
                reset()
            default:
                break
            }
        }
        return isAwaitingRefinement
    }

    private mutating func markBase(_ region: CGRect) {
        // A newer base replaces any older pending pixels in its area.
        uncoveredRegions = uncoveredRegions.flatMap {
            Self.subtract(region, from: $0)
        }
        uncoveredRegions.append(region)
    }

    private mutating func markRefined(_ region: CGRect) {
        uncoveredRegions = uncoveredRegions.flatMap {
            Self.subtract(region, from: $0)
        }
    }

    private static func subtract(
        _ coverage: CGRect,
        from source: CGRect
    ) -> [CGRect] {
        let intersection = source.intersection(coverage)
        guard !intersection.isNull, !intersection.isEmpty else {
            return [source]
        }
        guard intersection != source else { return [] }

        var remainder: [CGRect] = []
        if source.minY < intersection.minY {
            remainder.append(CGRect(
                x: source.minX, y: source.minY,
                width: source.width,
                height: intersection.minY - source.minY))
        }
        if intersection.maxY < source.maxY {
            remainder.append(CGRect(
                x: source.minX, y: intersection.maxY,
                width: source.width,
                height: source.maxY - intersection.maxY))
        }
        if source.minX < intersection.minX {
            remainder.append(CGRect(
                x: source.minX, y: intersection.minY,
                width: intersection.minX - source.minX,
                height: intersection.height))
        }
        if intersection.maxX < source.maxX {
            remainder.append(CGRect(
                x: intersection.maxX, y: intersection.minY,
                width: source.maxX - intersection.maxX,
                height: intersection.height))
        }
        return remainder
    }
}

enum StandardFramebufferPresentationPolicy {
    static func carriesFramebufferPixels(
        _ rects: [(FramebufferRect, Data)]
    ) -> Bool {
        rects.contains { rect, payload in
            if rect.encoding == .appleMultiVariantScreenshare {
                guard payload.count >= 5 else { return false }
                let messageType = payload[payload.startIndex + 4]
                return messageType == 0 || messageType == 1
            }
            switch rect.encoding {
            case .raw, .zlib, .zrle, .tight, .copyRect:
                return true
            default:
                return false
            }
        }
    }
}

/// Prevents a newly allocated framebuffer from being presented after only a
/// regional DCT bootstrap update. The decoder still applies every rectangle in
/// wire order; this gate affects only the first snapshot. Once initial type-0
/// or portable-pixel coverage spans the framebuffer, normal progressive
/// presentation remains enabled for the lifetime of the connection.
struct StandardInitialFramePresentationTracker {
    private(set) var uncoveredRegions: [CGRect] = []
    private var detectedDCTBootstrap = false
    private var completedInitialFrame = false
    private var trackedSize: CGSize = .zero

    var suppressesPresentation: Bool {
        detectedDCTBootstrap && !completedInitialFrame
    }

    mutating func reset() {
        uncoveredRegions.removeAll(keepingCapacity: true)
        detectedDCTBootstrap = false
        completedInitialFrame = false
        trackedSize = .zero
    }

    /// `displayRegions` is the server's announced display layout. When the
    /// framebuffer is that layout's bounding box, only the displays need
    /// coverage: the gaps between them are never encoded, and a display such
    /// as a Sidecar iPad may arrive only after the first one is presented.
    mutating func ingest(
        _ rects: [(FramebufferRect, Data)],
        framebufferWidth: Int,
        framebufferHeight: Int,
        displayRegions: [CGRect] = []
    ) -> Bool {
        guard !completedInitialFrame else { return true }

        let resized = rects.compactMap { rect, _ -> CGSize? in
            guard (rect.encoding == .desktopSize
                    || rect.encoding == .extendedDesktopSize),
                  rect.isSuccessfulDesktopResize,
                  rect.width > 0, rect.height > 0 else { return nil }
            return CGSize(width: Int(rect.width), height: Int(rect.height))
        }.last
        let size = resized ?? CGSize(
            width: framebufferWidth,
            height: framebufferHeight)
        guard size.width > 0, size.height > 0 else {
            return !suppressesPresentation
        }

        let containsDCTBootstrap = rects.contains { rect, payload in
            guard rect.encoding == .appleMultiVariantScreenshare,
                  payload.count >= 5 else { return false }
            let type = payload[payload.startIndex + 4]
            return type == 0 || type == 1 || type == 2
        }
        if !detectedDCTBootstrap {
            guard containsDCTBootstrap else { return true }
            detectedDCTBootstrap = true
            trackedSize = size
            uncoveredRegions = [CGRect(origin: .zero, size: size)]
        } else if trackedSize != size {
            trackedSize = size
            uncoveredRegions = [CGRect(origin: .zero, size: size)]
        }

        for (rect, payload) in rects {
            let establishesPixels: Bool
            if rect.encoding == .appleMultiVariantScreenshare {
                establishesPixels = payload.count >= 5
                    && payload[payload.startIndex + 4] == 0
            } else {
                switch rect.encoding {
                case .raw, .zlib, .zrle, .tight:
                    establishesPixels = true
                default:
                    establishesPixels = false
                }
            }
            guard establishesPixels else { continue }
            let coverage = CGRect(
                x: Int(rect.x), y: Int(rect.y),
                width: Int(rect.width), height: Int(rect.height))
                .intersection(CGRect(origin: .zero, size: trackedSize))
            guard !coverage.isNull, !coverage.isEmpty else { continue }
            uncoveredRegions = uncoveredRegions.flatMap {
                Self.subtract(coverage, from: $0)
            }
        }

        if uncoveredRegions.isEmpty
            || coversAnnouncedDisplays(displayRegions) {
            completedInitialFrame = true
        }
        return completedInitialFrame
    }

    /// True when at least one announced display is fully covered and no
    /// display is only partly covered. A partly covered display is a regional
    /// bootstrap still in flight; an untouched one fills in progressively.
    private func coversAnnouncedDisplays(_ displayRegions: [CGRect]) -> Bool {
        guard let first = displayRegions.first else { return false }
        let layout = displayRegions.dropFirst().reduce(first) { $0.union($1) }
        // Only a framebuffer holding the whole layout shares its coordinates;
        // a single selected display has been resized to that display alone.
        guard layout.size == trackedSize else { return false }

        var coveredDisplay = false
        for region in displayRegions {
            let display = region.offsetBy(dx: -layout.minX, dy: -layout.minY)
            let uncoveredArea = uncoveredRegions.reduce(CGFloat(0)) {
                let overlap = $1.intersection(display)
                guard !overlap.isNull else { return $0 }
                return $0 + overlap.width * overlap.height
            }
            if uncoveredArea == 0 {
                coveredDisplay = true
            } else if uncoveredArea < display.width * display.height {
                return false
            }
        }
        return coveredDisplay
    }

    private static func subtract(
        _ coverage: CGRect,
        from source: CGRect
    ) -> [CGRect] {
        let intersection = source.intersection(coverage)
        guard !intersection.isNull, !intersection.isEmpty else {
            return [source]
        }
        guard intersection != source else { return [] }

        var remainder: [CGRect] = []
        if source.minY < intersection.minY {
            remainder.append(CGRect(
                x: source.minX, y: source.minY,
                width: source.width,
                height: intersection.minY - source.minY))
        }
        if intersection.maxY < source.maxY {
            remainder.append(CGRect(
                x: source.minX, y: intersection.maxY,
                width: source.width,
                height: source.maxY - intersection.maxY))
        }
        if source.minX < intersection.minX {
            remainder.append(CGRect(
                x: source.minX, y: intersection.minY,
                width: intersection.minX - source.minX,
                height: intersection.height))
        }
        if intersection.maxX < source.maxX {
            remainder.append(CGRect(
                x: intersection.maxX, y: intersection.minY,
                width: source.maxX - intersection.maxX,
                height: intersection.height))
        }
        return remainder
    }
}

/// Synchronizes video presentation with the remote audio playback clock.
/// RTCP Sender Reports place both RTP streams on the server's NTP clock, while
/// `AppleRemoteAudioPlayer` supplies the corresponding local playback point.
/// The result is an absolute deadline for each compressed video packet.
final class AppleMediaPlaybackSynchronizer: @unchecked Sendable {
    private let lock = NSLock()
    private var senderClocks: [UInt32: AppleMediaSenderClockMapping] = [:]
    private var audioTiming: AppleRemoteAudioPlaybackTiming?

    /// Feed compressed video shortly before its synchronized presentation
    /// point, leaving VideoToolbox and the main-thread renderer their measured
    /// decode/presentation lead.
    static let videoPipelineLeadNanos: UInt64 = 8_000_000
    /// Covers Bluetooth output latency. Audio further behind is a stall the
    /// audio player recovers from, not a lead for video to follow.
    static let maximumSynchronizedDelayNanos: UInt64 = 250_000_000
    /// Audio that last played this long ago has stopped; video stops waiting.
    private static let staleAudioTimingNanos: UInt64 = 1_000_000_000
    private static let ntpFractionScale = 4_294_967_296.0

    func reset() {
        lock.lock()
        senderClocks.removeAll(keepingCapacity: true)
        audioTiming = nil
        lock.unlock()
    }

    func noteSenderClock(_ mapping: AppleMediaSenderClockMapping) {
        lock.lock()
        senderClocks[mapping.remoteSSRC] = mapping
        lock.unlock()
    }

    func noteAudioPlayback(_ timing: AppleRemoteAudioPlaybackTiming) {
        lock.lock()
        audioTiming = timing
        lock.unlock()
    }

    /// Zero until both sender clocks and audio playback are known: video
    /// never waits for audio that is not playing yet.
    func videoDelayNanos(
        for packet: Data,
        nowNanos: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> UInt64 {
        guard let header = Self.rtpHeader(packet) else { return 0 }

        lock.lock()
        let videoClock = senderClocks[header.ssrc]
        let timing = audioTiming
        let audioClock = timing.flatMap { senderClocks[$0.ssrc] }
        lock.unlock()

        guard let videoClock, let timing, let audioClock,
              nowNanos <= timing.hostTimeNanos &+ Self.staleAudioTimingNanos else {
            return 0
        }
        let audioMediaTime = Self.mediaTimeSeconds(
            rtpTimestamp: timing.rtpTimestamp,
            clockRate: Double(AppleRemoteAudioRTPDepacketizer.sampleRate),
            senderClock: audioClock)
        let videoMediaTime = Self.mediaTimeSeconds(
            rtpTimestamp: header.timestamp,
            clockRate: 24_000,
            senderClock: videoClock)
        let mediaDeltaNanos = (videoMediaTime - audioMediaTime) * 1_000_000_000
        guard mediaDeltaNanos.isFinite,
              mediaDeltaNanos >= Double(Int64.min),
              mediaDeltaNanos <= Double(Int64.max) else {
            return 0
        }

        let target = Int64(clamping: timing.hostTimeNanos)
            + Int64(mediaDeltaNanos.rounded())
            - Int64(Self.videoPipelineLeadNanos)
        let now = Int64(clamping: nowNanos)
        guard target > now else { return 0 }
        return min(UInt64(target - now), Self.maximumSynchronizedDelayNanos)
    }

    private static func mediaTimeSeconds(
        rtpTimestamp: UInt32,
        clockRate: Double,
        senderClock: AppleMediaSenderClockMapping
    ) -> Double {
        let ntp = Double(senderClock.ntpTimestamp) / ntpFractionScale
        let delta = Int32(bitPattern: rtpTimestamp &- senderClock.rtpTimestamp)
        return ntp + Double(delta) / clockRate
    }

    private static func rtpHeader(
        _ packet: Data
    ) -> (timestamp: UInt32, ssrc: UInt32)? {
        guard packet.count >= 12 else { return nil }
        let base = packet.startIndex
        guard packet[base] >> 6 == 2 else { return nil }
        let timestamp = UInt32(packet[base + 4]) << 24
            | UInt32(packet[base + 5]) << 16
            | UInt32(packet[base + 6]) << 8
            | UInt32(packet[base + 7])
        let ssrc = UInt32(packet[base + 8]) << 24
            | UInt32(packet[base + 9]) << 16
            | UInt32(packet[base + 10]) << 8
            | UInt32(packet[base + 11])
        return (timestamp, ssrc)
    }
}

/// Coalesces the transport's per-packet callback into ordered media-queue
/// batches. A fullscreen reference picture can contain thousands of RTP
/// packets; scheduling one Dispatch block for each packet creates avoidable
/// allocator and queue pressure before the demuxer does any useful work.
final class OrderedMediaPacketCoalescer: @unchecked Sendable {
    private struct PendingPacket {
        let deadlineNanos: UInt64
        let data: Data
    }

    private let queue: DispatchQueue
    private let consume: @Sendable ([Data]) -> Void
    private let delayNanos: (@Sendable (Data) -> UInt64)?
    private let lock = NSLock()
    private var pending: [PendingPacket] = []
    /// Logical start of the live queue. Removing the first element from a
    /// Swift Array shifts every remaining packet, which is particularly
    /// expensive while holding 100–240 ms of a multi-thousand-packet stream.
    /// Advance this cursor for ordinary drains and compact only occasionally.
    private var pendingHead = 0
    private var drainScheduled = false
    private var lastDeadlineNanos: UInt64 = 0
    private var scheduleGeneration: UInt64 = 0
    /// Packet callbacks for one access unit arrive in a tight burst. Treat
    /// deadlines within 1 ms as one batch rather than scheduling thousands of
    /// individual dispatch timers per second.
    private static let deadlineToleranceNanos: UInt64 = 1_000_000

    init(
        queue: DispatchQueue,
        delayNanos: (@Sendable (Data) -> UInt64)? = nil,
        consume: @escaping @Sendable ([Data]) -> Void
    ) {
        self.queue = queue
        self.delayNanos = delayNanos
        self.consume = consume
    }

    func enqueue(_ packet: Data) {
        let delay = delayNanos?(packet) ?? 0
        let candidateDeadline: UInt64 = delay > 0
            ? (DispatchTime.now().uptimeNanoseconds &+ delay)
            : 0
        lock.lock()
        // A changing adaptive cushion must not allow a newer RTP packet to
        // overtake an older one whose longer deadline was already assigned.
        let deadline = max(candidateDeadline, lastDeadlineNanos)
        lastDeadlineNanos = deadline
        pending.append(PendingPacket(deadlineNanos: deadline, data: packet))
        let shouldSchedule = !drainScheduled
        if shouldSchedule { drainScheduled = true }
        let generation = scheduleGeneration
        let firstDeadline = pending[pendingHead].deadlineNanos
        lock.unlock()

        if shouldSchedule {
            scheduleDrain(at: firstDeadline, generation: generation)
        }
    }

    func enqueue(contentsOf packets: [Data]) {
        guard !packets.isEmpty else { return }
        if let delayNanos {
            // Resolve every delay before taking the lock, as the single-packet
            // path does. `delayNanos` parses RTP and takes the playback
            // synchronizer's lock; doing that per packet under this lock held
            // `drain` off packets that were already due for decode.
            var batchNow: UInt64 = 0
            var candidateDeadlines: [UInt64] = []
            candidateDeadlines.reserveCapacity(packets.count)
            for packet in packets {
                let delay = delayNanos(packet)
                if delay > 0 {
                    if batchNow == 0 {
                        batchNow = DispatchTime.now().uptimeNanoseconds
                    }
                    candidateDeadlines.append(batchNow &+ delay)
                } else {
                    candidateDeadlines.append(0)
                }
            }
            lock.lock()
            for (packet, candidateDeadline) in zip(packets, candidateDeadlines) {
                let deadline = max(candidateDeadline, lastDeadlineNanos)
                lastDeadlineNanos = deadline
                pending.append(PendingPacket(deadlineNanos: deadline, data: packet))
            }
            let shouldSchedule = !drainScheduled
            if shouldSchedule { drainScheduled = true }
            let generation = scheduleGeneration
            let firstDeadline = pending[pendingHead].deadlineNanos
            lock.unlock()

            if shouldSchedule {
                scheduleDrain(at: firstDeadline, generation: generation)
            }
            return
        }

        lock.lock()
        let deadline = lastDeadlineNanos
        for packet in packets {
            pending.append(PendingPacket(deadlineNanos: deadline, data: packet))
        }
        let shouldSchedule = !drainScheduled
        if shouldSchedule { drainScheduled = true }
        let generation = scheduleGeneration
        let firstDeadline = pending[pendingHead].deadlineNanos
        lock.unlock()

        if shouldSchedule {
            scheduleDrain(at: firstDeadline, generation: generation)
        }
    }

    /// Drop packets belonging to a retired media generation. Any already
    /// scheduled drain becomes a no-op; the next enqueue establishes a fresh
    /// ordered timeline.
    func discardPending() {
        lock.lock()
        pending.removeAll(keepingCapacity: true)
        pendingHead = 0
        drainScheduled = false
        lastDeadlineNanos = 0
        scheduleGeneration &+= 1
        lock.unlock()
    }

    private func scheduleDrain(at deadline: UInt64, generation: UInt64) {
        if deadline == 0 {
            queue.async { [self] in
                drain(generation: generation)
            }
            return
        }
        queue.asyncAfter(
            deadline: DispatchTime(uptimeNanoseconds: deadline)
        ) { [self] in
            drain(generation: generation)
        }
    }

    private func drain(generation: UInt64) {
        lock.lock()
        guard generation == scheduleGeneration else {
            lock.unlock()
            return
        }
        guard pendingHead < pending.count else {
            pending.removeAll(keepingCapacity: true)
            pendingHead = 0
            drainScheduled = false
            lastDeadlineNanos = 0
            lock.unlock()
            return
        }

        let batch: [Data]
        let nextDeadline: UInt64?
        if lastDeadlineNanos == 0 {
            // Fast path: all queued packets are immediate (no audio-sync delay).
            batch = pending[pendingHead..<pending.count].map(\.data)
            pending.removeAll(keepingCapacity: true)
            pendingHead = 0
            drainScheduled = false
            nextDeadline = nil
        } else {
            let cutoff = DispatchTime.now().uptimeNanoseconds
                &+ Self.deadlineToleranceNanos
            var dueEnd = pendingHead
            while dueEnd < pending.count,
                  pending[dueEnd].deadlineNanos <= cutoff {
                dueEnd += 1
            }
            guard dueEnd > pendingHead else {
                let pendingDeadline = pending[pendingHead].deadlineNanos
                lock.unlock()
                scheduleDrain(at: pendingDeadline, generation: generation)
                return
            }

            batch = pending[pendingHead..<dueEnd].map(\.data)
            pendingHead = dueEnd
            nextDeadline = pendingHead < pending.count
                ? pending[pendingHead].deadlineNanos
                : nil
            if nextDeadline == nil {
                pending.removeAll(keepingCapacity: true)
                pendingHead = 0
                drainScheduled = false
                lastDeadlineNanos = 0
            } else if pendingHead >= 4_096,
                      pendingHead * 2 >= pending.count {
                pending.removeFirst(pendingHead)
                pendingHead = 0
            }
        }
        lock.unlock()

        consume(batch)
        if let nextDeadline {
            scheduleDrain(at: nextDeadline, generation: generation)
        }
    }
}

/// Main VNC session observable object for SwiftUI integration.
///
/// `VNCSession` is the primary entry point for consumers of the rootshellVNC
/// framework. It manages the connection lifecycle, framebuffer rendering,
/// and exposes observable state for SwiftUI views.
///
/// Usage:
/// ```swift
/// let session = VNCSession()
/// try await session.connect(credentials: VNCCredentials(
///     host: "192.168.1.100",
///     password: "secret"
/// ))
///
/// // In SwiftUI:
/// RemoteDesktopView(session: session)
/// ```
@MainActor
@Observable
public final class VNCSession {

    // MARK: - Observable State

    /// Bring up pointer buttons views hold outside any gesture (the trackpad
    /// drag lock) before the session presses buttons of its own. Keyed by the
    /// holder, which registers when it engages: several views can share one
    /// session, and only the ones holding a button need releasing.
    @ObservationIgnored
    private var viewHeldPointerButtonReleasers: [ObjectIdentifier: () -> Void] = [:]

    func registerViewHeldPointerButton(
        _ holder: AnyObject,
        release: @escaping () -> Void
    ) {
        viewHeldPointerButtonReleasers[ObjectIdentifier(holder)] = release
    }

    func unregisterViewHeldPointerButton(_ holder: AnyObject) {
        viewHeldPointerButtonReleasers[ObjectIdentifier(holder)] = nil
    }

    private func releaseViewHeldPointerButtons() {
        let releasers = viewHeldPointerButtonReleasers.values
        viewHeldPointerButtonReleasers.removeAll()
        releasers.forEach { $0() }
    }

    @ObservationIgnored
    private var storedConnectionState: VNCConnectionState = .idle {
        didSet {
            // Snapshot so an observer can remove itself while handling the
            // transition without mutating the dictionary being iterated.
            let state = storedConnectionState
            for observer in Array(connectionStateObservers.values) {
                guard storedConnectionState == state else { break }
                observer(state)
            }
        }
    }

    @ObservationIgnored
    private var pendingConnectionState: VNCConnectionState?

    /// The current state of the VNC connection.
    public var connectionState: VNCConnectionState {
        get {
            access(keyPath: \.connectionState)
            return storedConnectionState
        }
        set {
            guard newValue != storedConnectionState else { return }
            // Observation calls onChange before the write. A synchronous
            // disconnect is already covered by this mutation. Commit its
            // transitions without recursively calling the same onChange.
            if pendingConnectionState != nil {
                pendingConnectionState = newValue
                storedConnectionState = newValue
                return
            }
            pendingConnectionState = newValue
            withMutation(keyPath: \.connectionState) {
                // A disconnect can end in the very state we started from.
                // Check the pending transition, not just the previous value.
                let pending = pendingConnectionState
                pendingConnectionState = nil
                if pending == newValue, storedConnectionState != newValue {
                    storedConnectionState = newValue
                }
            }
        }
    }

    /// Human-readable description of the current connection-establishment
    /// phase (dialing, negotiating security, authenticating, …). `nil` once
    /// operational or when no attempt is in flight. Drives the connecting
    /// status overlay, which needs more granularity than the collapsed
    /// `.connecting` state.
    public private(set) var connectionPhaseDescription: String?

    /// Host label for status UI while a connection attempt is in flight.
    public var connectingHostLabel: String? { activeCredentials?.host }

    /// The name of the remote desktop as reported by the server.
    public var serverName: String = ""

    /// The width of the remote framebuffer in pixels.
    public var framebufferWidth: Int = 0

    /// The height of the remote framebuffer in pixels.
    public var framebufferHeight: Int = 0

    /// Whether the Standard-mode renderer has presented at least one complete
    /// frame for this connection (or retained one across reconnect). Views
    /// observe this instead of `currentImage` so per-frame updates never
    /// invalidate SwiftUI view bodies.
    public private(set) var hasPresentedStandardPicture = false

    /// Incremented whenever a new Standard-mode frame is published so external
    /// `@Observable` observers of `currentImage` still receive notifications.
    private var standardPresentedFrameRevision: UInt64 = 0
    @ObservationIgnored
    private var cachedCurrentImage: CGImage?
    @ObservationIgnored
    private var cachedCurrentImageRevision: UInt64 = 0
    @ObservationIgnored
    private var explicitCurrentImageOverride: (isSet: Bool, image: CGImage?) = (false, nil)

    /// The latest rendered framebuffer image, suitable for display.
    ///
    /// Lazily materialized and cached per frame revision from the currently
    /// presented IOSurface so `RemoteDesktopView` pays zero `CGImage` copy
    /// overhead while external callers and tests retain full compatibility.
    public var currentImage: CGImage? {
        get {
            _ = standardPresentedFrameRevision
            if explicitCurrentImageOverride.isSet {
                return explicitCurrentImageOverride.image
            }
            guard standardPresentedFrameRevision > 0 else { return nil }
            if cachedCurrentImageRevision == standardPresentedFrameRevision,
               let cached = cachedCurrentImage {
                return cached
            }
            let image = standardFramebufferRenderer.makeCurrentCGImage()
            cachedCurrentImage = image
            cachedCurrentImageRevision = standardPresentedFrameRevision
            return image
        }
        set {
            if newValue == nil,
               !explicitCurrentImageOverride.isSet,
               standardPresentedFrameRevision == 0 {
                return
            }
            explicitCurrentImageOverride = (true, newValue)
            cachedCurrentImage = newValue
            hasPresentedStandardPicture = newValue != nil
            if let newValue {
                standardFramebufferRenderer.present(
                    image: newValue,
                    cropRegion: presentedFramebufferRegion)
            } else {
                standardFramebufferRenderer.reset()
            }
            standardPipeline.clearDisplayedSurfaces()
            standardPresentedFrameRevision &+= 1
            cachedCurrentImageRevision = standardPresentedFrameRevision
        }
    }

    /// Drag-and-drop file transfer with a Mac.
    public let fileTransfers = VNCFileTransferController()

    /// The last protocol error that occurred, if any.
    public var lastError: VNCProtocolError?

    /// Whether the server is using high-performance (HEVC/H.264) mode.
    public var isHighPerformanceMode: Bool = false

    /// HDR on the Apple virtual display, asked by `setVirtualDisplayHDR(_:)`.
    /// Off at every connect. Whether the picture really is HDR follows from the
    /// decoded format (the server decides).
    public private(set) var isVirtualDisplayHDREnabled = false

    /// HDR can be asked for: a High Performance session with Dynamic Resolution
    /// (Match Client) on a server that has the display command, so it shows an
    /// Apple virtual display. Not with the low-bandwidth profile, whose HDR
    /// offer the Mac leaves unanswered, and not with two virtual displays,
    /// which are never asked for again. The host app also checks that its own
    /// screen can show HDR (EDR headroom above 1).
    public var canRequestVirtualDisplayHDR: Bool {
        connectionState.isConnected
            && isHighPerformanceMode
            && configuration.displaySizingMode == .matchClient
            && configuration.displayMode != .twoVirtualDisplays
            && configuration.highPerformanceBandwidth != .constrained
            && serverCapabilities?.supportsServerCommand(
                AppleServerCapabilities.displayConfigurationCommand) == true
    }

    /// Why this session left High Performance for Standard, if it did. The
    /// saved connection keeps High Performance; the next connect tries it again.
    public private(set) var highPerformanceFallbackReason: String?

    /// Clipboard controls negotiated for this connection: Apple's native
    /// pasteboard commands, or ExtendedClipboard request and notify.
    public private(set) var supportsRemoteClipboardRequest = false
    public private(set) var supportsRemoteSharedClipboardControl = false
    /// The clipboard representations the server can receive.
    public private(set) var clipboardContentSupport: VNCClipboardContentSupport = .plainText

    /// Whether the server offers curtain mode, in which the remote Mac's own
    /// display shows a lock screen while this viewer keeps control. Apple
    /// publishes this per DisplayInfo2, so it stays false until one arrives and
    /// can be withdrawn mid-session.
    public private(set) var supportsCurtainMode = false

    /// Whether the remote Mac is currently curtained. This mirrors the server's
    /// reported console state rather than what was last requested, so it is
    /// safe to present as the true privacy state.
    public private(set) var isCurtained = false

    /// Set when a curtain change was requested but the server never reported
    /// the matching state. Hosts surface this because silently failing to
    /// curtain leaves the remote screen visible to bystanders.
    public private(set) var curtainChangeFailed = false

    /// How long the server has to reflect a requested curtain change before it
    /// is reported as failed.
    ///
    /// Satisfying the request makes the remote Mac switch console sessions and
    /// restart its capture pipeline, and the confirming DisplayInfo2 only lands
    /// after that settles. Apple's own client schedules an 8s `dispatch_after`
    /// in the server before it re-checks, so anything near
    /// that budget reports false failures on changes that did work.
    static let curtainConfirmationTimeoutNanoseconds: UInt64 = 20_000_000_000

    @ObservationIgnored
    private var pendingCurtainRequest: Bool?
    @ObservationIgnored
    private var curtainConfirmationTask: Task<Void, Never>?

    /// Content encryption negotiated by the active RFB transport. This excludes
    /// host-provided tunnels such as SSH and is nil while no transport is active.
    public private(set) var negotiatedContentEncryption: VNCContentEncryption?

    /// Structured command support advertised by an Apple RFB 3.889 server;
    /// nil for regular RFB servers.
    public private(set) var serverCapabilities: AppleServerCapabilities?

    /// Whether the negotiated server uses Apple's modifier-keysym convention,
    /// in which `Alt_L`/`Alt_R` mean Command and `Meta_L`/`Meta_R` mean Option
    /// (the reverse of standard X11). The keyboard layer reads this to send
    /// Option as `Meta_L` on Apple servers while standard servers keep `Alt_L`.
    /// Known once the handshake reaches ServerInit, before any typing.
    public private(set) var serverUsesAppleModifierConvention = false

    /// Number of independently decoded Apple video displays in the current
    /// media generation.
    public internal(set) var activeVideoDisplayCount: Int = 1

    /// Server display rectangles, normalized into framebuffer coordinates and
    /// ordered as announced by the server (primary first). Standard mode uses
    /// these to present only the displays selected by the user.
    private(set) var remoteDisplayRegions: [CGRect] = [] {
        didSet {
            // No regions means a retired layout.
            if remoteDisplayRegions.isEmpty {
                if !appleDisplayLayout.isEmpty { appleDisplayLayout = [] }
                activeAppleDisplayID = nil
            }
        }
    }
    /// The Mac's displays as announced (primary first).
    private var appleDisplayLayout: [AppleDisplayInfo] = []
    /// The last display choice on its way to the transport.
    private var remoteDisplaySelectionTask: Task<Void, Never>?
    /// The display the transport shows in a one-display Standard session.
    /// It lags the preference while a switch is on its way, and differs from
    /// it while the chosen display is not attached.
    private var activeAppleDisplayID: UInt32?
    /// Leading announced displays to present. The combined mode spans every
    /// display the server announces, not a fixed pair.
    private var presentedDisplayCount: Int {
        configuration.displayMode == .allDisplaysCombined
            ? max(configuration.displayCount, remoteDisplayRegions.count)
            : configuration.displayCount
    }
    @ObservationIgnored
    private var remoteDisplayRegionByID: [UInt32: CGRect] = [:]
    @ObservationIgnored
    private var remoteDisplayRegionOrder: [UInt32] = []

    /// The remote cursor shape from the Cursor pseudo-encoding, adopted by
    /// the local system pointer. Nil when the server has not sent a shape
    /// (or sent an explicit empty one) — callers fall back to the default.
    public private(set) var remoteCursor: RemoteCursor?
    /// Distinguishes a pointer the server has not described yet from one
    /// it deliberately hid; `remoteCursor` is nil in both cases.
    public private(set) var remoteCursorPresence: RemoteCursorPresence = .undescribed

    /// Who draws the pointer on the connection that is open right now.
    ///
    /// The transport snapshots `configuration.cursorRendering` as it dials and
    /// negotiates its encodings from that snapshot, so flipping the
    /// configuration mid-session cannot change what the server is already
    /// doing. Anything deciding whether to draw a pointer locally has to
    /// follow the connection rather than the configuration, or a mid-session
    /// change leaves the user looking at two pointers or none. A session with
    /// no established connection reports the configured value, which is what
    /// the next dial will negotiate.
    public var activeCursorRendering: VNCCursorRendering {
        negotiatedCursorRendering ?? configuration.cursorRendering
    }

    /// The snapshot behind ``activeCursorRendering``, taken where the
    /// transport is created and cleared whenever the connection is torn down.
    private var negotiatedCursorRendering: VNCCursorRendering?

    /// Whether the server has requested a one-shot password confirmation for
    /// the current Apple Login Window episode. This remains pending until a
    /// host UI consumes it, so an event received during navigation is not lost.
    public private(set) var loginPasswordPromptPending = false

    // MARK: - Configuration

    /// The configuration for this session.
    public var configuration: VNCConfiguration {
        didSet {
            if configuration.targetFrameRate != oldValue.targetFrameRate
                || configuration.enableProtocolTrace != oldValue.enableProtocolTrace {
                syncStandardPipelineConfiguration()
            }
            // Only a change of the fixed size itself: hosts reassign the whole
            // configuration before each connect, which must not resize.
            if configuration.fixedVirtualDisplayPointSize
                != oldValue.fixedVirtualDisplayPointSize {
                reapplyClientDisplaySize()
            }
        }
    }

    // MARK: - Host Hooks

    /// Invoked on the main actor when the server publishes clipboard text via
    /// RFB ServerCutText or Apple's packed pasteboard extension. Container
    /// applications set this to route the
    /// remote clipboard into their own pasteboard handling; leaving it `nil`
    /// (the default) keeps the log-only behavior.
    @ObservationIgnored
    public var onServerClipboardText: ((String) -> Void)?

    /// Invoked on the main actor with every representation of each remote
    /// clipboard change, including images and rich text.
    @ObservationIgnored
    public var onServerClipboardContent: ((VNCClipboardContent) -> Void)?

    /// Internal multicast used by package features such as shared clipboard.
    /// The public single callbacks above remain for hosts that consume raw
    /// clipboard events themselves.
    @ObservationIgnored
    private var serverClipboardObservers: [UUID: (ClipboardEvent) -> Void] = [:]
    @ObservationIgnored
    private var viewerClipboardRequestID = AppleClipboardRequestID.viewerBit

    enum ClipboardEvent {
        case content(VNCClipboardContent)
        case key(down: Bool, keysym: UInt32)
        case pointer(buttonMask: UInt8)
        case requestFailed(UInt32)
        case requestStarted(UInt32, changeNotice: Bool, localUploadPending: Bool = false)
        case reply(UInt32, VNCClipboardContent?)
    }

    private func notifyClipboardObservers(_ event: ClipboardEvent) {
        for observer in serverClipboardObservers.values { observer(event) }
    }
    @ObservationIgnored
    private var connectionStateObservers: [UUID: (VNCConnectionState) -> Void] = [:]
    @ObservationIgnored
    private var clipboardCapabilityObservers: [UUID: () -> Void] = [:]

    /// While `true`, Match Client display-size requests are deferred instead
    /// of sent. Container apps set this when the hosting view is occluded
    /// (hidden tab, backgrounded window) so transient layout changes never
    /// round-trip a resize to the server; clearing it applies the latest
    /// deferred size once, deduplicated against the last request.
    @ObservationIgnored
    public var suspendsRemoteDisplaySizeUpdates: Bool = false {
        didSet {
            guard oldValue, !suspendsRemoteDisplaySizeUpdates else { return }
            applyDeferredDisplaySizeUpdate()
        }
    }

    /// While `true`, decoded frames are not presented: the Apple media band
    /// renderers stop committing to their display layers and the classic path
    /// stops publishing framebuffer snapshots. Container apps set this while
    /// the device may be locked, where any layer commit lands in the
    /// secure-mode lock snapshot and FrontBoard kills the process
    /// (0x2BAD45EC). Decoding continues so codec state stays warm; clearing
    /// suspension presents one reconciling frame.
    @ObservationIgnored
    public var suspendsDisplayPresentation: Bool = false {
        didSet {
            guard oldValue != suspendsDisplayPresentation else { return }
            videoBandRenderer.setPresentationSuspended(suspendsDisplayPresentation)
            secondaryVideoBandRenderer.setPresentationSuspended(suspendsDisplayPresentation)
            standardFramebufferRenderer.setPresentationSuspended(suspendsDisplayPresentation)
            standardPipeline.setSuspended(suspendsDisplayPresentation)
            if !suspendsDisplayPresentation, renderer != nil {
                scheduleTrailingSnapshot(interval: 0)
            }
        }
    }

    /// The host sets this only for a running system Picture in Picture
    /// window. The inline renderers retain their normal suspension policy.
    @ObservationIgnored
    public var isPictureInPictureActive = false {
        didSet {
            guard oldValue != isPictureInPictureActive else { return }
            lastPictureInPictureFrame = nil
            #if canImport(UIKit) && !targetEnvironment(macCatalyst)
            // PiP can start after didEnterBackground, or close without
            // foregrounding the app. Re-evaluate the pending display exit.
            if mediaWasBackgrounded {
                updateBackgroundAudio()
                scheduleBackgroundVirtualDisplayExit()
            }
            #endif
        }
    }

    private enum PictureRevision: Equatable {
        case standard(UInt64, CGRect?)
        case video(UInt64, UInt64, [CGRect])
    }

    @ObservationIgnored
    private var lastPictureInPictureFrame: PictureRevision?

    /// Pull at the preview's cadence. Nil means no new complete picture.
    /// The result is independent of the app's layers and normal snapshots.
    public func nextPictureInPictureImage() async -> CIImage? {
        guard isPictureInPictureActive, connectionState.isConnected else { return nil }
        if isHighPerformanceMode {
            let regions = presentedVideoDisplayRegions
            let revision = PictureRevision.video(
                videoBandRenderer.pictureRevision,
                secondaryVideoBandRenderer.pictureRevision, regions)
            guard revision != lastPictureInPictureFrame,
                  let primary = videoBandRenderer.pictureInPictureImage else { return nil }
            if regions.count == 1 {
                lastPictureInPictureFrame = revision
                return primary
            }
            guard regions.count == 2,
                  let secondary = secondaryVideoBandRenderer.pictureInPictureImage else { return nil }
            let canvas = regions[0].union(regions[1])
            var picture = CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: canvas.size))
            for (image, region) in zip([primary, secondary], regions) {
                let placed = image.transformed(by: CGAffineTransform(
                    translationX: region.minX - canvas.minX, y: canvas.maxY - region.maxY)
                    .scaledBy(x: region.width / image.extent.width, y: region.height / image.extent.height))
                picture = placed.composited(over: picture)
            }
            lastPictureInPictureFrame = revision
            return picture
        }

        guard let renderer else { return nil }
        let region = presentedFramebufferRegion
        var previous: UInt64?
        if case .standard(let revision, region)? = lastPictureInPictureFrame {
            previous = revision
        }
        guard let (image, revision) = await standardPipeline.pictureInPictureSnapshot(
            renderer: renderer, after: previous),
            self.renderer === renderer, isPictureInPictureActive, connectionState.isConnected,
            !isHighPerformanceMode, presentedFramebufferRegion == region, !Task.isCancelled
        else { return nil }
        lastPictureInPictureFrame = .standard(revision, region)
        return CIImage(cgImage: Self.cropped(image, to: region))
    }

    /// Clear suspension AND present anything retained while the host's global
    /// presentation gate was armed. Needed for sessions created while the gate
    /// was already up (background launch on a locked device): their instance
    /// flag was never set, so clearing it is a `didSet` no-op and the retained
    /// frames would otherwise sit unpresented until the next network delta,
    /// which on a static remote screen never comes.
    public func reconcileDisplayPresentation() {
        suspendsDisplayPresentation = false
        videoBandRenderer.presentPendingBandsIfAny()
        secondaryVideoBandRenderer.presentPendingBandsIfAny()
        standardFramebufferRenderer.presentPendingIfAny()
        if renderer != nil {
            scheduleTrailingSnapshot(interval: 0)
        }
    }

    // MARK: - Internal

    @ObservationIgnored
    private var transportSession: TransportSession?
    /// Credentials for the active connection. Kept private so UI code can
    /// offer credential actions without ever reading or displaying the secret.
    @ObservationIgnored
    private var activeCredentials: VNCCredentials?
    @ObservationIgnored
    private var appleLoginPromptTracker = AppleLoginPromptTransitionTracker()
    @ObservationIgnored
    private var appleLoginVisionTask: Task<Void, Never>?
    @ObservationIgnored
    private var appleLoginVisionRetryTask: Task<Void, Never>?
    @ObservationIgnored
    private var appleLoginVisionStabilityTask: Task<Void, Never>?
    @ObservationIgnored
    private var appleLoginVisionLatestFrame: (
        frame: AppleLoginVisionFrame,
        source: String,
        highPerformanceGeneration: UInt64?
    )?
    @ObservationIgnored
    private var appleLoginVisionAttemptCount = 0
    @ObservationIgnored
    private var appleLoginVisionLastAttemptNanos: UInt64 = 0
    @ObservationIgnored
    private var appleLoginVisionGeneration: UInt64 = 0
    @ObservationIgnored
    private var appleLoginVisionDetected = false
    @ObservationIgnored
    private var appleLoginVisionPromptOffered = false
    @ObservationIgnored
    private var appleLoginVisionHighPerformanceGeneration: UInt64?
    @ObservationIgnored
    var appleLoginVisionAnalysisOverrideForTesting:
        (@Sendable () throws -> AppleLoginTextAnalysis)?
    @ObservationIgnored
    private var appleServerProtocolObserved = false
    /// Uptime of the most recent password delivery. Never used to authorize
    /// another send — only to debounce a login-state announcement that the
    /// unlock itself produces moments after a successful delivery.
    @ObservationIgnored
    private var lastLoginPasswordDeliveryNanos: UInt64 = 0
    @ObservationIgnored
    private var loginPasswordPromptRecheckTask: Task<Void, Never>?
    /// Uptime of the newest Apple session-state announcement, regardless of
    /// its content. Apple servers repeat DisplayInfo2 while a layout is
    /// stable, so "an announcement newer than X" is a liveness signal the
    /// prompt debounce can trust over stored state.
    @ObservationIgnored
    private var lastSessionStateAnnouncementNanos: UInt64 = 0
    private var framebuffer: Framebuffer?
    private var renderer: FramebufferRenderer?
    var standardFramebufferSize: CGSize? { framebuffer?.size }
    var videoStreamManager: VideoStreamManager?
    private var secondaryVideoStreamManager: VideoStreamManager?
    @ObservationIgnored
    private var primaryBandCoalescer: BandFrameCoalescer?
    @ObservationIgnored
    private var secondaryBandCoalescer: BandFrameCoalescer?
    @ObservationIgnored
    private var remoteAudioPlayer: AppleRemoteAudioPlayer?
    @ObservationIgnored
    private var appleMediaPlaybackSynchronizer: AppleMediaPlaybackSynchronizer?
    @ObservationIgnored
    private var eventTask: Task<Void, Never>?
    @ObservationIgnored
    private var remoteDisplayResizeTask: Task<Void, Never>?
    @ObservationIgnored
    private var lastRequestedClientDisplaySize: RemoteDisplaySize?
    /// The latest request handled on the main actor. The transport can
    /// already have sent a newer one while its size notification is queued.
    @ObservationIgnored
    private var appliedDisplayRequest: TransportSession.VirtualDisplayRequest?
    /// A DesktopSize can reach the main actor before the matching send
    /// notification, even before the control write returns.
    @ObservationIgnored
    private var confirmedDisplaySize: TransportSession.VirtualDisplayRequest?
    private var latestVirtualDisplaySize: TransportSession.VirtualDisplayRequest? {
        let request = transportSession?.latestVirtualDisplayRequest ?? appliedDisplayRequest
        if let confirmedDisplaySize, confirmedDisplaySize.generation >= (request?.generation ?? 0) {
            return confirmedDisplaySize
        }
        return request
    }
    /// Most recent client viewport, retained across connections so Match Client
    /// can be staged before Apple media setup starts. Without this, the server
    /// begins by encoding the physical display and a remote phone must receive
    /// a multi-megabyte reference picture before it can request its virtual
    /// display.
    @ObservationIgnored
    private(set) var preparedClientDisplaySize: RemoteDisplaySize?
    /// Latest viewport reported while size updates were suspended.
    @ObservationIgnored
    private var deferredDisplaySizeUpdate: (viewSize: CGSize, displayScale: CGFloat)?
    /// A fixed size changed while it could not be sent (updates suspended, or
    /// the connection not yet ready). Sent on resume or once connected.
    @ObservationIgnored
    private(set) var clientDisplaySizeRequestPending = false
    /// Latest viewport reported, so a density change can request again.
    @ObservationIgnored
    private var lastClientDisplayViewport: (viewSize: CGSize, displayScale: CGFloat)?

    /// Pixels per view point on the display that finally shows this session,
    /// when the host mirrors the view somewhere other than the client's own
    /// screen (an external display). Match Client then requests exactly those
    /// pixels; nil matches the client's screen.
    @ObservationIgnored
    public var matchClientPixelDensity: CGFloat? {
        didSet {
            guard matchClientPixelDensity != oldValue,
                  let viewport = lastClientDisplayViewport else { return }
            updateRemoteDisplaySize(viewSize: viewport.viewSize, displayScale: viewport.displayScale)
        }
    }
    /// Set while the host scene is inactive. Leaving hides the software
    /// keyboard and the pane grows behind the app switcher; sending that size
    /// would leave a stale framebuffer on return and resize the Mac twice.
    @ObservationIgnored
    private var appInactiveSuspendsDisplaySizeUpdates = false

    private var displaySizeUpdatesSuspended: Bool {
        suspendsRemoteDisplaySizeUpdates || appInactiveSuspendsDisplaySizeUpdates
    }

    private func applyDeferredDisplaySizeUpdate() {
        guard !displaySizeUpdatesSuspended else { return }
        if let deferred = deferredDisplaySizeUpdate {
            deferredDisplaySizeUpdate = nil
            updateRemoteDisplaySize(
                viewSize: deferred.viewSize,
                displayScale: deferred.displayScale)
        }
        sendPendingClientDisplaySize()
    }
    /// Single drain task for the ordered input queue. Gesture callbacks are
    /// synchronous, but transport writes are async; one pump prevents a release
    /// from overtaking its press while coalescing stale movement samples.
    @ObservationIgnored
    private var inputTask: Task<Void, Never>?
    @ObservationIgnored
    private var inputGeneration: UInt64 = 0
    @ObservationIgnored
    private var inputQueue = SessionInputQueue()
    private let remoteModifierHold = RemoteModifierHold()
    @ObservationIgnored
    private var pendingClipboardUploads = 0
    private let diagnostics = ConnectionDiagnostics()
    private let logger = VNCLogger(category: "Session")
    /// GPU renderer for Standard-mode (including Apple Adaptive DCT) updates.
    /// Presents IOSurface-backed dirty-rect frames directly on a `CALayer`
    /// without per-frame `CGImage` copies or SwiftUI invalidation.
    @ObservationIgnored
    public let standardFramebufferRenderer = StandardFramebufferLayerRenderer()
    @ObservationIgnored
    private var standardPipeline: StandardFramebufferPipeline!
    /// GPU renderer for the high-performance HEVC screen bands. The
    /// ``RemoteDesktopView`` displays this directly (zero-copy) instead of
    /// pushing a full-screen CGImage through SwiftUI every frame.
    @ObservationIgnored
    public let videoBandRenderer = VideoBandLayerRenderer()
    /// Independent renderer for the second Apple media stream. A second
    /// display is a separate HEVC reference chain, not another band of display
    /// one, and must never share its decoder or band compositor.
    @ObservationIgnored
    public let secondaryVideoBandRenderer = VideoBandLayerRenderer()
    var primaryVideoDecodeProgress: VideoStreamManager.DecodeProgress? {
        videoStreamManager?.decodeProgress
    }
    var secondaryVideoDecodeProgress: VideoStreamManager.DecodeProgress? {
        secondaryVideoStreamManager?.decodeProgress
    }
    func activeTransportVideoSourceCount() async -> Int {
        await transportSession?.videoSourceCount ?? 0
    }
    func activeTransportVideoReceiverIndexes() async -> [Int] {
        await transportSession?.videoSourceReceiverIndexes ?? []
    }
    func activeTransportMediaAnswerStreamLengths() async -> [Int] {
        await transportSession?.mediaAnswerStreamLengths ?? []
    }
    func activeTransportMediaControlDiagnostic() async -> String? {
        await transportSession?.mediaControlDiagnostic
    }
    /// Serial queue for feeding media packets to the decoder off the main
    /// thread. At ~3000 packets/s, demux + decode submission on the main actor
    /// backed up the whole pipeline; VideoStreamManager is thread-safe and a
    /// serial queue preserves packet order.
    @ObservationIgnored
    private let mediaQueue = DispatchQueue(label: "com.rootshell.vnc.media", qos: .userInitiated)
    /// Serial queue for persistent Zlib/ZRLE decode and framebuffer snapshots.
    /// Keeping it separate from HEVC and the main actor preserves codec order
    /// while input remains responsive during large standard-mode updates.
    @ObservationIgnored
    private let framebufferRenderQueue = DispatchQueue(
        label: "com.rootshell.vnc.framebuffer",
        qos: .userInitiated)
    @ObservationIgnored
    private var standardFramebufferGeometrySequence: UInt64 = 0
    /// A zero-sized ServerInit lets Apple display records build the usable
    /// standard-mode union incrementally until a stronger resize source wins.
    @ObservationIgnored
    private var acceptsDeferredAppleDisplayGeometry = false
    /// Preserve ordered codec/control state that arrives before usable
    /// geometry. The transport credit is still returned; these rectangles are
    /// replayed ahead of the first renderable batch on the same generation.
    @ObservationIgnored
    private var deferredFramebufferRects: [(FramebufferRect, Data)] = []
    @ObservationIgnored
    private var deferredFramebufferBytes = 0
    private static let maximumDeferredFramebufferBytes = 64 * 1024 * 1024
    private static let maximumDeferredFramebufferRects = 512
    /// Invalidates framebuffer render and snapshot work when a transport or
    /// renderer is replaced. The last complete `currentImage` may remain
    /// visible during reconnect, but no work from its retired generation may
    /// publish into the replacement connection.
    @ObservationIgnored
    private var framebufferPresentationGeneration: UInt64 = 0
    /// Rejects late geometry callbacks from a decoder retired by a newer AVC
    /// negotiation generation.
    @ObservationIgnored
    private var appliedMediaGeometryGeneration: UInt64 = 0
    @ObservationIgnored
    private var reconnectTask: Task<Void, Never>?
    /// Identifies the dial (or serial retry loop) even before it owns a
    /// transport. A later connect resets intentionallyDisconnected.
    @ObservationIgnored
    private var connectionGeneration: UInt64 = 0
    @ObservationIgnored
    private var intentionallyDisconnected = false
    @ObservationIgnored
    private var isDisconnecting = false
    @ObservationIgnored
    private var hasEstablishedConnection = false
    /// The active transport's refusal survives until its disconnect event,
    /// even if the host clears the public lastError in the meantime.
    @ObservationIgnored
    private var pendingEncryptionRefusal: VNCProtocolError?
    /// The user logged out of a separate session on the Mac. A
    /// reconnect would log in again.
    @ObservationIgnored
    private var appleSeparateSessionEnded = false
    /// Sticky across automatic reconnects for this connection attempt. If a
    /// server accepts a one-picture offer but never starts a video source, the
    /// replacement transport retries its known native four-source profile.
    @ObservationIgnored
    private var appleMediaTilesPerFrameOverride: UInt64?
    /// Forced media reconnects since the last healthy media bootstrap. The
    /// video watchdogs tear down a control channel that is doing nothing
    /// wrong, so this bounds how many times a media-only fault is allowed to
    /// cost the user a working session.
    @ObservationIgnored
    private var consecutiveMediaBootstrapReconnects = 0
    /// After this many forced media reconnects with no healthy bootstrap in
    /// between, retrying is not working: a third attempt only re-enters the
    /// loop the user experiences as repeated "Connection interrupted". See
    /// ``failAfterMediaBootstrapExhausted(reason:)`` for what happens instead.
    private static let maximumConsecutiveMediaBootstrapReconnects = 2

    /// Media-stream restarts attempted on the live connection before falling
    /// back to a reconnect. One is enough to tell a damaged startup burst
    /// (which a fresh offer fixes) from a server that will not produce a
    /// decodable stream on this connection at all.
    private static let maximumConsecutiveMediaStreamRestarts = 1
    private var consecutiveMediaStreamRestarts = 0

    /// One media generation of one stream.
    private struct MediaIdentity: Equatable {
        var stream: UInt64
        var generation: UInt64
    }
    private var currentMedia: MediaIdentity? {
        videoStreamManager.map {
            MediaIdentity(
                stream: $0.decodeProgress.streamGeneration,
                generation: $0.currentMediaGeneration)
        }
    }
    /// The last media whose watchdog saw every tile decode.
    @ObservationIgnored
    private var healthyMedia: MediaIdentity?
    /// Order tab visibility changes before crossing to the transport actor.
    @ObservationIgnored
    private var mediaPauseSequence: UInt64 = 0
    /// Duplicate resumes share the write result until the operation finishes.
    /// A rejected pause must not supersede its sequence.
    @ObservationIgnored
    private var pendingMediaResume: (
        transport: TransportSession, sequence: UInt64, task: Task<Bool, Never>
    )?
    /// True from a stop until the resumed stream shows a whole picture.
    @ObservationIgnored
    private var isMediaPauseOpen = false
    /// Connections in a row that were lost with a pause open.
    @ObservationIgnored
    private var lossesDuringMediaPause = 0
    /// Pausing did harm. It is only an optimization, so stop doing it.
    @ObservationIgnored
    private(set) var hasGivenUpPausingMedia = false

    /// Set when automatic recovery gave up on purpose rather than running out
    /// of road: a non-retryable error, an exhausted media-bootstrap cap, or a
    /// policy that disables reconnection. Those failures are the user's to
    /// resolve through Retry, and nothing that merely happens to the app
    /// afterwards, an app switch included, may undo them.
    private var automaticRecoveryDeclined = false
    /// Thread-safe registry of retired transports still closing, by server.
    /// Synchronously registering here from both `retire(_:)` and `deinit`
    /// ensures a replacement session dialing the same Mac always waits for
    /// virtual-display teardown even when the previous session was released
    /// without calling `disconnect()`.
    private final class TransportRetirementRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private var nextToken: UInt64 = 0
        private var entries: [String: (token: UInt64, task: Task<Void, Never>)] = [:]

        func retire(_ transport: TransportSession, serverKey: String?) {
            guard let key = serverKey else {
                Task { await transport.disconnect() }
                return
            }
            lock.lock()
            nextToken &+= 1
            let token = nextToken
            let previous = entries[key]?.task
            let retirement = Task { [weak self] in
                await previous?.value
                await transport.disconnect()
                self?.clearIfCurrent(key: key, token: token)
            }
            entries[key] = (token, retirement)
            lock.unlock()
        }

        func waitForPendingRetirement(serverKey: String) async {
            let pending = lock.withLock { entries[serverKey]?.task }
            await pending?.value
        }

        private func clearIfCurrent(key: String, token: UInt64) {
            lock.lock()
            if entries[key]?.token == token {
                entries[key] = nil
            }
            lock.unlock()
        }
    }

    private nonisolated static let transportRetirementRegistry = TransportRetirementRegistry()
    @ObservationIgnored
    private var transportServerKey: String?
    /// The session closed its connection ahead of a suspension and owes a
    /// reconnect when the app returns.
    @ObservationIgnored
    private var leftVirtualDisplayForSuspension = false
    #if canImport(UIKit)
    #if !targetEnvironment(macCatalyst)
    /// Leaves a Standard virtual display before iOS suspends the app.
    @ObservationIgnored
    private var backgroundVirtualDisplayExitTask: Task<Void, Never>?
    /// Short enough to finish before the Mac drops a suspended viewer
    /// (about 20 s), long enough to keep a quick app switch connected.
    private static let backgroundVirtualDisplayGrace = Duration.seconds(8)
    #endif
    @ObservationIgnored
    private var backgroundLifecycleTask: Task<Void, Never>?
    @ObservationIgnored
    private var foregroundLifecycleTask: Task<Void, Never>?
    @ObservationIgnored
    private nonisolated(unsafe) var sceneLifecycleObservers: [any NSObjectProtocol] = []
    /// The scene showing this session; only its activation gates resizes.
    @ObservationIgnored
    private weak var hostScene: UIWindowScene?
    @ObservationIgnored
    private var displaySizeResumeTask: Task<Void, Never>?
    @ObservationIgnored
    private var mediaWasBackgrounded = false

    /// Whether the session still had a live or recovering connection at the
    /// moment the app was backgrounded.
    ///
    /// This is the evidence that a terminal state found on the next foreground
    /// edge was produced *by* the background window: the session was not
    /// terminal going in and is terminal coming out, so the transition
    /// happened in between. Without it, resume recovery would revive any
    /// parked failure, including ones the user had already seen and left
    /// alone, simply because they switched apps.
    @ObservationIgnored
    private var wasLiveWhenBackgrounded = false

    /// Uptime deadline until which a connection loss is attributed to the
    /// process having been suspended rather than to the network.
    ///
    /// iOS reclaims the socket of a process it suspends, so the transport is
    /// already dead when the app comes back; the read loop just has not
    /// noticed yet. Discovering that a moment later and then serving the
    /// standard backoff spends about a second doing nothing, and burns a
    /// `retry n/8` slot on a failure the network had no part in. While this
    /// deadline is in the future, the first loss reconnects immediately and
    /// does not consume an attempt.
    @ObservationIgnored
    private var suspensionResumeDeadlineNanos: UInt64 = 0

    /// How long after a foreground edge a loss still counts as suspension
    /// fallout. The read loop typically surfaces the aborted socket within
    /// tens of milliseconds of resuming; this is deliberately generous
    /// without being long enough to swallow a genuine mid-use drop.
    private static let suspensionResumeGraceNanos: UInt64 = 3_000_000_000
    #endif

    // MARK: - Init

    /// Create a new VNC session with the given configuration.
    ///
    /// - Parameter configuration: Session configuration. Defaults to sensible values.
    public init(configuration: VNCConfiguration = VNCConfiguration()) {
        self.configuration = configuration
        fileTransfers.session = self
        self.standardPipeline = StandardFramebufferPipeline(
            queue: framebufferRenderQueue,
            onSurfaceReady: { [weak self] in
                Task { @MainActor [weak self] in
                    self?.drainPendingStandardSurface()
                }
            },
            onSideEffects: { [weak self] effects in
                Task { @MainActor [weak self] in
                    await self?.applyStandardPipelineSideEffects(effects)
                }
            })
        videoBandRenderer.onFrameCommitted = {
            [weak self] pixelBuffer, streamGeneration in
            self?.considerAppleLoginVisionFrame(
                .pixelBuffer(pixelBuffer),
                source: "High Performance full frame",
                highPerformanceGeneration: streamGeneration)
        }
        #if canImport(UIKit)
        observeApplicationLifecycle()
        #endif
    }

    deinit {
        reconnectTask?.cancel()
        eventTask?.cancel()
        inputTask?.cancel()
        remoteDisplayResizeTask?.cancel()
        appleLoginVisionTask?.cancel()
        appleLoginVisionRetryTask?.cancel()
        appleLoginVisionStabilityTask?.cancel()
        remoteAudioPlayer?.stop()
        standardPipeline?.invalidate(newGeneration: framebufferPresentationGeneration &+ 1)
        if let transport = transportSession {
            Self.transportRetirementRegistry.retire(
                transport,
                serverKey: transportServerKey)
        }
        #if canImport(UIKit)
        backgroundLifecycleTask?.cancel()
        foregroundLifecycleTask?.cancel()
        #if !targetEnvironment(macCatalyst)
        backgroundVirtualDisplayExitTask?.cancel()
        #endif
        for observer in sceneLifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        displaySizeResumeTask?.cancel()
        #endif
    }

    // MARK: - Connection

    /// Connect to a VNC server using the provided credentials.
    ///
    /// This method performs the full RFB handshake, including protocol version
    /// negotiation, security type selection, authentication, and ServerInit.
    /// On success, the session begins receiving framebuffer updates.
    ///
    /// - Parameter credentials: The server address, port, and authentication credentials.
    /// - Throws: ``VNCError`` if the connection or handshake fails.
    public func connect(credentials: VNCCredentials) async throws {
        guard connectionState.canConnect else {
            throw VNCError.alreadyConnected
        }

        // Belt-and-braces: the configuration self-heals this combination in
        // its property observers, so reaching this guard means a bug upstream.
        if configuration.lacksDatagramPath,
           configuration.videoQualityMode == .adaptive {
            throw VNCError.unsupportedFeature(
                String(localized: "High Performance mode requires a direct network connection and is unavailable over a tunneled transport.", bundle: .module))
        }

        connectionGeneration &+= 1
        let generation = connectionGeneration
        invalidateInputQueue()
        reconnectTask?.cancel()
        reconnectTask = nil
        intentionallyDisconnected = false
        hasEstablishedConnection = false
        consecutiveMediaBootstrapReconnects = 0
        consecutiveMediaStreamRestarts = 0
        automaticRecoveryDeclined = false
        pendingEncryptionRefusal = nil
        connectionState = .connecting
        guard generation == connectionGeneration else { throw CancellationError() }
        publishConnectionPhase(.connecting)
        guard generation == connectionGeneration else { throw CancellationError() }
        activeCredentials = credentials
        highPerformanceFallbackReason = nil
        resetAppleLoginPromptState()
        logger.debug(
            "Apple login prompt configured: enabled="
                + "\(configuration.promptForLoginPasswordAtLoginWindow) "
                + "passwordAvailable=\(!credentials.password.isEmpty) "
                + "quality=\(configuration.videoQualityMode.rawValue) "
                + "displayInfo2Requested="
                + "\(configuration.effectiveEncodings.contains(.unknown(1105)))")
        appleMediaTilesPerFrameOverride = nil
        lastError = nil
        clearStandardPresentedPicture()
        remoteCursor = nil
        remoteCursorPresence = .undescribed
        negotiatedCursorRendering = nil
        isHighPerformanceMode = false
        clearTransportCapabilities()
        resetCurtainState()
        activeVideoDisplayCount = 1
        remoteDisplayRegions = []
        remoteDisplayRegionByID = [:]
        remoteDisplayRegionOrder = []
        invalidateStandardFramebufferPresentation()
        remoteDisplayResizeTask?.cancel()
        remoteDisplayResizeTask = nil
        lastRequestedClientDisplaySize = nil
        diagnostics.isHighPerformanceMode = false
        invalidateVideoBandCoalescers()
        videoBandRenderer.reset()
        secondaryVideoBandRenderer.reset()
        diagnostics.reset()
        diagnostics.connectionStartTime = Date()
        remoteAudioPlayer?.stop()
        remoteAudioPlayer = nil
        appleMediaPlaybackSynchronizer = nil

        if configuration.enableProtocolTrace {
            diagnostics.protocolTrace = ProtocolTrace()
        }

        do {
            try await establishTransport(credentials: credentials, generation: generation)
            guard generation == connectionGeneration else { throw CancellationError() }
            logger.info("Connection initiated to \(credentials.host):\(credentials.port)")
        } catch where error is CancellationError || Task.isCancelled {
            if generation == connectionGeneration {
                // Stream-key negotiation can deliver .disconnected before
                // rethrowing. disconnect() is then a no-op, but the credentials
                // retained for retry still belong to this cancelled attempt.
                activeCredentials = nil
                disconnect()
            }
            throw CancellationError()
        } catch {
            // A retired provider can also resume by throwing. Its cleanup
            // must never tear down the replacement transport.
            guard generation == connectionGeneration else { throw CancellationError() }
            let message = error.localizedDescription
            connectionState = .failed(message)
            guard generation == connectionGeneration else { throw CancellationError() }
            if let protocolError = error as? VNCProtocolError {
                lastError = protocolError
                diagnostics.lastError = protocolError
                cleanupTransport(clearCredentials: true)
                throw mapProtocolError(protocolError)
            }
            cleanupTransport(clearCredentials: true)
            throw VNCError.connectionFailed(message)
        }
    }

    /// Host hook for a user-initiated Close Connection. When set, the HUD
    /// item and its keyboard command call this instead of `disconnect()`,
    /// so the host can finish its own work before disconnecting.
    @ObservationIgnored
    public var userDisconnectHandler: (@MainActor () -> Void)?

    /// Close Connection as chosen by the user in the viewer's own chrome.
    public func requestUserDisconnect() {
        if let userDisconnectHandler {
            userDisconnectHandler()
        } else {
            disconnect()
        }
    }

    /// Waits until queued input has been written to the transport, so a
    /// following `disconnect()` cannot drop it.
    public func flushPendingInput() async {
        while let task = inputTask {
            await task.value
        }
    }

    /// Disconnect from the current VNC server.
    ///
    /// Cancels all active tasks, closes the transport, and resets the session
    /// state. Safe to call even when not connected.
    public func disconnect() {
        // During willSet the public state can still be idle or disconnected.
        guard !isDisconnecting,
              pendingConnectionState == .connecting || reconnectTask != nil
                || (connectionState != .idle && connectionState != .disconnected) else { return }
        isDisconnecting = true
        defer { isDisconnecting = false }

        connectionGeneration &+= 1
        intentionallyDisconnected = true
        reconnectTask?.cancel()
        reconnectTask = nil
        leftVirtualDisplayForSuspension = false
        #if canImport(UIKit) && !targetEnvironment(macCatalyst)
        backgroundVirtualDisplayExitTask?.cancel()
        backgroundVirtualDisplayExitTask = nil
        #endif
        connectionState = .disconnecting
        logger.info("Disconnecting")

        // Cancel background tasks
        eventTask?.cancel()
        eventTask = nil
        remoteDisplayResizeTask?.cancel()
        remoteDisplayResizeTask = nil
        lastRequestedClientDisplaySize = nil
        invalidateInputQueue()
        // Fails open transfers and Finder promises; local moves finish.
        fileTransfers.transportDidEnd()

        // Close the transport
        retire(transportSession)
        transportSession = nil
        activeCredentials = nil
        resetAppleLoginPromptState()

        // Clear rendering state
        framebuffer = nil
        renderer = nil
        clearStandardPresentedPicture()
        remoteCursor = nil
        remoteCursorPresence = .undescribed
        negotiatedCursorRendering = nil
        isHighPerformanceMode = false
        clearTransportCapabilities()
        resetCurtainState()
        activeVideoDisplayCount = 1
        remoteDisplayRegions = []
        remoteDisplayRegionByID = [:]
        remoteDisplayRegionOrder = []
        invalidateStandardFramebufferPresentation()
        invalidateVideoBandCoalescers()
        videoBandRenderer.reset()
        secondaryVideoBandRenderer.reset()
        videoStreamManager?.stopStream()
        videoStreamManager = nil
        secondaryVideoStreamManager?.stopStream()
        secondaryVideoStreamManager = nil
        remoteAudioPlayer?.stop()
        remoteAudioPlayer = nil
        appleMediaPlaybackSynchronizer = nil

        connectionPhaseDescription = nil
        connectionState = .disconnected
    }

    /// Immediately retry after automatic recovery has exhausted its attempts.
    public func retryConnection() {
        guard reconnectTask == nil,
              activeCredentials != nil,
              connectionState.canConnect else { return }
        intentionallyDisconnected = false
        // A deliberate retry earns a fresh media-recovery budget; otherwise a
        // session parked by `failAfterMediaBootstrapExhausted` would re-trip
        // the cap on its first watchdog and never get a real second chance.
        consecutiveMediaBootstrapReconnects = 0
        consecutiveMediaStreamRestarts = 0
        // The user asking for a retry is the resolution the declined states
        // were waiting for.
        automaticRecoveryDeclined = false
        pendingEncryptionRefusal = nil
        scheduleReconnect(immediate: true)
    }

    /// Shared by configuration changes, media fallback and the watchdogs.
    /// Recheck after any suspension before retiring the active transport.
    private var canRestartActiveSession: Bool {
        !automaticRecoveryDeclined && connectionState.isConnected && reconnectTask == nil
    }

    /// Reconnect an active session using a replacement configuration while
    /// retaining the credentials already held by the session.
    ///
    /// This is intended for UI actions that change handshake-level options,
    /// such as the video transport or remote display sizing mode. The
    /// transition deliberately avoids `.disconnected`, so container apps can
    /// distinguish a configuration restart from an intentional close.
    ///
    /// - Returns: `true` when the restart was accepted. A session must be
    ///   connected, have retained credentials, and not already be reconnecting.
    @discardableResult
    public func reconnect(with configuration: VNCConfiguration) -> Bool {
        guard canRestartActiveSession, activeCredentials != nil else { return false }

        self.configuration = configuration
        intentionallyDisconnected = false
        if configuration.videoQualityMode == .adaptive {
            highPerformanceFallbackReason = nil
        }
        // Handshake-level options changed (often precisely to escape a failing
        // video profile), so the media-recovery budget starts over.
        consecutiveMediaBootstrapReconnects = 0
        consecutiveMediaStreamRestarts = 0

        // Mirror the proven media-bootstrap recovery path: close the old
        // transport while the reconnect task performs ordered cleanup and
        // establishes a fresh transport with the replacement configuration.
        retire(transportSession)
        scheduleReconnect(immediate: true, minimumAttempts: 1)
        return true
    }

    // MARK: - Display selection

    /// The displays a Mac announces, primary first. Empty for other servers.
    public var remoteDisplays: [VNCRemoteDisplay] {
        appleDisplayLayout.map {
            VNCRemoteDisplay(
                id: $0.displayIndex,
                frame: CGRect(
                    x: Int($0.originX), y: Int($0.originY),
                    width: Int($0.width), height: Int($0.height)))
        }
    }

    /// The display a one-display session shows. Nil when it shows all of them
    /// or a virtual display, or before the server announced its displays.
    public var selectedRemoteDisplayID: UInt32? {
        guard configuration.displayCount == 1,
              configuration.displaySizingMode == .remoteDisplay else { return nil }
        let displays = remoteDisplays
        let shown = displays.first { $0.id == shownAppleDisplayID }
        return (shown ?? displays.first)?.id
    }

    /// The display the transport shows, or before it said so the chosen one.
    private var shownAppleDisplayID: UInt32? {
        activeAppleDisplayID ?? standardPreferredDisplayID
    }

    /// The transport now shows this display: present its region.
    func noteActiveAppleDisplay(_ displayID: UInt32) async {
        activeAppleDisplayID = displayID
        guard !appleDisplayLayout.isEmpty else { return }
        await updateRemoteDisplayRegions(appleDisplayLayout)
    }

    /// The chosen display, for Standard only. High Performance always shows
    /// the Mac's main display: the Mac picks the display of its video stream
    /// by itself, and SetDisplay would move only the pointer there.
    private var standardPreferredDisplayID: UInt32? {
        configuration.effectiveEncodings.contains(.appleH264)
            ? nil : configuration.preferredDisplayID
    }

    /// Whether ``selectRemoteDisplay(id:)`` can show another display.
    public var canSelectRemoteDisplay: Bool {
        connectionState.isConnected
            && !configuration.effectiveEncodings.contains(.appleH264)
            && selectedRemoteDisplayID != nil
            && appleDisplayLayout.count > 1
    }

    /// Show another display of the Mac. A Standard session switches in place.
    /// High Performance cannot: it always shows the Mac's main display.
    ///
    /// - Returns: `true` when the switch started.
    @discardableResult
    public func selectRemoteDisplay(id: UInt32) -> Bool {
        // A display that is shown and chosen needs nothing. One that is shown
        // while a switch away from it is on its way is a new choice.
        guard canSelectRemoteDisplay,
              id != selectedRemoteDisplayID
                || id != (configuration.preferredDisplayID ?? id),
              let display = appleDisplayLayout.first(where: { $0.displayIndex == id })
        else { return false }
        var next = configuration
        next.preferredDisplayID = id
        guard let transport = transportSession else { return false }
        let previousID = configuration.preferredDisplayID
        configuration = next
        // The switch sets the framebuffer geometry from now on.
        acceptsDeferredAppleDisplayGeometry = false
        // The transport takes choices in the order they were made: the last
        // one is what the session ends on.
        let previousSelection = remoteDisplaySelectionTask
        remoteDisplaySelectionTask = Task { [weak self] in
            await previousSelection?.value
            guard let self, self.transportSession === transport else { return }
            // The Mac's answer to the request brings the new display region.
            do {
                if try await transport.selectAppleDisplay(display) { return }
            } catch {
                self.logger.warning(
                    "Could not switch the display: \(error.localizedDescription)")
            }
            guard self.transportSession === transport,
                  self.configuration.preferredDisplayID == id else { return }
            self.configuration.preferredDisplayID = previousID
            await self.updateRemoteDisplayRegions(self.appleDisplayLayout)
        }
        return true
    }

    // MARK: - Input Events

    /// Whether the active connection has a password available for the remote
    /// login window. The password itself is intentionally never exposed.
    public var canSendLoginPassword: Bool {
        connectionState.isConnected && !(activeCredentials?.password.isEmpty ?? true)
    }

    /// Consume a pending Apple Login Window password prompt.
    ///
    /// Returns `true` exactly once for each pending request. Consuming a
    /// request does not send input; the caller should first present its own
    /// confirmation UI and invoke ``sendLoginPassword()`` only if accepted.
    @discardableResult
    public func consumeLoginPasswordPromptRequest() -> Bool {
        guard loginPasswordPromptPending, canSendLoginPassword else {
            logger.debug(
                "Apple login prompt was not consumed: pending="
                    + "\(loginPasswordPromptPending) "
                    + "canSendPassword=\(canSendLoginPassword)")
            loginPasswordPromptPending = false
            return false
        }
        loginPasswordPromptPending = false
        logger.debug("Apple login prompt consumed by host UI")
        return true
    }

    /// Type the active connection's password, then press Return unless
    /// `pressingReturn` is false. A reported lock screen or Login Window
    /// gets a fresh field. Otherwise keep the current focus on Macs reporting
    /// session state, including lock screens detected only by Vision.
    /// Without login information, `keepingFocus` skips the usual click and
    /// clear before submitting. Type-only always preserves focus in that case.
    /// Callers should obtain confirmation before invoking this method.
    public func sendLoginPassword(
        pressingReturn: Bool = true,
        keepingFocus: Bool = false
    ) {
        guard canSendLoginPassword, let password = activeCredentials?.password else { return }
        let focusMethod = Self.loginPasswordFocus(
            pressingReturn: pressingReturn,
            keepingFocus: keepingFocus,
            state: appleLoginPromptTracker.state,
            visionDetected: appleLoginVisionDetected)
        let focusEvents: [SessionInputEvent]
        switch focusMethod {
        case .current:
            focusEvents = []
        case .keyboard:
            focusEvents = Self.lockScreenPasswordFocusInputEvents()
        case .click:
            // The click releases the left button on the wire. Keep the view in sync.
            releaseViewHeldPointerButtons()
            let focus = loginPasswordFocusPoint
            focusEvents = Self.loginPasswordFocusInputEvents(x: focus.x, y: focus.y)
        }
        logger.info(
            "Sending approved login password input: "
                + "pressReturn=\(pressingReturn) focus=\(focusMethod.rawValue)")
        lastLoginPasswordDeliveryNanos = DispatchTime.now().uptimeNanoseconds

        let events = focusEvents
            + Self.loginPasswordInputEvents(
                password: password,
                pressingReturn: pressingReturn)
        for event in events {
            switch event {
            case .key(let downFlag, let keysym):
                sendKeyEvent(downFlag: downFlag, key: keysym)
            case .pause:
                enqueueInput(event)
            case .pointer(let buttonMask, let x, let y):
                sendPointerEvent(buttonMask: buttonMask, x: x, y: y)
            case .scroll, .gesture, .magnify, .clipboard, .fileTransfer, .clipboardRequest, .appleClipboardRequest,
                 .sharedClipboard, .curtain:
                assertionFailure("Unexpected event in login password sequence")
            }
        }
    }

    enum LoginPasswordFocus: String {
        case current, keyboard, click
    }

    nonisolated static func loginPasswordFocus(
        pressingReturn: Bool,
        keepingFocus: Bool = false,
        state: AppleRemoteSessionState?,
        visionDetected: Bool = false
    ) -> LoginPasswordFocus {
        if let state {
            if state.loginWindowLockScreenActive { return .keyboard }
            if state.loginWindowActive { return .click }
            // A virtual display can clear both flags while the Mac is still locked.
            return .current
        }
        // Vision stays latched after unlock. Never use it to clear a field.
        if visionDetected { return .current }
        // Preserve the submit behavior for servers without login information.
        return pressingReturn && !keepingFocus ? .click : .current
    }

    /// On the Mac lock screen the password field is near the bottom.
    /// A center click takes focus away and can stall the following keystrokes.
    /// Backspace wakes the field without inserting text or submitting it.
    nonisolated static func lockScreenPasswordFocusInputEvents() -> [SessionInputEvent] {
        [
            .key(downFlag: true, keysym: KeyboardInputHandler.keysymBackspace),
            .key(downFlag: false, keysym: KeyboardInputHandler.keysymBackspace),
        ] + loginPasswordClearInputEvents()
    }

    /// Focus the Login Window before typing.
    nonisolated static func loginPasswordFocusInputEvents(
        x: UInt16,
        y: UInt16
    ) -> [SessionInputEvent] {
        [
            .pointer(buttonMask: 0, x: x, y: y),
            .pointer(buttonMask: 1, x: x, y: y),
            .pointer(buttonMask: 0, x: x, y: y),
        ] + loginPasswordClearInputEvents()
    }

    /// Wait for focus, then replace any previous attempt instead of appending.
    nonisolated private static func loginPasswordClearInputEvents() -> [SessionInputEvent] {
        [
            .pause(nanoseconds: 150_000_000),
            .key(downFlag: true, keysym: KeyboardInputHandler.keysymSuperL),
            .key(downFlag: true, keysym: 0x61),
            .key(downFlag: false, keysym: 0x61),
            .key(downFlag: false, keysym: KeyboardInputHandler.keysymSuperL),
            .key(downFlag: true, keysym: KeyboardInputHandler.keysymBackspace),
            .key(downFlag: false, keysym: KeyboardInputHandler.keysymBackspace),
            .pause(nanoseconds: 50_000_000),
        ]
    }

    /// Construct the exact ordered input sequence used by
    /// ``sendLoginPassword(pressingReturn:)``. Modifier releases prevent a
    /// locally held or remotely latched modifier from changing the password,
    /// while a small delay after each complete key tap gives login windows
    /// time to process secure text input without separating a key-down from
    /// its key-up.
    nonisolated static func loginPasswordInputEvents(
        password: String,
        pressingReturn: Bool = true
    ) -> [SessionInputEvent] {
        let modifierKeysyms: [UInt32] = [
            KeyboardInputHandler.keysymCapsLock,
            KeyboardInputHandler.keysymShiftL,
            KeyboardInputHandler.keysymSuperL,
            KeyboardInputHandler.keysymAltL,
            KeyboardInputHandler.keysymControlL,
            KeyboardInputHandler.keysymControlR,
            KeyboardInputHandler.keysymSuperR,
            KeyboardInputHandler.keysymAltR,
            KeyboardInputHandler.keysymShiftR,
        ]
        let interKeyDelayNanoseconds: UInt64 = 5_000_000
        var events = modifierKeysyms.map {
            SessionInputEvent.key(downFlag: false, keysym: $0)
        }

        func appendKeyTap(_ keysym: UInt32) {
            guard keysym != 0 else { return }
            events.append(.key(downFlag: true, keysym: keysym))
            events.append(.key(downFlag: false, keysym: keysym))
            events.append(.pause(nanoseconds: interKeyDelayNanoseconds))
        }

        for character in password {
            appendKeyTap(KeyboardInputHandler.keysymForCharacter(character))
        }
        if pressingReturn {
            appendKeyTap(KeyboardInputHandler.keysymReturn)
        }
        return events
    }

    func isHoldingRemoteModifier(_ modifier: VNCKeyboardModifiers) -> Bool {
        guard let keysym = heldModifierKeysym(modifier) else { return false }
        return remoteModifierHold.isHolding(keysym)
    }

    func setRemoteModifier(_ modifier: VNCKeyboardModifiers, held: Bool) {
        guard connectionState.isConnected, transportSession != nil,
              let keysym = heldModifierKeysym(modifier),
              remoteModifierHold.setHeld(held, keysym: keysym) else { return }
        sendRemoteKeyTransition(downFlag: held, key: keysym)
    }

    func releaseHeldRemoteModifiers() {
        for keysym in remoteModifierHold.releaseAll() {
            sendRemoteKeyTransition(downFlag: false, key: keysym)
        }
    }

    private func heldModifierKeysym(_ modifier: VNCKeyboardModifiers) -> UInt32? {
        let keysyms = KeyboardInputHandler.keysyms(
            for: modifier, appleModifierConvention: serverUsesAppleModifierConvention)
        return keysyms.count == 1 ? keysyms.first : nil
    }

    /// Send a key press or release event to the VNC server.
    ///
    /// - Parameters:
    ///   - downFlag: `true` for key press, `false` for key release.
    ///   - key: The X11 keysym value for the key.
    public func sendKeyEvent(downFlag: Bool, key: UInt32) {
        guard connectionState.isConnected, transportSession != nil,
              remoteModifierHold.forwardOrdinaryTransition(down: downFlag, keysym: key) else { return }
        sendRemoteKeyTransition(downFlag: downFlag, key: key)
    }

    private func sendRemoteKeyTransition(downFlag: Bool, key: UInt32) {
        guard connectionState.isConnected, transportSession != nil else { return }

        if isTraceEnabled {
            diagnostics.protocolTrace.recordSent(
                type: "KeyEvent",
                data: ClientMessage.keyEvent(downFlag: downFlag, key: key).serialize(),
                details: "key=0x\(String(key, radix: 16)) down=\(downFlag)"
            )
        }

        #if os(macOS) || targetEnvironment(macCatalyst)
        if diagnostics.clientVersion?.isApple == true {
            // Queue a baseline before key-down and the resulting snapshot after key-up.
            if downFlag { notifyClipboardObservers(.key(down: true, keysym: key)) }
            enqueueInput(.key(downFlag: downFlag, keysym: key))
            if !downFlag { notifyClipboardObservers(.key(down: false, keysym: key)) }
            return
        }
        #endif
        enqueueInput(.key(downFlag: downFlag, keysym: key))
    }

    /// Send a pointer (mouse/touch) event to the VNC server.
    ///
    /// - Parameters:
    ///   - buttonMask: Bitmask of pressed buttons (bit 0 = left, 1 = middle, 2 = right,
    ///     3 = scroll up, 4 = scroll down).
    ///   - x: The X coordinate in framebuffer pixels.
    ///   - y: The Y coordinate in framebuffer pixels.
    public func sendPointerEvent(buttonMask: UInt8, x: UInt16, y: UInt16) {
        guard connectionState.isConnected, transportSession != nil else { return }
        #if os(macOS) || targetEnvironment(macCatalyst)
        if diagnostics.clientVersion?.isApple == true {
            notifyClipboardObservers(.pointer(buttonMask: buttonMask))
        }
        #endif
        fileTransfers.observePointer(buttonMask: buttonMask, x: x, y: y)

        if isTraceEnabled {
            diagnostics.protocolTrace.recordSent(
                type: "PointerEvent",
                data: ClientMessage.pointerEvent(buttonMask: buttonMask, x: x, y: y).serialize(),
                details: "buttons=0x\(String(buttonMask, radix: 16)) pos=(\(x),\(y))"
            )
        }

        enqueueInput(.pointer(buttonMask: buttonMask, x: x, y: y))
    }

    /// Send one continuous scroll sample. Apple servers that advertise precise
    /// scrolling receive the full event; all other servers receive ordinary
    /// RFB wheel-button press/release events from the transport fallback.
    public func sendScrollEvent(_ event: AppleScrollEvent) {
        guard connectionState.isConnected, transportSession != nil else { return }

        if isTraceEnabled {
            diagnostics.protocolTrace.recordSent(
                type: "ScrollEvent",
                data: ClientMessage.appleScrollEvent(event).serialize(),
                details: "delta=(\(event.pointDeltaX),\(event.pointDeltaY)) phase=\(event.scrollPhase.rawValue) pos=(\(event.x),\(event.y))"
            )
        }

        enqueueInput(.scroll(event))
    }

    /// Send the begin/end envelope around a precise Apple scroll gesture.
    /// The transport ignores it for conventional RFB servers.
    public func sendGestureEvent(_ event: AppleGestureEvent) {
        guard connectionState.isConnected, transportSession != nil else { return }

        if isTraceEnabled {
            diagnostics.protocolTrace.recordSent(
                type: "GestureEvent",
                data: ClientMessage.appleGestureEvent(event).serialize(),
                details: "kind=\(event.kind.rawValue) source=\(event.sourceSubtype.rawValue) pos=(\(event.x),\(event.y))"
            )
        }

        enqueueInput(.gesture(event))
    }

    var supportsRemoteMagnification: Bool {
        connectionState.isConnected && AppleMagnifyEvent.isSupported(
            serverVersion: diagnostics.clientVersion, capabilities: serverCapabilities)
    }

    func sendMagnifyEvent(_ event: AppleMagnifyEvent) {
        guard supportsRemoteMagnification, event.magnification.isFinite else { return }
        if isTraceEnabled {
            diagnostics.protocolTrace.recordSent(
                type: "MagnifyEvent",
                data: ClientMessage.appleMagnifyEvent(event).serialize(),
                details: "phase=\(event.phase.rawValue) pos=(\(event.x),\(event.y))")
        }
        enqueueInput(.magnify(event))
    }

    /// Send clipboard text to the VNC server.
    ///
    /// - Parameter text: The text to place on the server's clipboard.
    public func sendClipboardText(_ text: String) {
        sendClipboard(.text(text))
    }

    /// Send clipboard content to the VNC server. Representations the server
    /// cannot receive are dropped; see ``clipboardContentSupport``.
    public func sendClipboard(_ content: VNCClipboardContent) {
        guard connectionState.isConnected, transportSession != nil else { return }

        if isTraceEnabled {
            diagnostics.protocolTrace.recordSent(
                type: "Clipboard",
                data: Data((content.plainText ?? "").utf8),
                details: content.summary
            )
        }

        pendingClipboardUploads += 1
        enqueueInput(.clipboard(content))
    }

    /// Request the current remote clipboard from a capable server.
    public func requestRemoteClipboard() {
        guard connectionState.isConnected,
              transportSession != nil,
              supportsRemoteClipboardRequest else { return }
        enqueueInput(.clipboardRequest)
    }

    /// Queue command 11 alongside input so a baseline precedes its click and
    /// a copy fetch follows its keystroke. The reply echoes this exact ID.
    func requestAppleClipboard() -> UInt32? {
        guard connectionState.isConnected, transportSession != nil,
              diagnostics.clientVersion?.isApple == true else { return nil }
        viewerClipboardRequestID = (viewerClipboardRequestID &+ 1) | AppleClipboardRequestID.viewerBit
        enqueueInput(.appleClipboardRequest(viewerClipboardRequestID))
        return viewerClipboardRequestID
    }

    /// Control Apple's server-side automatic pasteboard notifications.
    public func setRemoteSharedClipboardEnabled(_ enabled: Bool) {
        guard connectionState.isConnected,
              transportSession != nil,
              supportsRemoteSharedClipboardControl else { return }
        enqueueInput(.sharedClipboard(enabled))
    }

    /// Turn HDR on or off for the Apple virtual display, in the running session
    /// (like the HDR button of Apple's Screen Sharing). The server switches the
    /// virtual display and restarts the video stream.
    public func setVirtualDisplayHDR(_ enabled: Bool) {
        guard canRequestVirtualDisplayHDR, let transport = transportSession else {
            logger.info("Virtual display HDR \(enabled ? "on" : "off") not sent: connected="
                + "\(connectionState.isConnected) highPerformance=\(isHighPerformanceMode) "
                + "matchClient=\(configuration.displaySizingMode == .matchClient) "
                + "lowBandwidth=\(configuration.highPerformanceBandwidth == .constrained) "
                + "displayCommand=\(serverCapabilities?.supportsServerCommand(AppleServerCapabilities.displayConfigurationCommand) == true)")
            return
        }
        guard isVirtualDisplayHDREnabled != enabled else { return }
        isVirtualDisplayHDREnabled = enabled
        Task { [weak self] in
            do {
                let sent = try await transport.setVirtualDisplayHDR(enabled)
                self?.logger.info("Virtual display HDR \(enabled ? "on" : "off"): "
                    + (sent ? "display request sent" : "goes with the next display request"))
            } catch {
                // The transport dropped the request unless a newer one replaced it.
                let requested = await transport.isVirtualDisplayHDRRequested
                guard let self else { return }
                if self.transportSession === transport { self.isVirtualDisplayHDREnabled = requested }
                self.logger.warning("Virtual display HDR request failed: " + error.localizedDescription)
            }
        }
    }

    /// Curtain or uncurtain the remote Mac's own display.
    ///
    /// The note is shown on the curtained screen and is ignored when disabling.
    /// `isCurtained` does not change here — it follows the server's next
    /// DisplayInfo2, and `curtainChangeFailed` is set if that never confirms.
    public func setCurtainMode(_ enabled: Bool, message: String = "") {
        guard connectionState.isConnected,
              transportSession != nil,
              supportsCurtainMode else { return }
        curtainChangeFailed = false
        // The server only re-announces DisplayInfo2 when something changes, so
        // a request that is already satisfied would never be confirmed and
        // would raise a false privacy warning. Still send it: the note on a
        // curtained screen may differ.
        if isCurtained != enabled {
            startCurtainConfirmationWatchdog(expecting: enabled)
        }
        enqueueInput(.curtain(enabled: enabled, message: message))
    }

    /// Dismiss the failure notice after a host has presented it.
    public func acknowledgeCurtainFailure() {
        curtainChangeFailed = false
    }

    /// Apple never acknowledges the curtain command, so a request that the
    /// server declines is indistinguishable from one still in flight. Give the
    /// state change a grace period, then report the mismatch rather than
    /// leaving the toggle showing a privacy guarantee that does not hold.
    private func startCurtainConfirmationWatchdog(expecting enabled: Bool) {
        curtainConfirmationTask?.cancel()
        pendingCurtainRequest = enabled
        curtainConfirmationTask = Task { [weak self] in
            try? await Task.sleep(
                nanoseconds: Self.curtainConfirmationTimeoutNanoseconds)
            guard !Task.isCancelled, let self else { return }
            guard self.pendingCurtainRequest == enabled else { return }
            self.pendingCurtainRequest = nil
            self.curtainConfirmationTask = nil
            self.curtainChangeFailed = true
            self.logger.warning(
                "Curtain mode change to \(enabled) was not confirmed by the server")
        }
    }

    private func resetCurtainState() {
        curtainConfirmationTask?.cancel()
        curtainConfirmationTask = nil
        pendingCurtainRequest = nil
        supportsCurtainMode = false
        isCurtained = false
        curtainChangeFailed = false
    }

    private func publishServerClipboard(_ content: VNCClipboardContent) {
        if isTraceEnabled {
            diagnostics.protocolTrace.recordReceived(
                type: "ServerClipboard",
                data: Data((content.plainText ?? "").utf8),
                details: content.summary
            )
        }
        if let text = content.plainText {
            onServerClipboardText?(text)
        }
        onServerClipboardContent?(content)
    }

    func addServerClipboardObserver(
        _ observer: @escaping (ClipboardEvent) -> Void
    ) -> UUID {
        let id = UUID()
        serverClipboardObservers[id] = observer
        return id
    }

    func removeServerClipboardObserver(_ id: UUID) {
        serverClipboardObservers.removeValue(forKey: id)
    }

    func addClipboardCapabilityObserver(_ observer: @escaping () -> Void) -> UUID {
        let id = UUID()
        clipboardCapabilityObservers[id] = observer
        return id
    }

    func removeClipboardCapabilityObserver(_ id: UUID) {
        clipboardCapabilityObservers.removeValue(forKey: id)
    }

    func addConnectionStateObserver(
        _ observer: @escaping (VNCConnectionState) -> Void
    ) -> UUID {
        let id = UUID()
        connectionStateObservers[id] = observer
        return id
    }

    func removeConnectionStateObserver(_ id: UUID) {
        connectionStateObservers.removeValue(forKey: id)
    }

    private var isMatchClientEnabled: Bool {
        configuration.displaySizingMode == .matchClient
            && ProcessInfo.processInfo.environment[
                "ROOTSHELL_VNC_DISABLE_MATCH_CLIENT"] != "1"
    }

    /// The configured fixed virtual display, when Match Client is on and the
    /// codec can carry it. It needs no viewport, so a host that connects
    /// before presenting the view still gets it.
    var fixedClientDisplaySize: RemoteDisplaySize? {
        guard isMatchClientEnabled,
              let pointSize = configuration.fixedVirtualDisplayPointSize else { return nil }
        return RemoteDisplaySize.fixed(pointSize: pointSize)
    }

    /// The size a new transport requests before media setup. A fixed size
    /// needs no viewport, so it is staged even when the host connects before
    /// presenting the view.
    func stageClientDisplaySizeForConnect() -> RemoteDisplaySize? {
        guard configuration.displaySizingMode == .matchClient else { return nil }
        clientDisplaySizeRequestPending = false
        if let fixed = fixedClientDisplaySize {
            preparedClientDisplaySize = fixed
        }
        return preparedClientDisplaySize
    }

    /// The fixed size changed: request again from the last viewport, or, before
    /// any viewport, stage (and on a live session request) the fixed size alone.
    /// What cannot be sent now is sent on resume or once connected.
    private func reapplyClientDisplaySize() {
        clientDisplaySizeRequestPending = true
        if let viewport = lastClientDisplayViewport {
            updateRemoteDisplaySize(
                viewSize: viewport.viewSize,
                displayScale: viewport.displayScale)
        } else {
            // Without a viewport only a fixed size can have been staged.
            preparedClientDisplaySize = fixedClientDisplaySize
        }
        sendPendingClientDisplaySize()
    }

    private func sendPendingClientDisplaySize() {
        guard clientDisplaySizeRequestPending,
              !displaySizeUpdatesSuspended,
              connectionState.isConnected else { return }
        guard isMatchClientEnabled, let prepared = preparedClientDisplaySize else {
            clientDisplaySizeRequestPending = false
            return
        }
        requestClientDisplaySize(prepared)
    }

    /// Debounce viewport/rotation changes and request a matching remote display
    /// when the user selected Match Client. The transport capability-gates both
    /// Apple's virtual-display command and standard RFB SetDesktopSize.
    func matchingClientDisplaySize(
        viewSize: CGSize,
        displayScale _: CGFloat
    ) -> RemoteDisplaySize? {
        guard isMatchClientEnabled else { return nil }
        // A valid fixed size wins; otherwise the window (and the density of
        // the display it is mirrored to) decides.
        let size = fixedClientDisplaySize ?? RemoteDisplaySize.matching(
            viewSize: viewSize,
            pixelDensity: matchClientPixelDensity)
        if RenderCommitStats.shared != nil, let size {
            VNCLogger(category: "RenderStats").debug(
                "DISPLAYREQ pixels=\(size.pixelWidth)x\(size.pixelHeight) "
                    + "points=\(size.pointWidth)x\(size.pointHeight)")
        }
        return size
    }

    public func updateRemoteDisplaySize(
        viewSize: CGSize,
        displayScale: CGFloat
    ) {
        lastClientDisplayViewport = (viewSize, displayScale)
        if displaySizeUpdatesSuspended {
            deferredDisplaySizeUpdate = (viewSize, displayScale)
            return
        }
        guard let requested = matchingClientDisplaySize(
            viewSize: viewSize,
            displayScale: displayScale) else { return }

        // ConnectionView supplies the viewport before connecting; the remote
        // desktop view keeps it current for window changes and device rotation.
        preparedClientDisplaySize = requested
        requestClientDisplaySize(requested)
    }

    private func requestClientDisplaySize(_ requested: RemoteDisplaySize) {
        guard connectionState.isConnected,
              let transport = transportSession else { return }
        clientDisplaySizeRequestPending = false
        guard requested != lastRequestedClientDisplaySize else { return }

        if isHighPerformanceMode {
            restartAppleLoginVision(
                reason: "Match Client target changed")
        }
        lastRequestedClientDisplaySize = requested
        remoteDisplayResizeTask?.cancel()
        remoteDisplayResizeTask = Task { [weak self, weak transport] in
            do {
                try await Task.sleep(for: .milliseconds(120))
                try Task.checkCancellation()
                guard let self,
                      let transport,
                      self.transportSession === transport,
                      self.connectionState.isConnected,
                      self.configuration.displaySizingMode == .matchClient else { return }
                // The host withdrew this target (a cleared fixed size) while
                // it waited: send nothing, and let the same size be asked again.
                guard self.preparedClientDisplaySize == requested else {
                    if self.lastRequestedClientDisplaySize == requested {
                        self.lastRequestedClientDisplaySize = nil
                    }
                    return
                }
                let disposition = try await transport.requestRemoteDisplaySize(
                    pixelWidth: requested.pixelWidth,
                    pixelHeight: requested.pixelHeight,
                    pointWidth: requested.pointWidth,
                    pointHeight: requested.pointHeight)
                self.logger.info(
                    "Client-sized display \(requested.pixelWidth)x"
                        + "\(requested.pixelHeight): \(String(describing: disposition))")
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                if self.lastRequestedClientDisplaySize == requested {
                    self.lastRequestedClientDisplaySize = nil
                }
                self.logger.warning(
                    "Failed to request client-sized display: "
                        + error.localizedDescription)
            }
        }
    }

    // MARK: - Diagnostics

    /// Get diagnostic information for the current or most recent connection.
    ///
    /// - Returns: A snapshot of connection diagnostics including handshake details,
    ///   timing information, and protocol trace data.
    public func getDiagnostics() -> ConnectionDiagnostics {
        diagnostics
    }

    /// Ask the Mac to stop sending pictures, or to go on. The connection stays
    /// and input still works. False if there is no connection or the server
    /// has no way to do it. After a pause in Standard mode the picture is old
    /// until ``refreshedImage(timeout:)``. High Performance needs
    /// ``VNCConfiguration/pausesHighPerformanceMedia`` and starts a new stream
    /// afterwards. The old picture stays until the first new one. A true
    /// pause result calls for a matching resume even if the Mac kept sending
    /// video, since the viewer defers new offers and display changes.
    @discardableResult
    public func setPictureUpdatesPaused(_ paused: Bool) async -> Bool {
        guard let transport = transportSession, connectionState.isConnected else { return false }
        if isHighPerformanceMode {
            return paused ? await stopMedia(on: transport) : await resumeMedia(on: transport)
        }
        return (try? await transport.setFramebufferUpdatesPaused(paused)) ?? false
    }

    private func stopMedia(on transport: TransportSession) async -> Bool {
        // The transport cannot stop a stream that is still resuming. Reject
        // the pause before it can invalidate the shared resume result.
        if pendingMediaResume?.transport === transport { return false }
        // Submit the intent before yielding. A newer resume must be able to
        // withdraw this stop even while another control write is in flight.
        guard canStopMedia, let healthyMedia else {
            // Disabling future stops does not close an existing pause.
            return await transport.appleMediaPause == .stopped && transportSession === transport
        }
        mediaPauseSequence += 1
        let sequence = mediaPauseSequence
        isMediaPauseOpen = true
        do {
            try await transport.stopAppleMedia(generation: healthyMedia.generation, sequence: sequence)
        } catch {
            logger.info("The media stream was not stopped: \(error)")
        }
        let ignored = await transport.appleMediaIgnoredStop
        let pause = await transport.appleMediaPause
        guard transportSession === transport, sequence == mediaPauseSequence else { return false }
        isMediaPauseOpen = pause != .off
        if ignored {
            giveUpPausingMedia(reason: "the Mac kept sending")
        }
        return pause == .stopped
    }

    private func resumeMedia(on transport: TransportSession) async -> Bool {
        if let pending = pendingMediaResume, pending.transport === transport,
           pending.sequence == mediaPauseSequence {
            return await pending.task.value
        }
        mediaPauseSequence += 1
        let sequence = mediaPauseSequence
        let task = Task { [weak self] in
            do {
                let resumed = try await transport.resumeAppleMedia(sequence: sequence)
                let pause = await transport.appleMediaPause
                guard let self, self.transportSession === transport,
                      self.mediaPauseSequence == sequence else { return false }
                if pause == .off { self.isMediaPauseOpen = false }
                return resumed
            } catch {
                self?.logger.warning("Could not resume the media stream: \(error)")
                return false
            }
        }
        pendingMediaResume = (transport, sequence, task)
        let resumed = await task.value
        if pendingMediaResume?.sequence == sequence { pendingMediaResume = nil }
        return resumed
    }

    private var canStopMedia: Bool {
        configuration.pausesHighPerformanceMedia && !hasGivenUpPausingMedia
            && !isPictureInPictureActive
            && !configuration.effectiveRemoteAudioPlaybackEnabled
            && configuration.displayMode == .oneDisplay
            // A stream that does not come back needs a reconnect.
            && configuration.reconnectionPolicy.isEnabled
            && configuration.reconnectionPolicy.maximumAttempts > 0
            // Until then a watchdog expects video.
            && healthyMedia != nil && healthyMedia == currentMedia
    }

    private func giveUpPausingMedia(reason: String) {
        guard !hasGivenUpPausingMedia else { return }
        hasGivenUpPausingMedia = true
        logger.warning("Not pausing High Performance in this session again: \(reason)")
    }

    private func ownsMedia(_ media: MediaIdentity, on transport: TransportSession) -> Bool {
        transportSession === transport && videoStreamManager?.isStreamActive == true && currentMedia == media
    }

    /// Every tile decoded. UDP can arrive first, but an unanswered configuration
    /// blocks all later display changes. Give the reply the same grace as video.
    private func noteMediaGenerationHealthy(
        _ media: MediaIdentity, on transport: TransportSession, endsPause: Bool
    ) async {
        guard ownsMedia(media, on: transport) else { return }
        guard endsPause else {
            noteMediaBootstrapHealthy()
            return
        }
        let deadline = ContinuousClock.now + .seconds(Self.mediaSourceStartupGrace)
        var result = await transport.noteAppleMediaDecoded(generation: media.generation)
        while result == .awaitingAnswer {
            guard ownsMedia(media, on: transport), !Task.isCancelled else { return }
            if ContinuousClock.now >= deadline {
                giveUpPausingMedia(reason: "the Mac did not answer the resume")
                forceMediaBootstrapReconnect(reason: "no answer to the resumed media configuration")
                return
            }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard ownsMedia(media, on: transport) else { return }
            result = await transport.noteAppleMediaDecoded(generation: media.generation)
        }
        guard result == .resumed, transportSession === transport else { return }
        // Applying a queued resize can already have started the next generation.
        if currentMedia == media { noteMediaBootstrapHealthy() }
        isMediaPauseOpen = false
        lossesDuringMediaPause = 0
        logger.info("The media stream resumed")
        if await transport.appleMediaIgnoredStop {
            giveUpPausingMedia(reason: "the Mac kept sending")
        }
    }

    /// Request a fresh Standard picture. The timeout covers the request write,
    /// decoding and snapshot. On a continuously changing desktop, allow a
    /// decoded base after two seconds of waiting for refinement. Resume first
    /// because macOS does not refine the image during a pause.
    public func refreshedImage(timeout: Duration) async -> CGImage? {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        guard timeout > .zero, !Task.isCancelled,
              let transport = transportSession, connectionState.isConnected,
              !isHighPerformanceMode else { return nil }

        // A connection may suspend in send() without responding to cancellation.
        // Finish the stream at the deadline without waiting for that write to
        // drain. The transport still serializes it with any subsequent writes.
        let (images, result) = AsyncStream<CGImage>.makeStream()
        let timer = Task {
            try await clock.sleep(until: deadline)
            result.finish()
        }
        let request = Task { [weak self] in
            defer { result.finish() }
            let image = try? await transport.withRefreshedFramebuffer(until: deadline) { [weak self] in
                await self?.snapshotRefreshedFramebuffer(from: transport)
            }
            if let image { result.yield(image) }
        }
        defer {
            timer.cancel()
            request.cancel()
        }
        var iterator = images.makeAsyncIterator()
        let image = await iterator.next()
        guard !Task.isCancelled, clock.now < deadline,
              transportSession === transport, connectionState.isConnected else { return nil }
        return image
    }

    private func snapshotRefreshedFramebuffer(from transport: TransportSession) async -> CGImage? {
        guard !Task.isCancelled, transportSession === transport, let renderer,
              connectionState.isConnected, !isHighPerformanceMode else { return nil }
        // Sample the decoder directly while the transport holds the next batch.
        let region = presentedFramebufferRegion
        guard let (image, _) = await standardPipeline.pictureInPictureSnapshot(
            renderer: renderer, after: nil),
            !Task.isCancelled, transportSession === transport, self.renderer === renderer,
            connectionState.isConnected, !isHighPerformanceMode,
            presentedFramebufferRegion == region else { return nil }
        return Self.cropped(image, to: region)
    }

    /// Live traffic and decode statistics for the active connection, or nil
    /// when no transport is up. Poll while a diagnostics UI is visible; each
    /// call advances the snapshot's recent-rate window.
    public func currentStatistics() async -> VNCSessionStatistics? {
        guard let transport = transportSession else { return nil }
        let stats = await transport.statisticsSnapshot()
        guard transportSession === transport else { return nil }

        var framesSubmitted: UInt64 = 0
        var framesDecoded: UInt64 = 0
        var gaps = 0
        var droppedWhileGated = 0
        for manager in [videoStreamManager, secondaryVideoStreamManager].compactMap({ $0 }) {
            let progress = manager.decodeProgress
            framesSubmitted &+= progress.submittedFrameCount
            framesDecoded &+= progress.decoderOutputCount
            let loss = manager.lossStatsSnapshot
            gaps += loss.gapsDetected
            droppedWhileGated += loss.framesDroppedWhileGated
        }

        return VNCSessionStatistics(
            transport: stats,
            framesSubmitted: framesSubmitted,
            framesDecoded: framesDecoded,
            lossGapsDetected: gaps,
            framesDroppedWhileGated: droppedWhileGated,
            capturedAt: Date())
    }

    private func clearTransportCapabilities() {
        supportsRemoteClipboardRequest = false
        supportsRemoteSharedClipboardControl = false
        clipboardContentSupport = .plainText
        negotiatedContentEncryption = nil
        serverCapabilities = nil
        serverUsesAppleModifierConvention = false
    }

    /// Observation can close the session before the setter stores its value.
    /// In that case the pending write outlives disconnect's cleanup. Undo it
    /// and stop publishing the retired transport's remaining capabilities.
    @discardableResult
    private func publishCapability<Value: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<VNCSession, Value>,
        _ value: Value,
        from transport: TransportSession
    ) -> Bool {
        guard transportSession === transport else { return false }
        guard self[keyPath: keyPath] != value else { return true }
        self[keyPath: keyPath] = value
        guard transportSession === transport else {
            if transportSession == nil { clearTransportCapabilities() }
            return false
        }
        return true
    }

    /// ExtendedClipboard caps arrive after ServerInit, so this runs again
    /// when the transport reports them.
    private func refreshClipboardCapabilities(from transport: TransportSession) async {
        let request = await transport.supportsRemoteClipboardRequest
        let control = await transport.supportsRemoteSharedClipboardControl
        let content = await transport.clipboardContentSupport
        guard publishCapability(\.supportsRemoteClipboardRequest, request, from: transport),
              publishCapability(\.supportsRemoteSharedClipboardControl, control, from: transport),
              publishCapability(\.clipboardContentSupport, content, from: transport) else { return }
        for observer in Array(clipboardCapabilityObservers.values) {
            guard transportSession === transport else { return }
            observer()
        }
    }

    /// Populate handshake-derived diagnostics from the transport. Called on
    /// ServerInit and again when encryption facts upgrade (EncryptionInfo,
    /// media-stream start).
    private func refreshHandshakeDiagnostics(from transport: TransportSession) async {
        let handshake = await transport.handshakeInfo
        guard transportSession === transport else { return }
        diagnostics.serverVersion = handshake.serverReportedVersion
        diagnostics.clientVersion = handshake.negotiatedVersion
        diagnostics.offeredSecurityTypes = handshake.offeredSecurityTypes
        diagnostics.selectedSecurityType = handshake.selectedSecurityType
        diagnostics.contentEncryption = handshake.contentEncryption
        guard publishCapability(\.negotiatedContentEncryption, handshake.contentEncryption, from: transport),
              publishCapability(\.serverCapabilities, handshake.appleServerCapabilities, from: transport)
        else { return }
        let usesAppleModifiers = configuration.remoteSystem.usesAppleModifiers(
            isAppleProtocol: handshake.negotiatedVersion?.isApple == true,
            offeredSecurityTypes: handshake.offeredSecurityTypes)
        publishCapability(\.serverUsesAppleModifierConvention, usesAppleModifiers, from: transport)
    }

    var liveMediaDebugSnapshot: (submitted: UInt64, outputs: UInt64) {
        let progress = videoStreamManager?.decodeProgress
        return (
            progress?.submittedFrameCount ?? 0,
            progress?.decoderOutputCount ?? 0)
    }

    // MARK: - Private: Event Processing

    private func startEventProcessing(
        transport: TransportSession,
        handshakeAccepted: AsyncStream<Void>
    ) {
        eventTask = Task { [weak self] in
            for await event in transport.events {
                // ServerInit can precede the final display write. Keep the
                // handshake phases live but hold ServerInit and subsequent
                // events in wire order until the dial accepts the result.
                if case .serverInit = event {
                    var acceptance = handshakeAccepted.makeAsyncIterator()
                    guard await acceptance.next() != nil else { break }
                }
                guard let self, !Task.isCancelled,
                      self.transportSession === transport else { break }
                await self.handleSessionEvent(event, from: transport)
            }
        }
    }

    private func handleSessionEvent(
        _ event: SessionEvent,
        from transport: TransportSession
    ) async {
        switch event {
        case .stateChanged(let protocolState):
            handleStateChanged(protocolState)

        case .serverInit(let serverInit):
            await refreshClipboardCapabilities(from: transport)
            guard transportSession === transport else { return }
            await refreshHandshakeDiagnostics(from: transport)
            guard transportSession === transport else { return }
            let upload = await transport.supportsAppleFileUpload
            let download = await transport.supportsAppleFileDownload
            guard transportSession === transport else { return }
            fileTransfers.updateSupport(upload: upload, download: download)
            guard transportSession === transport else { return }
            await handleServerInit(serverInit)

        case .framebufferUpdate(let rects):
            // Returning the credit below requests the next incremental frame.
            // Keeping one update in flight prevents stale reference frames
            // from queueing while decode/presentation is busy.
            let outcome = await handleFramebufferUpdate(rects, from: transport)
            guard outcome != .retired else { return }

            do {
                // Applying a batch yields to the render queue. A reconnect can
                // replace the transport while that work is in flight, so only
                // return credit to the transport that emitted this update.
                guard transportSession === transport else { return }
                try await transport.finishFramebufferUpdate(decodedSuccessfully: outcome == .decoded)
            } catch is CancellationError {
                break
            } catch {
                logger.warning(
                    "Failed to acknowledge framebuffer update: "
                        + error.localizedDescription)
            }

        case .clipboardContent(let content):
            publishServerClipboard(content)
            notifyClipboardObservers(.content(content))

        case .appleClipboardRequestStarted(let id, let changeNotice):
            notifyClipboardObservers(.requestStarted(
                id, changeNotice: changeNotice, localUploadPending: pendingClipboardUploads > 0))
            if changeNotice { enqueueInput(.appleClipboardRequest(id)) }

        case .appleClipboardReply(let id, let content):
            if let content, !AppleClipboardRequestID.isViewerRequest(id) {
                publishServerClipboard(content)
            }
            notifyClipboardObservers(.reply(id, content))

        case .clipboardCapabilitiesChanged:
            await refreshClipboardCapabilities(from: transport)

        case .bell:
            logger.debug("Server bell")

        case .error(let error):
            handleError(error)

        case .encryptionInfo(let info):
            noteAppleServerProtocolObserved()
            logger.info("Encryption info: cipher=\(info.cipherMode) keyLen=\(info.keyLength)")
            diagnostics.encryptionMode = "Cipher mode \(info.cipherMode), key length \(info.keyLength)"
            await refreshHandshakeDiagnostics(from: transport)

        case .standardStreamEncrypted:
            await refreshHandshakeDiagnostics(from: transport)

        case .displayInfo(let info):
            noteAppleServerProtocolObserved()
            logger.info("Display info: \(info.width)x\(info.height) at (\(info.originX),\(info.originY))")
            // TransportSession emits the complete enclosing layout after all
            // per-record compatibility events. Apply geometry from that one
            // atomic snapshot so display zero cannot cause an intermediate
            // allocation before the rest of the topology arrives.

        case .appleDisplayLayout(let displays):
            noteAppleServerProtocolObserved()
            await updateRemoteDisplayRegions(displays)

        case .appleActiveDisplay(let displayID):
            await noteActiveAppleDisplay(displayID)

        case .appleRemoteSessionState(let state):
            noteAppleServerProtocolObserved()
            handleAppleRemoteSessionState(state)

        case .desktopLayout(let layout):
            await updateRemoteDisplayRegions(layout.screens)

        case .mediaStreamOffer(let offer):
            noteAppleServerProtocolObserved()
            logger.info(
                "Media stream offer: stream=\(offer.streamID) type=\(offer.messageType ?? 0) "
                    + "audioPort=\(offer.audioStreamUDPPort ?? 0) "
                    + "videoPort=\(offer.videoStream1UDPPort ?? 0) "
                    + "displays=\(offer.videoStreamDisplayCount ?? 0) "
                    + "payloadBytes=\(offer.rawPayload.count)"
            )
            await activateVideoDisplays(offeredCount: offer.videoStreamDisplayCount)
            guard transportSession === transport else { return }
            await startVideoStream(offer: offer)
            await refreshHandshakeDiagnostics(from: transport)

        case .udpDatagram(let datagram):
            routeAppleMediaRTPPacket(datagram)

        case .appleMediaRTPPacket(let packet):
            routeAppleMediaRTPPacket(packet)

        case .appleMediaUDPStarted(let localPort):
            logger.info("Apple media UDP started on local port \(localPort)")

        case .appleMediaInUse:
            // The read loop can deliver this one-shot reply before the dial
            // that started it has cleared reconnectTask. Let that dial finish
            // before asking reconnect(with:) to schedule its replacement.
            if let reconnectTask { await reconnectTask.value }
            guard !Task.isCancelled, transportSession === transport,
                  connectionState.isConnected, !intentionallyDisconnected,
                  configuration.videoQualityMode == .adaptive else { return }
            if !fallBackToStandard(reason: "High Performance is already in use on this Mac") {
                // The busy transport will never offer video. Give the user a
                // retry if we cannot start the replacement connection.
                cleanupTransport(clearCredentials: false)
                retire(transport)
                guard !intentionallyDisconnected else { return }
                connectionState = .failed(String(
                    localized: "High Performance is already in use. Try connecting in Standard mode.",
                    bundle: .module))
            }

        case .appleMediaUnavailable(let reason):
            stepDownHighPerformance(reason: reason)

        case .appleMediaControlRecord:
            break

        case .appleUploadRequest(let request):
            fileTransfers.handle(request)

        case .appleDragOutReply(let reply):
            fileTransfers.handle(reply)

        case .appleFileCopy(let message):
            fileTransfers.handle(message) { [weak transport] bytes in
                guard bytes > 0 else { return }
                Task { await transport?.acknowledgeFileTransferBytes(bytes) }
            }

        case .appleUserClosedConnection:
            // Honor the Mac immediately, even during the foreground recovery
            // window. Cancel retries and clear credentials before EOF arrives.
            logger.info("The user at the Mac disconnected this viewer")
            disconnect()

        case .appleSeparateSessionEnded:
            appleSeparateSessionEnded = true

        case .disconnected:
            // A replacement transport can fail just after ServerInit, before
            // its successful dial has finished clearing reconnectTask.
            if pendingEncryptionRefusal != nil, let reconnectTask {
                await reconnectTask.value
                guard !Task.isCancelled, transportSession === transport else { return }
            }
            handleDisconnected()
        }
    }

    private func publishConnectionPhase(_ state: RFBProtocol.ConnectionState) {
        connectionPhaseDescription = Self.phaseDescription(for: state)
        // A willSet observer can run disconnect's cleanup before this write.
        if intentionallyDisconnected { connectionPhaseDescription = nil }
    }

    private func handleStateChanged(_ protocolState: RFBProtocol.ConnectionState) {
        let newState = VNCConnectionState(from: protocolState)
        // Track the phase before the guards below: reconnect keeps the public
        // state pinned to .reconnecting while the replacement handshake
        // advances, but the overlay still wants the live phase text.
        publishConnectionPhase(protocolState)
        guard !intentionallyDisconnected, reconnectTask == nil else { return }
        // The dial task can finish before its queued handshake events drain.
        // Keep the retry visible until ServerInit commits the new connection.
        if case .reconnecting = connectionState, newState == .connecting { return }
        // TransportSession emits its operational state before the ServerInit
        // event that publishes handshake metadata and creates the framebuffer.
        // Let handleServerInit own the public connected transition so observers
        // never see a partially initialized session.
        if newState == .connected {
            return
        }
        if hasEstablishedConnection, case .failed = newState {
            return
        }
        // Only update if it represents a meaningful change
        // (internal handshake states all map to .connecting)
        if newState != connectionState {
            connectionState = newState
        }
    }

    private static func phaseDescription(
        for protocolState: RFBProtocol.ConnectionState
    ) -> String? {
        switch protocolState {
        case .connecting:
            return String(localized: "Opening connection…", bundle: .module)
        case .waitingForProtocolVersion:
            return String(localized: "Negotiating protocol…", bundle: .module)
        case .waitingForSecurityTypes:
            return String(localized: "Negotiating security…", bundle: .module)
        case .authenticating:
            return String(localized: "Authenticating…", bundle: .module)
        case .waitingForAuthResult:
            return String(localized: "Verifying credentials…", bundle: .module)
        case .waitingForServerInit:
            return String(localized: "Starting remote session…", bundle: .module)
        case .idle, .operational, .disconnecting, .disconnected, .failed:
            return nil
        }
    }

    func handleServerInit(_ serverInit: ServerInit) async {
        let transport = transportSession
        logger.info("Connected: \(serverInit.name) (\(serverInit.framebufferWidth)x\(serverInit.framebufferHeight))")

        // ServerInit allocates a new framebuffer even when a reconnect kept
        // the previous complete image on screen. Its initial-frame coverage
        // and all queued presentation work are therefore a new generation.
        invalidateStandardFramebufferPresentation()

        serverName = serverInit.name
        framebufferWidth = Int(serverInit.framebufferWidth)
        framebufferHeight = Int(serverInit.framebufferHeight)
        acceptsDeferredAppleDisplayGeometry = framebufferWidth == 0
            || framebufferHeight == 0

        // Update diagnostics
        diagnostics.serverInit = serverInit
        diagnostics.handshakeCompleteTime = Date()

        // A host can disconnect from a property observer or while the render queue
        // installs the framebuffer. Neither path should publish a late connection.
        guard transportSession === transport else { return }

        // A capture backend can finish the RFB handshake before it knows the
        // desktop geometry (KDE/PipeWire and Apple's media path both do this
        // in the wild). Retire the previous renderer, but keep the connection
        // alive until a positive DesktopSize or media geometry arrives.
        framebuffer = nil
        renderer = nil
        if framebufferWidth > 0, framebufferHeight > 0 {
            _ = await applyStandardFramebufferGeometry(
                width: serverInit.framebufferWidth,
                height: serverInit.framebufferHeight)
            guard transportSession === transport else { return }
        } else {
            logger.warning(
                "ServerInit has deferred framebuffer geometry "
                    + "\(framebufferWidth)x\(framebufferHeight); waiting for resize")
        }

        lastError = nil
        // Clearing a previous attempt's error can synchronously close the retry.
        guard transportSession === transport else { return }
        hasEstablishedConnection = true
        connectionState = .connected
        guard transportSession === transport, connectionState.isConnected else { return }
        // A fixed size changed after the transport staged its request.
        sendPendingClientDisplaySize()
    }

    /// A zero-sized ServerInit makes Apple's display layout authoritative for
    /// classic topology changes until DesktopSize, requested virtual geometry,
    /// or codec geometry provides a stronger source.
    private func installDeferredFramebufferFromRemoteDisplayLayoutIfPossible() async {
        guard acceptsDeferredAppleDisplayGeometry,
              configuration.displaySizingMode != .matchClient,
              let union = normalizedSelectedDisplayRegion(
                remoteDisplayRegions,
                displayCount: remoteDisplayRegions.count) else { return }
        let width = Int(union.width)
        let height = Int(union.height)
        guard width > 0, height > 0,
              width <= Int(UInt16.max), height <= Int(UInt16.max) else { return }
        await applyDesktopResizeMetadata(
            width: UInt16(width),
            height: UInt16(height))
    }

    func updateRemoteDisplayRegions(_ screens: [RFBScreenLayout]) async {
        guard !screens.isEmpty else { return }
        remoteDisplayRegionByID.removeAll(keepingCapacity: true)
        remoteDisplayRegionOrder = screens.map(\.id)
        remoteDisplayRegions = screens.map {
            let region = CGRect(
                x: Int($0.x), y: Int($0.y),
                width: Int($0.width), height: Int($0.height))
            remoteDisplayRegionByID[$0.id] = region
            return region
        }
        await installDeferredFramebufferFromRemoteDisplayLayoutIfPossible()
        standardPipeline.updateDisplayRegions(remoteDisplayRegions)
        standardFramebufferRenderer.setCropRegion(presentedFramebufferRegion)
        applyDiscoveredRemoteMediaGeometry()
    }

    func updateRemoteDisplayRegions(
        _ displays: [AppleDisplayInfo]
    ) async {
        guard !displays.isEmpty else { return }
        remoteDisplayRegionByID.removeAll(keepingCapacity: true)
        remoteDisplayRegionOrder = displays.map(\.displayIndex)
        // A one-display session presents the leading region, so
        // the chosen display goes first.
        appleDisplayLayout = displays.filter { $0.width > 0 && $0.height > 0 }
        var ordered = displays
        if configuration.displayCount == 1,
           let chosen = ordered.firstIndex(where: {
               $0.displayIndex == shownAppleDisplayID
           }) {
            ordered.insert(ordered.remove(at: chosen), at: 0)
        }
        remoteDisplayRegions = ordered.compactMap { display in
            guard display.width > 0, display.height > 0 else { return nil }
            let region = CGRect(
                x: Int(display.originX),
                y: Int(display.originY),
                width: Int(display.width),
                height: Int(display.height))
            remoteDisplayRegionByID[display.displayIndex] = region
            return region
        }
        await installDeferredFramebufferFromRemoteDisplayLayoutIfPossible()
        standardPipeline.updateDisplayRegions(remoteDisplayRegions)
        standardFramebufferRenderer.setCropRegion(presentedFramebufferRegion)
        applyDiscoveredRemoteMediaGeometry()
        await applyTwoVirtualDisplayLayout()
    }

    /// Two virtual displays take their sizes from the Mac's layout. Either one
    /// can change in the Mac's System Settings, and a tiled stream does not
    /// report its new size, so the layout sets the canvas and both renderers.
    /// Returns false when the session does not show two virtual displays yet.
    @discardableResult
    private func applyTwoVirtualDisplayLayout() async -> Bool {
        guard isHighPerformanceMode, let pair = twoVirtualDisplayRegions else { return false }
        let canvas = pair[0].union(pair[1])
        await applyDesktopResizeMetadata(
            width: UInt16(clamping: Int(canvas.width)),
            height: UInt16(clamping: Int(canvas.height)),
            mediaDisplaySizeOverride: (
                width: Int(pair[0].width),
                height: Int(pair[0].height)))
        return true
    }

    /// ServerInit is the full physical desktop union, while Apple's media
    /// receiver targets the selected single or combined topology. Apply
    /// DisplayInfo as soon as it arrives so the band compositor and input
    /// aspect use the receiver's real geometry on first connections as well as
    /// reconnects.
    private func applyDiscoveredRemoteMediaGeometry() {
        guard isHighPerformanceMode,
              configuration.displaySizingMode == .remoteDisplay,
              let manager = videoStreamManager,
              !remoteDisplayRegions.isEmpty else { return }

        let selectedCount = min(
            max(1, presentedDisplayCount),
            remoteDisplayRegions.count)
        guard let first = remoteDisplayRegions.first else { return }
        let selected = remoteDisplayRegions.prefix(selectedCount)
            .dropFirst()
            .reduce(first) { $0.union($1) }
        let width = Int(selected.width)
        let height = Int(selected.height)
        guard width > 0, height > 0 else { return }

        videoBandRenderer.setScreenSize(width: width, height: height)
        let queue = mediaQueue
        queue.async {
            manager.updateFrameGeometry(width: width, height: height)
        }
    }

    /// Selected framebuffer rectangle in the server's normalized desktop
    /// coordinates. Nil means the server has not described its monitor layout.
    var presentedFramebufferRegion: CGRect? {
        // Match Client replaces the physical monitor topology with equal-sized
        // virtual displays. DisplayInfo from the pre-reconfiguration desktop
        // can remain in flight, so its rectangles are not authoritative here.
        guard !(isHighPerformanceMode
                && configuration.displaySizingMode == .matchClient) else {
            return nil
        }
        return normalizedSelectedDisplayRegion(
            remoteDisplayRegions,
            displayCount: presentedDisplayCount,
            framebufferSize: CGSize(
                width: framebufferWidth,
                height: framebufferHeight))
    }

    /// A High Performance session that shows one physical display. The session
    /// chose it with SetDisplay, so the server takes pointer positions from the
    /// top left of that display. The framebuffer can still have the size of the
    /// whole desktop: only a Standard session adopts the size of the display.
    private var pointerIsRelativeToDisplay: Bool {
        isHighPerformanceMode
            && configuration.displaySizingMode != .matchClient
            && presentedDisplayCount == 1
    }

    /// What a pointer position in the presented picture needs added before it
    /// is sent.
    var presentedInputOrigin: CGPoint {
        pointerIsRelativeToDisplay ? .zero : presentedFramebufferRegion?.origin ?? .zero
    }

    /// Where the click for the Login Window's password field goes.
    var loginPasswordFocusPoint: (x: UInt16, y: UInt16) {
        // The middle of two displays is the edge between them.
        if let first = twoVirtualDisplayRegions?.first {
            return (UInt16(clamping: Int(first.midX)), UInt16(clamping: Int(first.midY)))
        }
        let size = pointerIsRelativeToDisplay
            ? presentedFramebufferSize
            : CGSize(width: framebufferWidth, height: framebufferHeight)
        return (UInt16(clamping: Int(size.width) / 2), UInt16(clamping: Int(size.height) / 2))
    }

    var presentedFramebufferSize: CGSize {
        // The framebuffer can still have the size of the desktop before the
        // two displays.
        if let pair = twoVirtualDisplayRegions {
            return pair[0].union(pair[1]).size
        }
        return presentedFramebufferRegion?.size ?? CGSize(
            width: framebufferWidth,
            height: framebufferHeight)
    }

    /// The regions of the two virtual displays as the Mac announced them, moved
    /// so that their union starts at zero. Nil unless the session shows two
    /// virtual displays whose regions are known.
    private var twoVirtualDisplayRegions: [CGRect]? {
        guard configuration.displayMode == .twoVirtualDisplays,
              max(1, activeVideoDisplayCount) == 2,
              remoteDisplayRegions.count >= 2 else { return nil }
        let pair = Array(remoteDisplayRegions.prefix(2))
        let union = pair[0].union(pair[1])
        return pair.map { $0.offsetBy(dx: -union.minX, dy: -union.minY) }
    }

    /// The pixel sizes of two virtual displays: the Mac's, never the window's.
    /// Before the Mac announces them, the size the transport asked for.
    private func twoVirtualDisplaySizes(
        from transport: TransportSession?
    ) async -> [(width: Int, height: Int)]? {
        if let pair = twoVirtualDisplayRegions {
            return pair.map { (Int($0.width), Int($0.height)) }
        }
        return await transport?.twoVirtualDisplayPixelSizes
    }

    var presentedVideoDisplayRegions: [CGRect] {
        let count = max(1, activeVideoDisplayCount)
        // Equal halves of the framebuffer only while the sizes are not known yet.
        if let pair = twoVirtualDisplayRegions {
            return pair
        }
        if configuration.displaySizingMode != .matchClient,
           remoteDisplayRegions.count >= count {
            if count == 1,
               presentedDisplayCount > 1,
               remoteDisplayRegions.count >= presentedDisplayCount {
                // Apple's physical "All Displays" mode is one HEVC stream
                // whose format is the union of the selected monitor regions.
                // Present that stream once at the composite aspect ratio.
                let selected = Array(
                    remoteDisplayRegions.prefix(presentedDisplayCount))
                guard let first = selected.first else { return [] }
                let union = selected.dropFirst().reduce(first) { $0.union($1) }
                return [CGRect(origin: .zero, size: union.size)]
            }
            let selected = Array(remoteDisplayRegions.prefix(count))
            guard let first = selected.first else { return [] }
            let union = selected.dropFirst().reduce(first) { $0.union($1) }
            return selected.map { $0.offsetBy(dx: -union.minX, dy: -union.minY) }
        }

        let totalWidth = max(1, framebufferWidth)
        let width = CGFloat(totalWidth) / CGFloat(count)
        let height = CGFloat(max(1, framebufferHeight))
        return (0..<count).map {
            CGRect(x: CGFloat($0) * width, y: 0, width: width, height: height)
        }
    }

    /// The region of video display `index` in ``presentedVideoDisplayRegions``,
    /// when the session shows more than one display; otherwise nil.
    func presentedVideoDisplayRegion(at index: Int) -> CGRect? {
        guard isHighPerformanceMode else { return nil }
        let regions = presentedVideoDisplayRegions
        guard regions.count > 1, regions.indices.contains(index) else { return nil }
        return regions[index]
    }

    private enum FramebufferBatchOutcome {
        case decoded, failed, deferred, retired
    }

    private func handleFramebufferUpdate(
        _ rects: [(FramebufferRect, Data)],
        from transport: TransportSession
    ) async -> FramebufferBatchOutcome {
        guard transportSession === transport else { return .retired }

        for (rect, data) in rects {
            if isTraceEnabled {
                diagnostics.protocolTrace.recordReceived(
                    type: "FramebufferUpdate",
                    data: data,
                    details: "encoding=\(rect.encoding) rect=(\(rect.x),\(rect.y) \(rect.width)x\(rect.height))"
                )
            }

            if (rect.encoding == .desktopSize
                    || rect.encoding == .extendedDesktopSize),
               !rect.isSuccessfulDesktopResize {
                logger.warning(
                    "Ignoring rejected/invalid desktop resize status=\(rect.y) "
                        + "size=\(rect.width)x\(rect.height)")
            }
        }

        let announcedResize = rects.last(where: {
            $0.0.isSuccessfulDesktopResize
        })?.0
        if let resize = announcedResize {
            acceptsDeferredAppleDisplayGeometry = false
            // Publish the authoritative dimensions and install through the
            // same metadata path before initial-frame tracking sees this
            // batch. FramebufferRenderer's same-size resize is a locked no-op.
            if renderer == nil {
                await applyDesktopResizeMetadata(
                    width: resize.width,
                    height: resize.height)
            }
        }

        guard let renderer else {
            do {
                try deferFramebufferRectsUntilGeometry(rects)
                return .deferred
            } catch let error as VNCProtocolError {
                await transport.terminateFromSessionConsumer(
                    error,
                    origin: "pre-geometry-framebuffer-buffer")
                return .retired
            } catch {
                let protocolError = VNCProtocolError.protocolViolation(
                    error.localizedDescription)
                await transport.terminateFromSessionConsumer(
                    protocolError,
                    origin: "pre-geometry-framebuffer-buffer")
                return .retired
            }
        }
        let renderRects: [(FramebufferRect, Data)]
        if deferredFramebufferRects.isEmpty {
            renderRects = rects
        } else {
            renderRects = deferredFramebufferRects + rects
            deferredFramebufferRects.removeAll(keepingCapacity: true)
            deferredFramebufferBytes = 0
            syncStandardPipelineConfiguration()
        }
        let presentationGeneration = framebufferPresentationGeneration
        let displaySuspended = suspendsDisplayPresentation
            || VNCPresentationPolicy.isPresentationProhibited()
        let outcome = await standardPipeline.processAsyncStreamBatch(
            renderRects,
            generation: presentationGeneration,
            renderer: renderer,
            transport: transport,
            displaySuspended: displaySuspended)

        // The old renderer must finish its serial codec work, but a transport
        // replacement while it ran retires every observable result from it.
        guard transportSession === transport,
              framebufferPresentationGeneration == presentationGeneration,
              self.renderer === renderer else {
            return .retired
        }

        if let slowLog = outcome.slowRenderDiagnostic {
            logger.info("\(slowLog)")
        }
        for issue in outcome.issues {
            logger.warning("\(issue)")
        }
        if let width = outcome.resizedWidth,
           let height = outcome.resizedHeight {
            await applyServerDesktopSize(
                width: width, height: height,
                requestGeneration: announcedResize?.virtualDisplayRequestGeneration)
        }
        // Delivery-time recheck: drain through the exact same coalescing
        // handoff slot as direct deliveries so path switches always present
        // only the newest frame in strict decode order.
        let presentationBlocked = suspendsDisplayPresentation
            || VNCPresentationPolicy.isPresentationProhibited()
        if outcome.hasPendingSurface {
            drainPendingStandardSurface()
        } else if outcome.shouldScheduleTrailing, !presentationBlocked {
            scheduleTrailingSnapshot(interval: outcome.trailingDelayNanoseconds)
        }
        applyCursorUpdate(outcome.cursorUpdate)
        return outcome.issues.isEmpty ? .decoded : .failed
    }

    private func deferFramebufferRectsUntilGeometry(
        _ rects: [(FramebufferRect, Data)]
    ) throws {
        guard rects.count <= Self.maximumDeferredFramebufferRects
                - deferredFramebufferRects.count else {
            throw VNCProtocolError.protocolViolation(
                "Pre-geometry framebuffer backlog exceeded "
                    + "\(Self.maximumDeferredFramebufferRects) rectangles; "
                    + "terminating to preserve persistent compression state")
        }

        var resultingBytes = deferredFramebufferBytes
        for entry in rects {
            let (bytes, entryOverflow) = FramebufferRect.wireSize
                .addingReportingOverflow(entry.1.count)
            let (nextBytes, totalOverflow) = resultingBytes
                .addingReportingOverflow(bytes)
            guard !entryOverflow, !totalOverflow,
                  nextBytes <= Self.maximumDeferredFramebufferBytes else {
                throw VNCProtocolError.protocolViolation(
                    "Pre-geometry framebuffer backlog exceeded "
                        + "\(Self.maximumDeferredFramebufferBytes) bytes; "
                        + "terminating to preserve persistent compression state")
            }
            resultingBytes = nextBytes
        }
        deferredFramebufferRects.append(contentsOf: rects)
        deferredFramebufferBytes = resultingBytes
        if !rects.isEmpty {
            logger.debug(
                "Deferred \(deferredFramebufferRects.count) framebuffer rectangles "
                    + "until positive geometry arrives")
        }
    }

    /// A framebuffer batch can be overtaken by any number of display
    /// requests. A current resize must stand even before its new video arrives.
    func applyServerDesktopSize(
        width: UInt16, height: UInt16, requestGeneration: UInt64? = nil
    ) async {
        let singleVirtualDisplay = isHighPerformanceMode && activeVideoDisplayCount == 1
            && configuration.displaySizingMode == .matchClient
        if singleVirtualDisplay, let requestGeneration {
            let latest = latestVirtualDisplaySize
            if let latest, requestGeneration < latest.generation {
                // The lossless renderer already processed the obsolete DesktopSize.
                await applyDesktopResizeMetadata(width: latest.width, height: latest.height)
                return
            }
            if requestGeneration > 0, width > 0, height > 0 {
                // A reply can beat the send completion. Fence both repeated
                // parameter sets and callbacks already queued on this actor
                // before yielding to the framebuffer renderer.
                let active = transportSession?.activeVirtualDisplayRequest
                let target: UInt64
                if let active, active.generation == requestGeneration {
                    target = active.mediaGeneration
                } else if let latest, latest.generation == requestGeneration {
                    target = latest.mediaGeneration
                } else {
                    target = (videoStreamManager?.currentMediaGeneration ?? 0) + 1
                }
                confirmedDisplaySize = (requestGeneration, width, height, target)
                videoStreamManager?.expectVirtualDisplay(
                    width: Int(width), height: Int(height), mediaGeneration: target, confirmed: true)
                acceptsDeferredAppleDisplayGeometry = false
                // The Mac may keep the previous canvas even though the
                // transport has already installed a new decoder target.
                await applyDesktopResizeMetadata(
                    width: width, height: height,
                    mediaDisplaySizeOverride: (Int(width), Int(height)),
                    resizeExistingRenderer: false)
                return
            }
        }
        await applyDesktopResizeMetadata(
            width: width, height: height, resizeExistingRenderer: false)
        guard singleVirtualDisplay, let requestGeneration, requestGeneration == 0,
              latestVirtualDisplaySize == nil,
              let manager = videoStreamManager else { return }
        // Read after the queued frame update, but defer all mutations until
        // the request, stream and media generations have been checked.
        let geometry = await withCheckedContinuation { continuation in
            mediaQueue.async { continuation.resume(returning: manager.codedFrameGeometry) }
        }
        if let geometry {
            await applyReplayedGeometry(geometry, from: manager, requestGeneration: requestGeneration)
        }
    }

    func applyReplayedGeometry(
        _ geometry: VideoFrameGeometry, from manager: VideoStreamManager, requestGeneration: UInt64
    ) async {
        guard (latestVirtualDisplaySize?.generation ?? 0) == requestGeneration,
              manager.codedFrameGeometry == geometry,
              geometry.width != framebufferWidth || geometry.height != framebufferHeight else { return }
        await applyMediaStreamGeometry(geometry, from: manager)
    }

    /// Apply one live geometry transition to every consumer of framebuffer
    /// dimensions. The media stream remains connected; new SPS/PPS parameter
    /// sets reconfigure the public VideoToolbox session when they arrive.
    private func applyDesktopResizeMetadata(
        width: UInt16,
        height: UInt16,
        mediaDisplaySizeOverride: (width: Int, height: Int)? = nil,
        resizeExistingRenderer: Bool = true
    ) async {
        let newWidth = Int(width)
        let newHeight = Int(height)
        guard newWidth > 0, newHeight > 0 else { return }
        guard let geometryChanged = await applyStandardFramebufferGeometry(
            width: width,
            height: height,
            resizeExistingRenderer: resizeExistingRenderer) else { return }
        guard geometryChanged || mediaDisplaySizeOverride != nil else { return }
        let twoDisplaySizes = configuration.displayCount > 1
            ? await twoVirtualDisplaySizes(from: transportSession) : nil

        func mediaDisplaySize(at index: Int) -> (width: Int, height: Int) {
            if let twoDisplaySizes, twoDisplaySizes.indices.contains(index) {
                return twoDisplaySizes[index]
            }
            if let mediaDisplaySizeOverride {
                return mediaDisplaySizeOverride
            }
            if isHighPerformanceMode,
               configuration.displaySizingMode != .matchClient,
               remoteDisplayRegions.indices.contains(index) {
                if index == 0,
                   activeVideoDisplayCount == 1,
                   presentedDisplayCount > 1,
                   remoteDisplayRegions.count >= presentedDisplayCount {
                    let selected = remoteDisplayRegions.prefix(
                        presentedDisplayCount)
                    if let first = selected.first {
                        let union = selected.dropFirst().reduce(first) {
                            $0.union($1)
                        }
                        return (Int(union.width), Int(union.height))
                    }
                }
                let region = remoteDisplayRegions[index]
                return (Int(region.width), Int(region.height))
            }
            let width = activeVideoDisplayCount > 1
                ? newWidth / activeVideoDisplayCount
                : newWidth
            return (width, newHeight)
        }
        let primarySize = mediaDisplaySize(at: 0)
        videoBandRenderer.setScreenSize(
            width: primarySize.width,
            height: primarySize.height)
        if activeVideoDisplayCount > 1 {
            let secondarySize = mediaDisplaySize(at: 1)
            secondaryVideoBandRenderer.setScreenSize(
                width: secondarySize.width,
                height: secondarySize.height)
        }

        if let manager = videoStreamManager {
            let secondaryManager = secondaryVideoStreamManager
            let secondarySize = mediaDisplaySize(at: 1)
            mediaQueue.async {
                manager.updateFrameGeometry(
                    width: primarySize.width,
                    height: primarySize.height)
                secondaryManager?.updateFrameGeometry(
                    width: secondarySize.width,
                    height: secondarySize.height)
            }
        }
    }

    /// Keep the lossless framebuffer used for standard pixels, DCT control
    /// state, and cursor decoding synchronized without changing video decoder
    /// geometry. The physical All Displays media path needs this separation:
    /// its framebuffer is the display union while its codec raster may not be.
    /// Returns nil if superseded while the render queue was busy. Even a
    /// media size override must stop in that case, unlike a same-size update.
    @discardableResult
    private func applyStandardFramebufferGeometry(
        width: UInt16,
        height: UInt16,
        resizeExistingRenderer: Bool = true
    ) async -> Bool? {
        let newWidth = Int(width)
        let newHeight = Int(height)
        guard newWidth > 0, newHeight > 0,
              FramebufferSizeLimit.allows(width: newWidth, height: newHeight) else { return false }
        let geometryChanged = newWidth != framebufferWidth
            || newHeight != framebufferHeight

        standardFramebufferGeometrySequence &+= 1
        let sequence = standardFramebufferGeometrySequence
        let presentationGeneration = framebufferPresentationGeneration
        let existingRenderer = renderer
        // Must match what the transport sent in SetPixelFormat — decoding
        // with the server's pre-negotiation format would corrupt every rect.
        let pixelFormat = configuration.effectivePixelFormat
        let installation: (Framebuffer, FramebufferRenderer)?
        if let existingRenderer, !resizeExistingRenderer {
            // The batch that announced this resize already applied
            // `handleDesktopResize` in wire order on `framebufferRenderQueue`.
            // Do not re-enqueue a delayed resize that could truncate a newer
            // frame after rapid shrink/grow transitions.
            _ = existingRenderer
            installation = nil
        } else {
            installation = await withCheckedContinuation { continuation in
                framebufferRenderQueue.async {
                    if let existingRenderer {
                        existingRenderer.handleDesktopResize(
                            width: width,
                            height: height)
                        continuation.resume(returning: nil)
                    } else {
                        let framebuffer = Framebuffer(
                            width: newWidth,
                            height: newHeight,
                            pixelFormat: pixelFormat)
                        continuation.resume(returning: (
                            framebuffer,
                            FramebufferRenderer(
                                framebuffer: framebuffer,
                                pixelFormat: pixelFormat)))
                    }
                }
            }
        }
        guard sequence == standardFramebufferGeometrySequence,
              presentationGeneration == framebufferPresentationGeneration else {
            return nil
        }
        if let installation {
            guard renderer == nil else { return nil }
            framebuffer = installation.0
            renderer = installation.1
            logger.info("Installed framebuffer at \(newWidth)x\(newHeight)")
        } else {
            guard renderer === existingRenderer else { return nil }
        }
        if geometryChanged {
            logger.info(
                "Applying desktop resize \(framebufferWidth)x\(framebufferHeight) "
                    + "-> \(newWidth)x\(newHeight)")
            framebufferWidth = newWidth
            framebufferHeight = newHeight
            standardFramebufferRenderer.setCropRegion(presentedFramebufferRegion)
        }
        syncStandardPipelineConfiguration()
        return geometryChanged
    }

    func applyRequestedRemoteDisplayGeometry(_ requested: RemoteDisplaySize) async {
        let nextMedia = (videoStreamManager?.currentMediaGeneration ?? 0) + 1
        await applyRequestedRemoteDisplayGeometry(
            width: requested.pixelWidth, height: requested.pixelHeight,
            request: ((appliedDisplayRequest?.generation ?? 0) + 1,
                      requested.pixelWidth, requested.pixelHeight, nextMedia))
    }

    private func applyRequestedRemoteDisplayGeometry(
        width: UInt16, height: UInt16, request: TransportSession.VirtualDisplayRequest?
    ) async {
        if let request {
            guard request.generation > (appliedDisplayRequest?.generation ?? 0),
                  request.generation >= (latestVirtualDisplaySize?.generation ?? 0) else { return }
            appliedDisplayRequest = request
            if confirmedDisplaySize?.generation == request.generation { return }
            videoStreamManager?.expectVirtualDisplay(
                width: Int(width), height: Int(height), mediaGeneration: request.mediaGeneration)
        }
        acceptsDeferredAppleDisplayGeometry = false
        await applyDesktopResizeMetadata(width: width, height: height)
    }

    /// Apply the full-frame dimensions carried by the one-tile HEVC format.
    /// Apple's resize path can renegotiate AVC without emitting DesktopSize,
    /// so the public codec format is authoritative for both display layout and
    /// input-coordinate bounds in high-performance mode.
    private func applyMediaStreamGeometry(
        _ geometry: VideoFrameGeometry,
        from manager: VideoStreamManager
    ) async {
        guard videoStreamManager === manager else { return }
        // The manager is reused across stream offers and its media generation
        // restarts at 1 each time, so a retired stream's update has to be
        // recognized by the stream generation it carries.
        guard geometry.streamGeneration == nil
                || geometry.streamGeneration == manager.decodeProgress.streamGeneration
        else { return }
        guard manager.currentMediaGeneration == geometry.mediaGeneration else { return }
        guard geometry.mediaGeneration >= appliedMediaGeometryGeneration else { return }
        guard geometry.width > 0, geometry.height > 0,
              geometry.width <= Int(UInt16.max),
              geometry.height <= Int(UInt16.max) else { return }

        appliedMediaGeometryGeneration = geometry.mediaGeneration
        await applyAcceptedMediaStreamGeometry(geometry)
    }

    func applyAcceptedMediaStreamGeometry(_ codedGeometry: VideoFrameGeometry) async {
        // A notification already queued before the display write can arrive
        // while its old stream is still active. The replacement's media
        // generation is the earliest format that can describe the new canvas.
        if let request = latestVirtualDisplaySize,
           codedGeometry.mediaGeneration < request.mediaGeneration { return }
        let geometry = unpaddedMediaGeometry(codedGeometry)
        guard geometry.width > 0, geometry.height > 0,
              geometry.width <= Int(UInt16.max),
              geometry.height <= Int(UInt16.max) else { return }
        acceptsDeferredAppleDisplayGeometry = false
        if await applyTwoVirtualDisplayLayout() { return }
        if configuration.displaySizingMode != .matchClient,
           presentedDisplayCount > 1,
           remoteDisplayRegions.count >= presentedDisplayCount {
            // In Apple's physical All Displays mode the codec raster can stay
            // at the primary encoder size. ScreenConfiguration is the native
            // authority for the combined canvas and pointer coordinates.
            guard let union = normalizedSelectedDisplayRegion(
                remoteDisplayRegions,
                displayCount: presentedDisplayCount) else { return }
            let width = Int(union.width)
            let height = Int(union.height)
            guard width > 0, height > 0,
                  width <= Int(UInt16.max), height <= Int(UInt16.max) else { return }
            videoBandRenderer.setScreenSize(width: width, height: height)
            await applyStandardFramebufferGeometry(
                width: UInt16(width),
                height: UInt16(height))
            return
        }
        videoBandRenderer.setScreenSize(
            width: geometry.width,
            height: geometry.height)

        // A physical multi-display session can contain unequal monitors. Its
        // server layout remains authoritative for the aggregate canvas; the
        // primary stream's format only describes display zero.
        guard activeVideoDisplayCount == 1
                || configuration.displaySizingMode == .matchClient else {
            return
        }
        let aggregateWidth = geometry.width * activeVideoDisplayCount
        guard aggregateWidth <= Int(UInt16.max) else { return }

        logger.info(
            "Applying HEVC media geometry \(aggregateWidth)x\(geometry.height) "
                + "generation=\(geometry.mediaGeneration)")
        await applyDesktopResizeMetadata(
            width: UInt16(aggregateWidth),
            height: UInt16(geometry.height),
            mediaDisplaySizeOverride: (
                width: geometry.width,
                height: geometry.height))
    }

    /// Low Bandwidth (mode 5) centers the screen in a picture padded up to a
    /// 16-point multiple. Layout, input bounds, and committed frames take the
    /// real size: the one requested for Match Client, or the reported display.
    private func unpaddedMediaGeometry(_ geometry: VideoFrameGeometry) -> VideoFrameGeometry {
        guard configuration.highPerformanceBandwidth == .constrained else { return geometry }
        var candidates: [(width: Int, height: Int)] = []
        if let requested = lastRequestedClientDisplaySize ?? preparedClientDisplaySize {
            candidates.append((Int(requested.pixelWidth), Int(requested.pixelHeight)))
        }
        if let display = remoteDisplayRegions.first {
            candidates.append((Int(display.width), Int(display.height)))
        }
        for size in candidates {
            let padWidth = geometry.width - size.width
            let padHeight = geometry.height - size.height
            guard (0..<32).contains(padWidth), (0..<32).contains(padHeight),
                  padWidth + padHeight > 0 else { continue }
            return VideoFrameGeometry(
                width: size.width,
                height: size.height,
                mediaGeneration: geometry.mediaGeneration,
                streamGeneration: geometry.streamGeneration)
        }
        return geometry
    }

    private func handleError(_ error: VNCProtocolError) {
        logger.error("Protocol error: \(error.localizedDescription)")
        if error.isEncryptionRefusal {
            // TCP and media teardown can suspend before .disconnected.
            // Stop watchdogs and quality fallback from replacing this dial.
            pendingEncryptionRefusal = error
            automaticRecoveryDeclined = true
            if connectionState.isConnected { connectionState = .disconnecting }
        }
        lastError = error
        diagnostics.lastError = error
    }

    private func handleDisconnected() {
        logger.info("Disconnected")
        let separateSessionEnded = appleSeparateSessionEnded
        appleSeparateSessionEnded = false
        let refusal = pendingEncryptionRefusal
        pendingEncryptionRefusal = nil
        let wasMediaPauseOpen = isMediaPauseOpen
        cleanupTransport(clearCredentials: intentionallyDisconnected)

        // A manual configuration restart or media-bootstrap recovery already
        // owns the replacement attempt. Do not publish `.disconnected` (which
        // host apps interpret as an intentional close) or enqueue a duplicate
        // reconnect when the retired transport reports its shutdown.
        if reconnectTask != nil { return }

        // A refusal is a failure even when automatic recovery is disabled.
        if !intentionallyDisconnected, let refusal {
            connectionState = .failed(refusal.localizedDescription)
            return
        }

        guard !intentionallyDisconnected,
              hasEstablishedConnection,
              activeCredentials != nil,
              configuration.reconnectionPolicy.isEnabled,
              configuration.reconnectionPolicy.maximumAttempts > 0 else {
            connectionState = .disconnected
            return
        }

        // A loss surfacing right after a foreground edge is the suspended
        // socket being noticed, not a network fault. Sleeping out the backoff
        // before redialing a server that was never unreachable just adds a
        // second of dead time to every app switch.
        #if canImport(UIKit)
        if consumeSuspensionResumeWindow() {
            // Uncounted for the same reason as the resume dial above: this
            // socket was reclaimed by iOS while the app was not running, so
            // charging the redial to the recovery budget would spend it on a
            // failure the network had no part in.
            scheduleReconnect(
                immediate: true,
                freeLeadingAttempt: true,
                cause: "app resumed; the suspended session's socket was reclaimed")
            return
        }
        let isSuspensionLoss = mediaWasBackgrounded
        #else
        let isSuspensionLoss = false
        #endif

        // A pause that costs the connection would cost the next one too.
        if wasMediaPauseOpen, !isSuspensionLoss {
            lossesDuringMediaPause += 1
            if lossesDuringMediaPause >= 2 {
                giveUpPausingMedia(reason: "two connections in a row were lost")
            }
        }

        if separateSessionEnded {
            logger.info("The separate session ended on the Mac; not reconnecting")
            automaticRecoveryDeclined = true
            connectionState = .disconnected
            return
        }

        scheduleReconnect()
    }

    // MARK: - Private: Helpers

    private func cleanupTransport(clearCredentials: Bool) {
        eventTask?.cancel()
        eventTask = nil
        remoteDisplayResizeTask?.cancel()
        remoteDisplayResizeTask = nil
        lastRequestedClientDisplaySize = nil
        invalidateInputQueue()
        fileTransfers.transportDidEnd()
        transportSession = nil
        isMediaPauseOpen = false
        healthyMedia = nil
        invalidateStandardFramebufferPresentation()
        if clearCredentials {
            activeCredentials = nil
        }
        // An automatic reconnect (credentials retained) tears the transport
        // down mid-bootstrap; the user's approved password send must outlive
        // it or a tap during bootstrap silently evaporates.
        resetAppleLoginPromptState(
            preserveDeliveryDebounce: !clearCredentials)

        // These values describe the retired transport's negotiated media and
        // display topology. Keeping them across a configuration reconnect can
        // leave SwiftUI rendering the High Performance video path after the
        // replacement connection has negotiated Standard framebuffer mode.
        isHighPerformanceMode = false
        clearTransportCapabilities()
        resetCurtainState()
        activeVideoDisplayCount = 1
        remoteDisplayRegions = []
        remoteDisplayRegionByID = [:]
        remoteDisplayRegionOrder = []
        remoteCursor = nil
        remoteCursorPresence = .undescribed
        negotiatedCursorRendering = nil
        diagnostics.isHighPerformanceMode = false

        invalidateVideoBandCoalescers()
        videoStreamManager?.stopStream()
        videoStreamManager = nil
        secondaryVideoStreamManager?.stopStream()
        secondaryVideoStreamManager = nil
        remoteAudioPlayer?.stop()
        remoteAudioPlayer = nil
        appleMediaPlaybackSynchronizer = nil
    }

    /// Adopt the server's authoritative curtain facts and settle any request
    /// waiting on them.
    private func applyCurtainState(_ state: AppleRemoteSessionState) {
        if supportsCurtainMode != state.curtainToggleAvailable {
            supportsCurtainMode = state.curtainToggleAvailable
        }
        if isCurtained != state.curtained {
            isCurtained = state.curtained
        }
        if let requested = pendingCurtainRequest, requested == state.curtained {
            curtainConfirmationTask?.cancel()
            curtainConfirmationTask = nil
            pendingCurtainRequest = nil
            curtainChangeFailed = false
        }
    }

    private func handleAppleRemoteSessionState(
        _ state: AppleRemoteSessionState
    ) {
        lastSessionStateAnnouncementNanos = DispatchTime.now().uptimeNanoseconds
        applyCurtainState(state)
        let promptEnabled =
            configuration.promptForLoginPasswordAtLoginWindow
        let passwordAvailable = canSendLoginPassword
        let shouldPrompt = appleLoginPromptTracker.update(
            state: state,
            promptEnabled: promptEnabled,
            canSendPassword: passwordAvailable,
            waitForFirstPicture: isMatchClientEnabled && preparedClientDisplaySize != nil)
        logger.debug(
            "Apple login state reached session: loginWindow="
                + "\(state.loginWindowActive) "
                + "lockScreen=\(state.loginWindowLockScreenActive) "
                + "enabled=\(promptEnabled) "
                + "canSendPassword=\(passwordAvailable) "
                + "willPrompt=\(shouldPrompt)")
        if !state.requiresLogin {
            // Ordinary user locks deliberately arrive as false here. Preserve
            // a prompt established from the full-frame visual fallback.
            if !appleLoginVisionDetected {
                // A virtual display can drop the lock flag before the UI
                // consumes the offer. A static screen may never send another frame.
                if loginPasswordPromptPending && isMatchClientEnabled {
                    restartAppleLoginVision(
                        reason: "lock flag cleared before prompt consumption",
                        replayLatestFrame: true)
                }
                loginPasswordPromptPending = false
            }
        } else if shouldPrompt {
            offerServerLoginPrompt()
        }
    }

    private func offerServerLoginPrompt() {
        appleLoginVisionAttemptCount = Self.appleLoginVisionMaximumAttempts
        appleLoginVisionRetryTask?.cancel()
        appleLoginVisionRetryTask = nil
        offerLoginPasswordPrompt(source: "server entered Login Window state")
    }

    private func resetAppleLoginPromptState(
        preserveDeliveryDebounce: Bool = false
    ) {
        appleLoginPromptTracker.reset()
        appleLoginVisionTask?.cancel()
        appleLoginVisionTask = nil
        appleLoginVisionRetryTask?.cancel()
        appleLoginVisionRetryTask = nil
        appleLoginVisionStabilityTask?.cancel()
        appleLoginVisionStabilityTask = nil
        appleLoginVisionLatestFrame = nil
        appleLoginVisionAttemptCount = 0
        appleLoginVisionLastAttemptNanos = 0
        appleLoginVisionGeneration &+= 1
        appleLoginVisionDetected = false
        appleLoginVisionPromptOffered = false
        appleLoginVisionHighPerformanceGeneration = nil
        appleServerProtocolObserved = false
        loginPasswordPromptRecheckTask?.cancel()
        loginPasswordPromptRecheckTask = nil
        lastSessionStateAnnouncementNanos = 0
        // An explicit disconnect/new connect begins a new logical login
        // attempt, so a password delivered by the previous connection must
        // not suppress its prompt. Automatic transport recovery keeps the
        // post-delivery debounce: it is still the same remote login attempt.
        if !preserveDeliveryDebounce {
            lastLoginPasswordDeliveryNanos = 0
        }
        loginPasswordPromptPending = false
    }

    private static let appleLoginVisionMaximumAttempts = 3
    private static let appleLoginVisionMinimumIntervalNanos: UInt64 = 700_000_000
    private static let appleLoginVisionHighPerformanceStabilityDelay =
        Duration.milliseconds(350)
    /// A login-state signal inside this window after a delivery is vetted
    /// against fresh announcements before it may become a dialog: the unlock
    /// and the loginwindow→session capture handoff bounce the server's login
    /// state, sometimes with stale flags, and a full login can take tens of
    /// seconds.
    private static let loginPasswordPromptDebounceWindowNanos: UInt64 =
        30_000_000_000
    private static let loginPasswordPromptRecheckDelay =
        Duration.milliseconds(2_500)
    private static let loginPasswordPromptRecheckMaxRounds = 4

    /// Offer the confirmation dialog, debouncing announcements that arrive
    /// in the wake of a delivery: the unlock and the session handoff bounce
    /// the server's login state — sometimes with stale flags — and those
    /// transients must not present a second dialog for a password that just
    /// landed. Display logic only — no path here ever sends the password
    /// without a fresh confirmation.
    private func offerLoginPasswordPrompt(source: String) {
        let sinceDelivery = DispatchTime.now().uptimeNanoseconds
            &- lastLoginPasswordDeliveryNanos
        if lastLoginPasswordDeliveryNanos != 0,
           sinceDelivery < Self.loginPasswordPromptDebounceWindowNanos {
            scheduleLoginPasswordPromptRecheck(source: source)
            return
        }
        loginPasswordPromptPending = true
        logger.info("Login password prompt offered (\(source))")
    }

    /// Only fresh evidence may resurrect the dialog after a delivery: the
    /// tracker's stored state was last written by the very announcement being
    /// vetted, so consulting it directly is circular. Apple servers repeat
    /// session-state announcements while a layout is stable, so wait for one
    /// that arrives after this deferral began — it reflects the actual
    /// outcome of the delivered password. Servers that never announce state
    /// have no stale-bounce problem; their prompt shows after one round.
    private func scheduleLoginPasswordPromptRecheck(source: String) {
        guard loginPasswordPromptRecheckTask == nil else { return }
        let deferralStartNanos = DispatchTime.now().uptimeNanoseconds
        logger.info(
            "Deferring login prompt arriving in a delivery's wake (\(source))")
        loginPasswordPromptRecheckTask = Task { [weak self] in
            for _ in 1...Self.loginPasswordPromptRecheckMaxRounds {
                try? await Task.sleep(
                    for: Self.loginPasswordPromptRecheckDelay)
                guard let self, !Task.isCancelled else { return }
                guard self.canSendLoginPassword,
                      !self.loginPasswordPromptPending else {
                    self.loginPasswordPromptRecheckTask = nil
                    return
                }
                if self.lastSessionStateAnnouncementNanos == 0 {
                    self.loginPasswordPromptRecheckTask = nil
                    self.loginPasswordPromptPending = true
                    self.logger.info(
                        "Login prompt offered after deferral; this server "
                            + "does not announce session state (\(source))")
                    return
                }
                guard self.lastSessionStateAnnouncementNanos
                        > deferralStartNanos else {
                    continue
                }
                self.loginPasswordPromptRecheckTask = nil
                if self.appleLoginPromptTracker.isLoginActive {
                    self.loginPasswordPromptPending = true
                    self.logger.info(
                        "Fresh announcement confirms the login screen "
                            + "persists; prompting (\(source))")
                } else {
                    self.logger.info(
                        "Fresh announcement shows no login needed; the "
                            + "delivered password logged in — no second "
                            + "prompt")
                }
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.loginPasswordPromptRecheckTask = nil
            self.logger.info(
                "No fresh session-state evidence arrived after the "
                    + "delivery; staying silent (\(source))")
        }
    }

    /// Remember that a negotiated Apple-only message has arrived. Media UDP
    /// can deliver a complete frame before its control-channel layout record;
    /// replay the retained candidate when that race resolves rather than
    /// waiting for a second frame a static login screen may never produce.
    private func noteAppleServerProtocolObserved() {
        guard !appleServerProtocolObserved else { return }
        appleServerProtocolObserved = true
        guard appleLoginVisionLatestFrame != nil else { return }
        logger.debug(
            "Apple protocol observed after a retained login Vision candidate")
        driveAppleLoginVisionFromLatestCandidate()
    }

    /// Inspect a bounded burst of composited full frames. The cheap guards run
    /// on the main actor; Vision itself runs at utility priority. A later
    /// authoritative Apple login-state event does not require OCR.
    private func considerAppleLoginVisionFrame(
        _ frame: AppleLoginVisionFrame,
        source: String,
        highPerformanceGeneration: UInt64? = nil
    ) {
        guard configuration.promptForLoginPasswordAtLoginWindow,
              canSendLoginPassword else { return }

        if let highPerformanceGeneration {
            let previousGeneration = appleLoginVisionHighPerformanceGeneration
            if previousGeneration != highPerformanceGeneration {
                appleLoginVisionHighPerformanceGeneration =
                    highPerformanceGeneration
                if previousGeneration != nil {
                    restartAppleLoginVision(
                        reason: "High Performance media generation changed")
                }
            }

            guard case .pixelBuffer(let pixelBuffer) = frame,
                  isEligibleHighPerformanceLoginVisionFrame(pixelBuffer)
            else { return }
        }

        if appleLoginPromptTracker.notePicture() {
            offerServerLoginPrompt()
        }

        appleLoginVisionLatestFrame = (
            frame,
            source,
            highPerformanceGeneration)
        guard appleServerProtocolObserved else {
            logger.debug(
                "Retaining login Vision candidate until Apple protocol is observed")
            return
        }
        driveAppleLoginVisionFromLatestCandidate()
    }

    func considerAppleLoginVisionImageForTesting(
        _ image: CGImage,
        source: String = "test"
    ) {
        considerAppleLoginVisionFrame(.image(image), source: source)
    }

    private func driveAppleLoginVisionFromLatestCandidate() {
        guard appleServerProtocolObserved,
              let latest = appleLoginVisionLatestFrame else { return }
        guard appleLoginVisionAttemptCount
                < Self.appleLoginVisionMaximumAttempts else { return }
        if let mediaGeneration = latest.highPerformanceGeneration {
            scheduleAppleLoginVisionAfterHighPerformanceStability(
                mediaGeneration: mediaGeneration)
        } else {
            startAppleLoginVision(
                latest.frame,
                source: latest.source)
        }
    }

    /// A Match Client resize can publish the old complete surface while a new
    /// virtual display is being negotiated. Never spend OCR work on a surface
    /// whose dimensions differ from the newest requested display.
    func isEligibleHighPerformanceLoginVisionFrame(
        _ pixelBuffer: CVPixelBuffer
    ) -> Bool {
        guard configuration.displaySizingMode == .matchClient,
              let expected = lastRequestedClientDisplaySize
                ?? preparedClientDisplaySize else { return true }
        return CVPixelBufferGetWidth(pixelBuffer) == Int(expected.pixelWidth)
            && CVPixelBufferGetHeight(pixelBuffer) == Int(expected.pixelHeight)
    }

    /// The first committed frame of a replacement generation is complete, but
    /// Match Client may immediately supersede that generation during window or
    /// display transitions. A short generation-scoped delay keeps Vision off
    /// those transient surfaces without requiring a second video frame from a
    /// static lock screen.
    private func scheduleAppleLoginVisionAfterHighPerformanceStability(
        mediaGeneration: UInt64
    ) {
        guard appleLoginVisionStabilityTask == nil,
              appleLoginVisionTask == nil,
              appleLoginVisionRetryTask == nil,
              appleLoginVisionAttemptCount
                < Self.appleLoginVisionMaximumAttempts else { return }
        let generation = appleLoginVisionGeneration
        appleLoginVisionStabilityTask = Task { [weak self] in
            try? await Task.sleep(
                for: Self.appleLoginVisionHighPerformanceStabilityDelay)
            guard let self, !Task.isCancelled,
                  generation == self.appleLoginVisionGeneration,
                  mediaGeneration
                    == self.appleLoginVisionHighPerformanceGeneration,
                  let latest = self.appleLoginVisionLatestFrame,
                  latest.highPerformanceGeneration == mediaGeneration else {
                return
            }
            self.appleLoginVisionStabilityTask = nil
            self.startAppleLoginVision(
                latest.frame,
                source: latest.source)
        }
    }

    private func restartAppleLoginVision(
        reason: String,
        replayLatestFrame: Bool = false
    ) {
        // Retire the previous display's frame even if a server login flag
        // currently suppresses Vision. Only a flag change can reuse it.
        if !replayLatestFrame { appleLoginVisionLatestFrame = nil }
        guard !appleLoginPromptTracker.isLoginActive,
              !appleLoginVisionDetected,
              !appleLoginVisionPromptOffered else { return }
        appleLoginVisionTask?.cancel()
        appleLoginVisionTask = nil
        appleLoginVisionRetryTask?.cancel()
        appleLoginVisionRetryTask = nil
        appleLoginVisionStabilityTask?.cancel()
        appleLoginVisionStabilityTask = nil
        appleLoginVisionAttemptCount = 0
        appleLoginVisionLastAttemptNanos = 0
        appleLoginVisionGeneration &+= 1
        logger.debug("Restarting Apple login Vision after \(reason)")
        if replayLatestFrame { driveAppleLoginVisionFromLatestCandidate() }
    }

    private func startAppleLoginVision(
        _ frame: AppleLoginVisionFrame,
        source: String
    ) {

        guard !appleLoginPromptTracker.isLoginActive,
              !appleLoginVisionDetected,
              !appleLoginVisionPromptOffered,
              appleLoginVisionAttemptCount
                < Self.appleLoginVisionMaximumAttempts,
              appleLoginVisionTask == nil else { return }

        let now = DispatchTime.now().uptimeNanoseconds
        guard appleLoginVisionLastAttemptNanos == 0
                || now &- appleLoginVisionLastAttemptNanos
                    >= Self.appleLoginVisionMinimumIntervalNanos else {
            return
        }

        appleLoginVisionAttemptCount += 1
        appleLoginVisionRetryTask?.cancel()
        appleLoginVisionRetryTask = nil
        appleLoginVisionLastAttemptNanos = now
        let attempt = appleLoginVisionAttemptCount
        let generation = appleLoginVisionGeneration
        let analysisOverride = appleLoginVisionAnalysisOverrideForTesting
        logger.debug(
            "Apple login Vision attempt \(attempt)/"
                + "\(Self.appleLoginVisionMaximumAttempts) source=\(source)")

        appleLoginVisionTask = Task { [weak self] in
            let outcome = await Task.detached(priority: .utility) {
                let started = DispatchTime.now().uptimeNanoseconds
                do {
                    let analysis: AppleLoginTextAnalysis
                    if let analysisOverride {
                        analysis = try analysisOverride()
                    } else {
                        switch frame {
                        case .image(let image):
                            analysis = try AppleLoginScreenDetector.recognize(
                                cgImage: image)
                        case .pixelBuffer(let pixelBuffer):
                            analysis = try AppleLoginScreenDetector.recognize(
                                pixelBuffer: pixelBuffer)
                        }
                    }
                    return AppleLoginVisionOutcome(
                        analysis: analysis,
                        errorDescription: nil,
                        elapsedMilliseconds:
                            (DispatchTime.now().uptimeNanoseconds &- started)
                                / 1_000_000)
                } catch {
                    return AppleLoginVisionOutcome(
                        analysis: nil,
                        errorDescription: error.localizedDescription,
                        elapsedMilliseconds:
                            (DispatchTime.now().uptimeNanoseconds &- started)
                                / 1_000_000)
                }
            }.value

            // The detached Vision closure has released its retained CVPixelBuffer
            // (dropping IOSurfaceIsInUse); wake any deferred surface sync immediately.
            self?.standardPipeline.notifyExternalReaderReleased()

            guard let self, !Task.isCancelled,
                  generation == self.appleLoginVisionGeneration else { return }
            self.appleLoginVisionTask = nil

            guard let analysis = outcome.analysis else {
                let errorText = outcome.errorDescription ?? "unknown error"
                self.logger.warning(
                    "Apple login Vision attempt \(attempt) failed after "
                        + "\(outcome.elapsedMilliseconds)ms: "
                        + errorText)
                if attempt < Self.appleLoginVisionMaximumAttempts {
                    self.scheduleAppleLoginVisionRetry(generation: generation)
                }
                return
            }
            self.logger.debug(
                "Apple login Vision result attempt=\(attempt) "
                    + "detected=\(analysis.isLoginScreen) "
                    + "lines=\(analysis.recognizedLineCount) "
                    + "evidence=\(analysis.evidence) "
                    + "elapsed=\(outcome.elapsedMilliseconds)ms")

            if analysis.isLoginScreen {
                self.appleLoginVisionDetected = true
                self.appleLoginVisionPromptOffered = true
                self.offerLoginPasswordPrompt(
                    source: "lock screen detected from full-frame Vision")
            } else if attempt == Self.appleLoginVisionMaximumAttempts {
                self.logger.debug(
                    "Apple login Vision exhausted initial full-frame attempts "
                        + "without a high-confidence lock-screen match")
            } else {
                self.scheduleAppleLoginVisionRetry(generation: generation)
            }
        }
    }

    private func scheduleAppleLoginVisionRetry(generation: UInt64) {
        guard appleLoginVisionAttemptCount < Self.appleLoginVisionMaximumAttempts,
              appleLoginVisionRetryTask == nil else { return }
        appleLoginVisionRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard let self, !Task.isCancelled,
                  generation == self.appleLoginVisionGeneration,
                  let latest = self.appleLoginVisionLatestFrame else { return }
            self.appleLoginVisionRetryTask = nil
            self.startAppleLoginVision(
                latest.frame,
                source: latest.source + " retry")
        }
    }

    /// Escalation of last resort for a video bootstrap that never produced a
    /// decoded frame: some servers never re-send an IRAP for FIR, so a
    /// startup burst damaged by packet loss leaves the stream permanently
    /// dead. (Deliberately no capacity reduction on retry: the server ignores
    /// our advertised rate during bootstrap, and a lowered controller origin
    /// destabilizes large framebuffers.)
    func noteMediaBootstrapHealthy() {
        healthyMedia = currentMedia
        if consecutiveMediaStreamRestarts > 0 {
            logger.info(
                "Media bootstrap healthy after \(consecutiveMediaStreamRestarts) "
                    + "stream restart(s); clearing the restart count")
            consecutiveMediaStreamRestarts = 0
        }
        guard consecutiveMediaBootstrapReconnects > 0 else { return }
        logger.info(
            "Media bootstrap healthy after \(consecutiveMediaBootstrapReconnects) "
                + "forced reconnect(s); clearing the escalation count")
        consecutiveMediaBootstrapReconnects = 0
    }

    /// Re-request the media stream on the connection we already have.
    ///
    /// A dead video bootstrap used to go straight to `forceMediaBootstrapReconnect`,
    /// which throws away a perfectly healthy control channel, re-runs the RFB
    /// handshake and authentication, and shows the user "Connection
    /// interrupted" to fix a video problem. Every stream offer bootstraps a
    /// fresh generation with its own parameter sets and IRAP, so asking for
    /// one is the same repair at a fraction of the cost.
    ///
    /// Returns whether a restart was issued. The fresh offer spawns a new
    /// startup watchdog, and the caller's generation check stands it down, so
    /// escalation to a reconnect still happens if the new generation fails
    /// too. `consecutiveMediaStreamRestarts` bounds the loop.
    private func requestMediaStreamRestart(reason: String) -> Bool {
        guard canRestartActiveSession, isHighPerformanceMode,
              let transport = transportSession else { return false }
        guard consecutiveMediaStreamRestarts
                < Self.maximumConsecutiveMediaStreamRestarts else { return false }

        consecutiveMediaStreamRestarts += 1
        logger.warning(
            "Video bootstrap failed (\(reason)); re-requesting the media "
                + "stream before dropping the connection")
        Task { await transport.restartAppleMediaStream() }
        return true
    }

    /// Stop automatic media recovery and hand the decision back to the user.
    ///
    /// Every watchdog that reaches ``forceMediaBootstrapReconnect`` has already
    /// retired its own task by the time it calls, and the two long-lived
    /// in-session ladders cannot cover for them: the decode-output stall
    /// detector needs compressed frames to keep being submitted, and the gated
    /// recovery escalator needs gated bands. A stream that never produced a
    /// video source has neither. Simply returning would therefore leave the
    /// session `.connected` on a permanently blank screen with nothing left
    /// retrying, which is worse than the reconnect loop this cap exists to
    /// break. Retire the transport and publish `.failed` instead, which is the
    /// state the UI offers a Retry button for.
    private func failAfterMediaBootstrapExhausted(reason: String) {
        let attempts = consecutiveMediaBootstrapReconnects
        logger.error(
            "Video bootstrap failed (\(reason)) after \(attempts) forced "
                + "reconnects; giving up on automatic recovery")

        // Order matters: cleanup cancels event processing and clears
        // `transportSession` first, so the retired transport's `.disconnected`
        // event cannot reach `handleDisconnected` and start the loop again.
        let transport = transportSession
        cleanupTransport(clearCredentials: false)
        retire(transport)
        guard !intentionallyDisconnected else { return }
        // This cap exists to stop a reconnect loop. Reviving it on the next
        // foreground edge would restart the very loop it just broke.
        automaticRecoveryDeclined = true
        connectionState = .failed(String(
            localized: "The remote video stream could not start after \(attempts) attempts. Try again, or switch this connection to Standard mode.",
            bundle: .module))
    }

    func forceMediaBootstrapReconnect(
        reason: String,
        retryTilesPerFrame: UInt64? = nil
    ) {
        guard canRestartActiveSession,
              activeCredentials != nil,
              configuration.reconnectionPolicy.isEnabled,
              configuration.reconnectionPolicy.maximumAttempts > 0 else {
            logger.error(
                "Video bootstrap failed (\(reason)) but automatic reconnection "
                    + "is unavailable; leaving the session as-is")
            return
        }

        // A media fault must not cost a healthy control channel indefinitely.
        // Reconnecting rebuilds the whole session to fix a video stream, and
        // if two attempts have not produced a healthy bootstrap, a third will
        // not either: it just re-enters the loop the user experiences as
        // repeated "Connection interrupted".
        guard consecutiveMediaBootstrapReconnects
                < Self.maximumConsecutiveMediaBootstrapReconnects else {
            if !stepDownHighPerformance(reason: "video could not start (\(reason))") {
                failAfterMediaBootstrapExhausted(reason: reason)
            }
            return
        }
        let transport = transportSession
        let media = currentMedia
        Task { [weak self] in
            // Retrying High Performance cannot help a path below its floor.
            let belowFloor = await transport?.appleMediaPathBelowHighPerformanceFloor
            guard let self, self.transportSession === transport, self.currentMedia == media else { return }
            if belowFloor == true,
               self.stepDownHighPerformance(
                   reason: "network below High Performance's bandwidth floor") {
                return
            }
            self.retryMediaBootstrap(
                reason: reason,
                retryTilesPerFrame: retryTilesPerFrame,
                transport: transport)
        }
    }

    private func retryMediaBootstrap(
        reason: String,
        retryTilesPerFrame: UInt64?,
        transport: TransportSession?
    ) {
        guard canRestartActiveSession, transportSession === transport else { return }
        consecutiveMediaBootstrapReconnects += 1
        if let retryTilesPerFrame {
            appleMediaTilesPerFrameOverride = retryTilesPerFrame
            logger.warning(
                "Retrying Apple media with tilesPerFrame=\(retryTilesPerFrame)")
        }
        logger.error("Video bootstrap failed (\(reason)); reconnecting")
        retire(transport)
        scheduleReconnect(immediate: true)
    }

    /// Seconds a new stream may go without a video source: a Mac waking its
    /// display captured nothing for over 5 s.
    nonisolated private static let mediaSourceStartupGrace = 10

    /// Room for the server's long-term-reference repair to arrive after a loss.
    nonisolated private static let lossKeyframeGrace: Duration = .milliseconds(400)
    /// Decoder output this soon after the loss may be a frame already in flight.
    nonisolated private static let inFlightDecodeNanos: UInt64 = 50_000_000

    /// Long-running decode-output watchdog, one per display. A static desktop
    /// naturally produces no decode submissions, so silence by itself is not a
    /// fault. If submitted pictures stop producing output, rebuild only the
    /// public decoder and request a fresh intra picture for that display on the
    /// existing session. It ends with the stream generation it started in.
    nonisolated private static func superviseDecodeOutput(
        of manager: VideoStreamManager,
        display: Int,
        decodedBands: DecodedBandTracker,
        transport: TransportSession,
        queue: DispatchQueue,
        log: VNCLogger
    ) {
        let streamGeneration = manager.decodeProgress.streamGeneration
        Task { [weak transport, weak manager] in
            var detector = DecodeOutputStallDetector()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let transport,
                      let m = manager,
                      m.isStreamActive else { return }
                let progress = m.decodeProgress
                guard progress.streamGeneration == streamGeneration else { return }
                // Loss recovery deliberately withholds dependent compound
                // pictures until the base IDR. Rebuilding the decoder here
                // races the FIR loop and discards every recovery picture.
                if m.hasGatedBands {
                    detector = DecodeOutputStallDetector()
                    continue
                }
                if detector.observe(
                    submittedFrameCount: progress.submittedFrameCount,
                    deliveredFrameCount: decodedBands.frameCount,
                    nowNanos: DispatchTime.now().uptimeNanoseconds
                ) {
                    log.warning("Decode-output stall on display \(display + 1) while compressed "
                        + "frames continue; rebuilding decoder in media session")
                    queue.async { [transport, m] in
                        guard m.recoverDecoderAfterOutputStall() else {
                            return
                        }
                        Task { [transport] in
                            await transport.requestVideoKeyframe(display: display)
                        }
                    }
                }
            }
        }
    }

    /// Whether a loss still needs a keyframe after the repair grace period.
    nonisolated private static func needsLossKeyframe(
        manager: VideoStreamManager?,
        lossNanos: UInt64
    ) async -> Bool {
        try? await Task.sleep(for: lossKeyframeGrace)
        guard let manager else { return false }
        return manager.decodeProgress.lastDecoderOutputNanos
            <= lossNanos &+ inFlightDecodeNanos
    }

    /// Step a failing High Performance session down: the full profile reconnects
    /// in the low-bandwidth one, which falls back to Standard only while no
    /// video decodes. Returns whether a reconnect started.
    @discardableResult
    func stepDownHighPerformance(reason: String) -> Bool {
        guard configuration.videoQualityMode == .adaptive else { return false }
        guard configuration.highPerformanceBandwidth == .constrained else {
            var constrained = configuration
            constrained.highPerformanceBandwidth = .constrained
            guard reconnect(with: constrained) else { return false }
            logger.warning("Continuing in low-bandwidth High Performance: \(reason)")
            return true
        }
        let lastOutput = videoStreamManager?.decodeProgress.lastDecoderOutputNanos ?? 0
        if lastOutput != 0,
           DispatchTime.now().uptimeNanoseconds &- lastOutput < 2_000_000_000 {
            logger.info("Keeping High Performance through \(reason): video is decoding")
            return false
        }
        return fallBackToStandard(reason: reason)
    }

    /// Leave High Performance for this session and reconnect in Standard,
    /// keeping the display sizing. Returns whether the fallback started.
    @discardableResult
    private func fallBackToStandard(reason: String) -> Bool {
        guard configuration.videoQualityMode == .adaptive,
              highPerformanceFallbackReason == nil else { return false }
        var standard = configuration
        standard.videoQualityMode = .standard
        guard reconnect(with: standard) else { return false }
        highPerformanceFallbackReason = reason
        logger.warning("Continuing in Standard: \(reason)")
        return true
    }

    /// Close a transport this session is done with. Closing can take a moment
    /// while the server gets ready to release a virtual display.
    private func retire(_ transport: TransportSession?) {
        guard let transport else { return }
        Self.transportRetirementRegistry.retire(
            transport,
            serverKey: transportServerKey)
    }

    private func establishTransport(credentials: VNCCredentials, generation: UInt64) async throws {
        // Resetting observable state can close a manual or automatic retry
        // before it has a transport to retire.
        guard generation == connectionGeneration else { throw CancellationError() }
        let serverKey = "\(credentials.host):\(credentials.port)"
        await Self.transportRetirementRegistry.waitForPendingRetirement(serverKey: serverKey)
        try Task.checkCancellation()
        guard generation == connectionGeneration else { throw CancellationError() }
        // A custom transport is built fresh here for every attempt: the
        // reconnect loop lands on this path per retry, and the provider
        // contract requires a usable tunnel each time.
        let customConnection: (any RFBConnection)?
        if let provider = configuration.transportProvider {
            let connection = try await provider(credentials.host, credentials.port)
            guard generation == connectionGeneration, !Task.isCancelled else {
                // No TransportSession ever took ownership of this tunnel.
                await connection.close()
                throw CancellationError()
            }
            customConnection = connection
        } else {
            customConnection = nil
        }
        // Read the pointer choice once, here, and publish the same value the
        // transport negotiates from. The configuration is mutable while a
        // session is live, and only a new dial can act on a change.
        let cursorRendering = configuration.cursorRendering
        let transport = TransportSession(
            host: credentials.host,
            port: credentials.port,
            password: credentials.password,
            username: credentials.username,
            preferredPixelFormat: configuration.effectivePixelFormat,
            preferredEncodings: configuration.effectiveEncodings,
            preferFullQualityVideo: configuration.videoQualityMode == .fullQuality,
            targetFrameRate: configuration.targetFrameRate,
            requiresSRPForMacAuthentication: configuration.requiresSRPForMacAuthentication,
            autoUpdateIntervalMilliseconds: Int32(clamping: configuration.standardUpdateIntervalMilliseconds),
            displayCount: configuration.displayCount,
            requestsVirtualDisplays:
                configuration.displaySizingMode == .matchClient,
            streamResolution: configuration.streamResolution,
            appleMediaTilesPerFrameOverride:
                appleMediaTilesPerFrameOverride,
            appleMediaBandwidthProfile: configuration.highPerformanceBandwidth,
            serverRendersCursor: cursorRendering == .server,
            connection: customConnection,
            datagramProvider: configuration.datagramProvider,
            securityPolicy: configuration.securityPolicy,
            certificateValidationHandler: configuration.certificateValidationHandler,
            appleSessionPreference: configuration.sessionPreference == .separateSession
                ? .separateSession : .shareConsole)
        transportServerKey = serverKey
        transportSession = transport
        negotiatedCursorRendering = cursorRendering
        guard transportSession === transport else {
            negotiatedCursorRendering = nil
            throw CancellationError()
        }
        let centersPaddedPicture = configuration.highPerformanceBandwidth == .constrained
        videoBandRenderer.setCentersPaddedPicture(centersPaddedPicture)
        secondaryVideoBandRenderer.setCentersPaddedPicture(centersPaddedPicture)
        // A new transport starts without HDR (see `setVirtualDisplayHDR`).
        isVirtualDisplayHDREnabled = false

        func checkTransport() throws {
            try Task.checkCancellation()
            guard generation == connectionGeneration, transportSession === transport else {
                throw CancellationError()
            }
        }
        try checkTransport()
        if let preparedClientDisplaySize = stageClientDisplaySizeForConnect() {
            _ = try await transport.requestRemoteDisplaySize(
                pixelWidth: preparedClientDisplaySize.pixelWidth,
                pixelHeight: preparedClientDisplaySize.pixelHeight,
                pointWidth: preparedClientDisplaySize.pointWidth,
                pointHeight: preparedClientDisplaySize.pointHeight)
            try checkTransport()
        }

        // The display the user chose survives a reconnect.
        await transport.setPreferredAppleDisplayID(standardPreferredDisplayID)
        try checkTransport()

        let pipeline = standardPipeline!
        await transport.setFramebufferUpdateSink { [weak transport, weak pipeline] rects in
            guard let transport, let pipeline else { return false }
            return pipeline.enqueueDirect(rects, from: transport)
        }
        try checkTransport()
        let (accepted, handshake) = AsyncStream<Void>.makeStream()
        defer { handshake.finish() }
        startEventProcessing(transport: transport, handshakeAccepted: accepted)
        try await withTaskCancellationHandler {
            try checkTransport()
            try await transport.connectReportingAppleClipboardReplies()
        } onCancel: {
            // A suspended TCP read only wakes when bytes arrive or the
            // channel closes. Retire this dial without touching a later one.
            Task { @MainActor [weak self] in
                guard let self, self.connectionGeneration == generation,
                      self.transportSession === transport else { return }
                self.disconnect()
            }
        }
        try checkTransport()
        handshake.yield(())
    }

    /// - Parameters:
    ///   - immediate: Drop the backoff before the first counted attempt.
    ///   - minimumAttempts: Floor on the policy's attempt count, for dials the
    ///     user asked for explicitly and which must happen even under a policy
    ///     that disables automatic recovery.
    ///   - freeLeadingAttempt: Run one dial *before* the counted attempts that
    ///     does not consume the policy's budget. This exists for the dial made
    ///     on returning to the foreground: iOS reclaimed the socket while the
    ///     process was suspended, so redialing is bookkeeping, not recovery
    ///     from a network fault. Charging it to `maximumAttempts` would let a
    ///     one-attempt policy exhaust itself on a dial made before the network
    ///     had come back, leaving nothing for the real failure. It is a
    ///     supplement to the budget, never a substitute: it is only offered
    ///     when the policy already permits at least one attempt.
    ///   - cause: Overrides the reported reason when the transport error would
    ///     misattribute the drop.
    private func scheduleReconnect(
        immediate: Bool = false,
        minimumAttempts: Int = 0,
        freeLeadingAttempt: Bool = false,
        cause: String? = nil
    ) {
        guard !automaticRecoveryDeclined, reconnectTask == nil,
              let credentials = activeCredentials else { return }
        let policy = configuration.reconnectionPolicy
        let maximumAttempts = max(policy.maximumAttempts, minimumAttempts)
        guard maximumAttempts > 0 else {
            automaticRecoveryDeclined = true
            connectionState = .failed(String(
                localized: "Reconnection is disabled for this session.",
                bundle: .module))
            return
        }

        // Attempt 0 is the uncounted one; the policy's own budget is 1...max.
        let firstAttempt = freeLeadingAttempt ? 0 : 1

        connectionGeneration &+= 1
        let generation = connectionGeneration
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.connectionGeneration == generation { self.reconnectTask = nil }
            }

            for attempt in firstAttempt...maximumAttempts {
                guard !Task.isCancelled, !self.intentionallyDisconnected,
                      !self.automaticRecoveryDeclined else { return }
                let isUncountedAttempt = attempt == 0
                let delay = isUncountedAttempt || (immediate && attempt == 1)
                    ? 0
                    : policy.delay(forAttempt: attempt)
                // The uncounted dial still reports as attempt 1 to the UI,
                // which only needs to know that recovery is under way.
                self.connectionState = .reconnecting(
                    attempt: max(1, attempt),
                    delay: delay)
                let reportedCause = cause
                    ?? self.lastError?.localizedDescription
                    ?? "no transport error recorded"
                if isUncountedAttempt {
                    self.logger.warning(
                        "Connection lost (\(reportedCause)); reconnecting now "
                            + "without consuming the \(maximumAttempts)-attempt budget")
                } else {
                    self.logger.warning(
                        "Connection lost (\(reportedCause)); retry \(attempt)/\(maximumAttempts) in "
                            + String(format: "%.1f", delay) + "s")
                }

                do {
                    if delay > 0 {
                        let nanoseconds = min(
                            delay * 1_000_000_000,
                            Double(Int64.max))
                        try await Task.sleep(
                            for: .nanoseconds(Int64(nanoseconds)))
                    }
                    try Task.checkCancellation()
                    guard !self.automaticRecoveryDeclined else { return }
                    self.cleanupTransport(clearCredentials: false)
                    try await self.establishTransport(credentials: credentials, generation: generation)
                    // A refusal can already have arrived on the new transport.
                    guard self.connectionGeneration == generation,
                          !self.automaticRecoveryDeclined else { return }
                    self.logger.info("Reconnected successfully")
                    return
                } catch is CancellationError {
                    return
                } catch let error as VNCProtocolError {
                    guard self.connectionGeneration == generation else { return }
                    self.lastError = error
                    self.diagnostics.lastError = error
                    self.logger.warning(
                        "Reconnect attempt \(attempt) failed: \(error.localizedDescription)")
                    if let transport = self.transportSession {
                        await transport.disconnect()
                    }
                    guard self.connectionGeneration == generation else { return }
                    if !Self.isRetryableConnectionError(error) {
                        self.cleanupTransport(clearCredentials: false)
                        guard self.connectionGeneration == generation else { return }
                        // A bad password or an unsupported version does not
                        // become correct by dialing again, so this failure is
                        // the user's to resolve and must survive an app switch.
                        self.automaticRecoveryDeclined = true
                        self.connectionState = .failed(error.localizedDescription)
                        return
                    }
                } catch {
                    guard self.connectionGeneration == generation else { return }
                    self.logger.warning(
                        "Reconnect attempt \(attempt) failed: \(error.localizedDescription)")
                    if let transport = self.transportSession {
                        await transport.disconnect()
                    }
                    guard self.connectionGeneration == generation else { return }
                }
            }

            self.cleanupTransport(clearCredentials: false)
            guard self.connectionGeneration == generation else { return }
            self.connectionState = .failed(
                String(
                    localized: "Couldn’t reconnect after \(maximumAttempts) attempts. Check the network or server, then try again.",
                    bundle: .module))
        }
    }

    private static func isRetryableConnectionError(_ error: VNCProtocolError) -> Bool {
        switch error {
        case .connectionClosed, .timeout, .ioError, .protocolViolation,
             .unexpectedMessage:
            return true
        case .authenticationFailed, .unsupportedVersion, .unsupportedEncoding,
             .encryptionRefused:
            return false
        }
    }

    /// Sends a file-transfer message in order with queued pointer input.
    func enqueueFileTransferControl(_ message: Data) {
        enqueueInput(.fileTransfer(message))
    }

    var activeTransport: TransportSession? { transportSession }

    /// Append input to one ordered, bounded pump. Redundant pointer positions
    /// and queued continuous-scroll samples are coalesced while button/key and
    /// gesture lifecycle transitions remain exact.
    private func enqueueInput(_ event: SessionInputEvent) {
        guard connectionState.isConnected,
              let transport = transportSession else { return }

        inputQueue.enqueue(event)
        startInputPumpIfNeeded(transport: transport)
    }

    private func startInputPumpIfNeeded(transport: TransportSession) {
        guard inputTask == nil else { return }

        let generation = inputGeneration
        inputTask = Task(priority: .high) { [weak self, weak transport] in
            guard let self, let transport else { return }
            while !Task.isCancelled,
                  self.inputGeneration == generation,
                  self.transportSession === transport,
                  self.connectionState.isConnected,
                  let event = self.inputQueue.dequeue() {
                switch event {
                case .key, .pointer:
                    // Drain the whole run of basic key/pointer messages that
                    // is already waiting into one socket write; scroll,
                    // gesture, and clipboard boundaries end the run.
                    var batch = [Self.batchableInputEvent(event)!]
                    while batch.count < 64,
                          let next = self.inputQueue.peek(),
                          let batchable = Self.batchableInputEvent(next) {
                        _ = self.inputQueue.dequeue()
                        batch.append(batchable)
                    }
                    try? await transport.sendInputEvents(batch)
                case .pause(let nanoseconds):
                    try? await Task.sleep(
                        for: .nanoseconds(Int64(clamping: nanoseconds)))
                case .scroll(let event):
                    try? await transport.sendScrollEvent(event)
                case .gesture(let event):
                    try? await transport.sendGestureEvent(event)
                case .magnify(let event):
                    try? await transport.sendMagnifyEvent(event)
                case .clipboard(let content):
                    do {
                        try await transport.sendClipboard(content)
                    } catch {
                        self.logger.warning(
                            "Failed to send clipboard: "
                                + error.localizedDescription)
                    }
                    if self.inputGeneration == generation { self.pendingClipboardUploads -= 1 }
                case .fileTransfer(let message):
                    do {
                        try await transport.sendAppleFileTransferMessage(message)
                    } catch {
                        self.logger.warning(
                            "Failed to send file transfer message: "
                                + error.localizedDescription)
                    }
                case .appleClipboardRequest(let id):
                    do {
                        try await transport.requestAppleClipboard(id: id)
                    } catch {
                        if self.transportSession === transport {
                            self.notifyClipboardObservers(.requestFailed(id))
                        }
                        self.logger.warning("Failed to request Apple clipboard: " + error.localizedDescription)
                    }
                case .clipboardRequest:
                    do {
                        try await transport.requestRemoteClipboard()
                    } catch {
                        self.logger.warning(
                            "Failed to request remote clipboard: "
                                + error.localizedDescription)
                    }
                case .sharedClipboard(let enabled):
                    do {
                        try await transport.setSharedClipboardEnabled(enabled)
                    } catch {
                        self.logger.warning(
                            "Failed to update shared clipboard state: "
                                + error.localizedDescription)
                    }
                case .curtain(let enabled, let message):
                    do {
                        try await transport.setCurtainEnabled(
                            enabled, message: message)
                    } catch {
                        self.logger.warning(
                            "Failed to change curtain mode: "
                                + error.localizedDescription)
                    }
                }
            }
            if self.inputGeneration == generation {
                self.inputTask = nil
                // An event can be enqueued after the loop observes an empty
                // queue but before this task clears itself. Close that lost-
                // wakeup window so clipboard control messages cannot remain
                // stranded until the next pointer or keyboard event.
                if !self.inputQueue.isEmpty,
                   self.transportSession === transport,
                   self.connectionState.isConnected {
                    self.startInputPumpIfNeeded(transport: transport)
                }
            }
        }
    }

    private func scheduleTrailingSnapshot(interval: UInt64) {
        guard let renderer, let transport = transportSession else { return }
        standardPipeline.scheduleReconciliation(
            delayNanoseconds: interval,
            generation: framebufferPresentationGeneration,
            renderer: renderer,
            transport: transport)
    }

    private func drainPendingStandardSurface() {
        guard let pending = standardPipeline.drainPendingSurface() else { return }
        guard transportSession === pending.transport,
              framebufferPresentationGeneration == pending.generation,
              self.renderer === pending.renderer else {
            standardPipeline.releaseDrainingSurface(allowRetry: false)
            return
        }
        guard !suspendsDisplayPresentation,
              !VNCPresentationPolicy.isPresentationProhibited() else {
            // Release the reserved surface and stay idle until
            // `reconcileDisplayPresentation()` resumes presentation; do not
            // schedule a repeating timer while the gate is active.
            standardPipeline.releaseDrainingSurface(allowRetry: false)
            return
        }
        commitStandardSurface(pending.surface, source: "Standard framebuffer surface")
    }

    private func applyStandardPipelineSideEffects(
        _ effects: StandardFramebufferPipeline.SideEffects
    ) async {
        guard transportSession === effects.transport,
              framebufferPresentationGeneration == effects.generation,
              self.renderer === effects.renderer else { return }
        if let slowLog = effects.slowRenderDiagnostic {
            logger.info("\(slowLog)")
        }
        for issue in effects.issues {
            logger.warning("\(issue)")
        }
        if let width = effects.resizedWidth,
           let height = effects.resizedHeight {
            await applyServerDesktopSize(width: width, height: height)
        }
        applyCursorUpdate(effects.cursorUpdate)
    }

    private func commitStandardSurface(
        _ surface: FramebufferPresentationSurface,
        source: String
    ) {
        standardFramebufferRenderer.present(
            surface,
            cropRegion: presentedFramebufferRegion)
        standardPipeline.finishSurfaceDelivery(
            displayed: standardFramebufferRenderer.latestPresentedSurface,
            previous: standardFramebufferRenderer.previousPresentedSurface)
        explicitCurrentImageOverride = (false, nil)
        if !hasPresentedStandardPicture {
            hasPresentedStandardPicture = true
        }
        standardPresentedFrameRevision &+= 1
        if configuration.promptForLoginPasswordAtLoginWindow,
           canSendLoginPassword {
            if let retainedPixelBuffer = surface.makeRetainedPixelBufferForReading() {
                considerAppleLoginVisionFrame(
                    .pixelBuffer(retainedPixelBuffer),
                    source: source)
            } else if let snapshotImage = surface.makeCGImage() {
                considerAppleLoginVisionFrame(
                    .image(snapshotImage),
                    source: source)
            }
        }
    }

    private func applyCursorUpdate(_ cursorUpdate: RemoteCursorUpdate?) {
        switch cursorUpdate {
        case .shape(let cursor):
            if remoteCursor?.image !== cursor.image {
                remoteCursor = cursor
            }
            if remoteCursorPresence != .described {
                remoteCursorPresence = .described
            }
        case .hidden:
            if remoteCursor != nil {
                remoteCursor = nil
            }
            if remoteCursorPresence != .hidden {
                remoteCursorPresence = .hidden
            }
        case nil:
            break
        }
    }

    private func clearStandardPresentedPicture() {
        standardFramebufferRenderer.reset()
        standardPipeline.clearDisplayedSurfaces()
        explicitCurrentImageOverride = (false, nil)
        cachedCurrentImage = nil
        cachedCurrentImageRevision = 0
        if hasPresentedStandardPicture {
            hasPresentedStandardPicture = false
        }
        if standardPresentedFrameRevision != 0 {
            standardPresentedFrameRevision = 0
        }
    }

    private func syncStandardPipelineConfiguration() {
        standardPipeline.configure(
            generation: framebufferPresentationGeneration,
            renderer: renderer,
            transport: transportSession,
            width: framebufferWidth,
            height: framebufferHeight,
            displayRegions: remoteDisplayRegions,
            targetFrameRate: configuration.targetFrameRate,
            directSinkArmed: renderer != nil
                && transportSession != nil
                && !isTraceEnabled
                && deferredFramebufferRects.isEmpty)
    }

    /// Retire all standard-framebuffer presentation work without clearing the
    /// last complete image. Reconnect uses that image as a placeholder until
    /// the replacement generation establishes complete initial coverage.
    private func invalidateStandardFramebufferPresentation() {
        framebufferPresentationGeneration &+= 1
        appliedDisplayRequest = nil
        confirmedDisplaySize = nil
        deferredFramebufferRects.removeAll(keepingCapacity: true)
        deferredFramebufferBytes = 0
        standardPipeline.invalidate(newGeneration: framebufferPresentationGeneration)
    }

    private static func batchableInputEvent(
        _ event: SessionInputEvent
    ) -> ClientInputEvent? {
        switch event {
        case .key(let downFlag, let keysym):
            return .key(downFlag: downFlag, key: keysym)
        case .pointer(let buttonMask, let x, let y):
            return .pointer(buttonMask: buttonMask, x: x, y: y)
        case .pause, .scroll, .gesture, .magnify, .clipboard, .fileTransfer, .clipboardRequest, .appleClipboardRequest,
             .sharedClipboard, .curtain:
            return nil
        }
    }

    private func invalidateInputQueue() {
        inputGeneration &+= 1
        inputTask?.cancel()
        inputTask = nil
        inputQueue.removeAll()
        remoteModifierHold.reset()
        pendingClipboardUploads = 0
    }

    /// A suspended app keeps its socket open, so the Mac removes a Standard
    /// virtual display only long after, often with its own display asleep.
    /// Close the connection first; `rejoinAfterSuspension()` reconnects.
    func leaveStandardVirtualDisplayForSuspension() async {
        guard configuration.displaySizingMode == .matchClient,
              !isHighPerformanceMode,
              connectionState.isConnected,
              let transport = transportSession,
              await transport.holdsStandardVirtualDisplay,
              !Task.isCancelled, !isPictureInPictureActive,
              connectionState.isConnected,
              transportSession === transport else { return }
        logger.info("Leaving the remote virtual display before the app is suspended")
        leftVirtualDisplayForSuspension = true
        // Cleanup first, so the retired transport's `.disconnected` event
        // cannot start a reconnect while the app is in the background.
        cleanupTransport(clearCredentials: false)
        // A capability observer may have cancelled the rejoin during cleanup.
        // The detached transport still needs to release its virtual display.
        if leftVirtualDisplayForSuspension, !intentionallyDisconnected, activeCredentials != nil {
            connectionState = .reconnecting(attempt: 1, delay: 0)
        }
        retire(transport)
        await Self.transportRetirementRegistry.waitForPendingRetirement(
            serverKey: transportServerKey ?? "")
    }

    /// Reconnect a session that left for a suspension. Returns whether it had.
    @discardableResult
    func rejoinAfterSuspension() -> Bool {
        guard leftVirtualDisplayForSuspension else { return false }
        leftVirtualDisplayForSuspension = false
        if !intentionallyDisconnected {
            scheduleReconnect(
                immediate: true,
                minimumAttempts: 1,
                freeLeadingAttempt: true,
                cause: "app resumed; the session left the remote display before it was suspended")
        }
        return true
    }

    #if canImport(UIKit)
    /// UIKit can suspend the process long enough for RTP to advance beyond the
    /// half-range rule normally used to distinguish a late UInt16 sequence.
    /// Preserve the live TCP/media session and mark only receive-side ordering
    /// state at both sides of the suspension boundary.
    private func observeApplicationLifecycle() {
        backgroundLifecycleTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: UIApplication.didEnterBackgroundNotification
            ) {
                guard !Task.isCancelled, let self else { return }
                mediaWasBackgrounded = true
                updateBackgroundAudio()
                switch connectionState {
                case .connected, .connecting, .reconnecting:
                    wasLiveWhenBackgrounded = true
                case .idle, .disconnecting, .disconnected, .failed:
                    wasLiveWhenBackgrounded = false
                }
                noteMediaInterruptionBoundary(requestRefresh: false)
                #if !targetEnvironment(macCatalyst)
                scheduleBackgroundVirtualDisplayExit()
                #endif
            }
        }
        foregroundLifecycleTask = Task { @MainActor [weak self] in
            for await _ in NotificationCenter.default.notifications(
                named: UIApplication.willEnterForegroundNotification
            ) {
                guard !Task.isCancelled, let self else { return }
                guard mediaWasBackgrounded else { continue }
                mediaWasBackgrounded = false
                updateBackgroundAudio()
                let wasLive = wasLiveWhenBackgrounded
                wasLiveWhenBackgrounded = false
                #if !targetEnvironment(macCatalyst)
                backgroundVirtualDisplayExitTask?.cancel()
                backgroundVirtualDisplayExitTask = nil
                #endif
                if rejoinAfterSuspension() { continue }
                // Only a session that went into the background alive can have
                // been killed by the background.
                if wasLive { armSuspensionResumeWindow() }
                noteMediaInterruptionBoundary(requestRefresh: true)
                if wasLive { resumeReconnectIfTransportAlreadyLost() }
            }
        }
        #if !targetEnvironment(macCatalyst)
        // Synchronous, so no keyboard-driven layout lands before the gate.
        sceneLifecycleObservers = [
            NotificationCenter.default.addObserver(
                forName: UIScene.willDeactivateNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let sceneID = (notification.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, let sceneID,
                          sceneID == self.hostScene.map(ObjectIdentifier.init) else { return }
                    self.displaySizeResumeTask?.cancel()
                    self.appInactiveSuspendsDisplaySizeUpdates = true
                }
            },
            NotificationCenter.default.addObserver(
                forName: UIScene.didActivateNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let sceneID = (notification.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, let sceneID,
                          sceneID == self.hostScene.map(ObjectIdentifier.init) else { return }
                    self.resumeDisplaySizeUpdatesAfterActivation()
                }
            },
        ]
        #endif
    }

    /// Called by the remote view as it moves between windows.
    func setHostScene(_ scene: UIWindowScene?) {
        #if !targetEnvironment(macCatalyst)
        // Detaching keeps the last scene: only a move to another one counts.
        guard let scene, scene !== hostScene else { return }
        hostScene = scene
        // The old scene's gate does not carry over to the new one.
        guard appInactiveSuspendsDisplaySizeUpdates else { return }
        displaySizeResumeTask?.cancel()
        appInactiveSuspendsDisplaySizeUpdates = false
        applyDeferredDisplaySizeUpdate()
        #endif
    }

    #if !targetEnvironment(macCatalyst)
    /// The returning keyboard restores the layout around activation; replaying
    /// only the settled size dedupes against what the Mac already has.
    private func resumeDisplaySizeUpdatesAfterActivation() {
        displaySizeResumeTask?.cancel()
        displaySizeResumeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            appInactiveSuspendsDisplaySizeUpdates = false
            applyDeferredDisplaySizeUpdate()
        }
    }
    #endif

    #if !targetEnvironment(macCatalyst)
    private func scheduleBackgroundVirtualDisplayExit() {
        backgroundVirtualDisplayExitTask?.cancel()
        backgroundVirtualDisplayExitTask = nil
        guard !isPictureInPictureActive,
              configuration.displaySizingMode == .matchClient,
              !isHighPerformanceMode,
              connectionState.isConnected,
              let assertion = BackgroundTaskAssertion(
                  name: "rootshellVNC.virtualDisplayExit") else { return }

        backgroundVirtualDisplayExitTask = Task { @MainActor [weak self] in
            defer { assertion.end() }
            try? await Task.sleep(for: Self.backgroundVirtualDisplayGrace)
            guard !Task.isCancelled, let self, self.mediaWasBackgrounded else { return }
            await self.leaveStandardVirtualDisplayForSuspension()
        }
    }
    #endif

    /// Attribute the next connection loss to the suspension we just came back
    /// from. See ``suspensionResumeDeadlineNanos``.
    private func armSuspensionResumeWindow() {
        suspensionResumeDeadlineNanos =
            DispatchTime.now().uptimeNanoseconds &+ Self.suspensionResumeGraceNanos
    }

    /// True while a loss should be treated as suspension fallout. Reading it
    /// consumes the window: one resume explains one drop, and a second drop
    /// moments later is a real failure that deserves the normal backoff.
    private func consumeSuspensionResumeWindow() -> Bool {
        guard suspensionResumeDeadlineNanos != 0,
              DispatchTime.now().uptimeNanoseconds < suspensionResumeDeadlineNanos else {
            suspensionResumeDeadlineNanos = 0
            return false
        }
        suspensionResumeDeadlineNanos = 0
        return true
    }

    /// A session suspended long enough for iOS to reclaim its socket is
    /// already dead on the foreground edge, but nothing has run to observe it.
    /// `noteMediaInterruptionBoundary` cannot help here: it requires
    /// `connectionState.isConnected`, which is exactly what a session parked
    /// mid-recovery across the background window no longer is. Start the
    /// replacement now rather than waiting for a watchdog.
    ///
    /// Only called when the session was still live going into the background,
    /// so a terminal state found here was necessarily reached during that
    /// window. That is the whole licence for reviving it: a failure the user
    /// already saw, and left parked, is not made stale by an app switch.
    private func resumeReconnectIfTransportAlreadyLost() {
        guard !intentionallyDisconnected,
              hasEstablishedConnection,
              activeCredentials != nil,
              reconnectTask == nil,
              configuration.reconnectionPolicy.isEnabled,
              // The dial is a supplement to the policy's budget, never a way
              // around a policy that permits no attempts at all.
              configuration.reconnectionPolicy.maximumAttempts > 0 else { return }

        // Recovery that stopped on purpose stays stopped. Running out of
        // attempts while the process was suspended is not that: those dials
        // were spent on a network the app was not running to reach.
        guard !automaticRecoveryDeclined else {
            logger.info(
                "App resumed with the session parked by a declined recovery; "
                    + "leaving it for the user to retry")
            return
        }

        switch connectionState {
        case .disconnected, .failed:
            break
        case .idle, .connecting, .connected, .reconnecting, .disconnecting:
            return
        }

        _ = consumeSuspensionResumeWindow()
        scheduleReconnect(
            immediate: true,
            freeLeadingAttempt: true,
            cause: "app resumed; the suspended session's socket was reclaimed")
    }

    private func noteMediaInterruptionBoundary(requestRefresh: Bool) {
        guard connectionState.isConnected,
              let transport = transportSession else { return }

        if isHighPerformanceMode {
            videoStreamManager?.noteMediaInterruption()
            secondaryVideoStreamManager?.noteMediaInterruption()
            remoteAudioPlayer?.reset()
        }

        Task { [transport] in
            if self.isHighPerformanceMode {
                await transport.noteAppleMediaInterruption()
            }
            // The resume brings a fresh picture by itself.
            guard requestRefresh, await transport.appleMediaPause != .stopped else { return }

            // A suspended connection can remain nominally alive while its
            // receive/media pipeline has stopped making progress. Do not wait
            // for a new RTP packet to initiate recovery: a static desktop may
            // not produce one. Explicitly solicit fresh state on foreground.
            if self.isHighPerformanceMode {
                await transport.requestVideoKeyframesForAllDisplays()
            }
            try? await transport.requestFramebufferUpdate(incremental: false)
        }
    }

    #endif

    private func updateBackgroundAudio() {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        remoteAudioPlayer?.setPlaybackSuspended(mediaWasBackgrounded && !isPictureInPictureActive)
        #endif
    }

    private var isTraceEnabled: Bool {
        configuration.enableProtocolTrace
    }

    private func invalidateVideoBandCoalescers() {
        primaryBandCoalescer?.invalidate()
        primaryBandCoalescer = nil
        secondaryBandCoalescer?.invalidate()
        secondaryBandCoalescer = nil
    }

    func activateVideoDisplays(offeredCount: Int?) async {
        isHighPerformanceMode = true
        activeVideoDisplayCount = configuration.displaySizingMode == .matchClient
            ? min(configuration.displayCount, offeredCount ?? 1)
            : 1
        diagnostics.isHighPerformanceMode = true
        // DisplayInfo2 can precede the offer. Tiled video may never report
        // another geometry change, so commit the cached canvas now.
        await applyTwoVirtualDisplayLayout()
    }

    /// Start one loss supervisor per decoder. Startup and generation watchdogs
    /// use the same coordinator to serialize recovery on the shared transport.
    func superviseVideoLoss(
        primary manager: VideoStreamManager,
        secondary secondaryManager: VideoStreamManager?,
        transport: TransportSession?
    ) -> MediaRecoveryCoordinator {
        let recoveryCoordinator = MediaRecoveryCoordinator()
        // onLossDetected fires only for a fresh gate. If the recovery picture
        // is lost, the supervisor must retry without another callback.
        let decoders = [manager, secondaryManager].compactMap { $0 }
        for (display, recoveryManager) in decoders.enumerated() {
            guard let transport else {
                recoveryManager.onLossDetected = nil
                continue
            }
            let otherManager = display == 0 ? secondaryManager : manager
            let generation = recoveryManager.decodeProgress.streamGeneration
            let log = logger
            let recoveryQueue = mediaQueue
            recoveryManager.onLossDetected = {
                [weak transport, weak recoveryManager] ssrc in
                guard let transport else { return }
                let lossNanos = DispatchTime.now().uptimeNanoseconds
                Task { [transport] in
                    // By the time the demuxer sees a sequence gap, transport
                    // retransmission has already failed. Frame-loss feedback
                    // lets the server repair from a long-term reference; a
                    // keyframe (a full IDR) follows only if nothing decodes.
                    guard await Self.needsLossKeyframe(
                        manager: recoveryManager,
                        lossNanos: lossNanos) else { return }
                    await transport.requestVideoKeyframe(ssrc: ssrc, display: display)
                    if !(await transport.hasObservedVideoLossFeedback(ssrc: ssrc)) {
                        log.warning("Compressed stream gated without a matching "
                            + "observed RTP loss report")
                    }
                }
            }
            Task { [weak transport, weak recoveryManager, weak otherManager] in
                var escalator = GatedRecoveryEscalator()
                var episode: VideoStreamManager.GatedRecovery?
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard let transport,
                          let m = recoveryManager,
                          m.isStreamActive else { return }
                    guard m.decodeProgress.streamGeneration == generation else { return }
                    guard let gate = m.gatedRecovery else {
                        if episode != nil {
                            // Keep completion pending even if the other gate opens
                            // and clears entirely between its supervisor's ticks.
                            guard otherManager?.hasGatedBands != true else { continue }
                            episode = nil
                            await transport.noteVideoRecoveryComplete()
                            log.info("Recovery gate cleared; capacity restores via normal ramp")
                        }
                        continue
                    }
                    guard gate.streamGeneration == generation else { return }
                    // A stopped stream cannot repair a gate. The next one
                    // starts without it.
                    guard await transport.appleMediaPause != .stopped else { continue }
                    if episode != gate {
                        episode = gate
                        escalator = GatedRecoveryEscalator()
                    }
                    let ready = await transport.isReadyForVideoKeyframeRecovery(displayGated: true)
                    let action = escalator.observe(
                        gated: true,
                        readyForKeyframe: ready,
                        nowNanos: DispatchTime.now().uptimeNanoseconds)
                    guard action != .none else { continue }
                    // A busy coordinator (startup watchdog mid-FIR) is not a
                    // failure; the uncommitted action is re-offered next tick.
                    guard await recoveryCoordinator.begin() else { continue }
                    switch action {
                    case .backoffThenFIR, .rebuildDecoderAndFIR:
                        // Step the advertised bitrate down and give the server
                        // one RCTL interval to apply it, so the retry IDR is
                        // smaller than the burst that was just shredded.
                        await transport.applyVideoRecoveryBackoff()
                        try? await Task.sleep(for: .milliseconds(250))
                    case .none, .requestFIR:
                        break
                    }
                    let rebuild = action == .rebuildDecoderAndFIR
                    let prepared = await withCheckedContinuation { continuation in
                        recoveryQueue.async {
                            continuation.resume(returning: m.prepareGatedRecovery(
                                gate, rebuildDecoder: rebuild))
                        }
                    }
                    guard prepared, m.gatedRecovery == gate else {
                        await recoveryCoordinator.finish()
                        continue
                    }
                    let actionNanos = DispatchTime.now().uptimeNanoseconds
                    if rebuild {
                        escalator.noteDecoderRebuilt(nowNanos: actionNanos)
                    }
                    escalator.noteFIRRequested(nowNanos: actionNanos)
                    log.warning("No video displayed after RTP loss; applying native FIR "
                        + "fail-safe (attempt \(escalator.firAttempts))")
                    await transport.requestVideoKeyframe(display: display)
                    await recoveryCoordinator.finish()
                }
            }
        }
        return recoveryCoordinator
    }

    private func startVideoStream(offer: AppleMediaStreamOffer) async {
        let originatingTransport = transportSession
        // Retire any active coalescers before resetting renderers and awaiting
        // transport metadata so an old frame cannot acquire the new resetEpoch.
        invalidateVideoBandCoalescers()
        let manager = videoStreamManager ?? VideoStreamManager()
        videoStreamManager = manager
        videoBandRenderer.reset()
        secondaryVideoBandRenderer.reset()

        if configuration.effectiveRemoteAudioPlaybackEnabled {
            // Video follows audio playback only when the user asked for sync.
            if configuration.synchronizesVideoToRemoteAudio {
                appleMediaPlaybackSynchronizer =
                    appleMediaPlaybackSynchronizer ?? AppleMediaPlaybackSynchronizer()
            }
            if remoteAudioPlayer == nil {
                var timingSink: (@Sendable (AppleRemoteAudioPlaybackTiming) -> Void)?
                if let clock = appleMediaPlaybackSynchronizer {
                    timingSink = { [weak clock] timing in
                        clock?.noteAudioPlayback(timing)
                    }
                }
                do {
                    remoteAudioPlayer = try AppleRemoteAudioPlayer(
                        acquireAudioSession: configuration.acquireAudioSession,
                        playbackTimingSink: timingSink)
                    updateBackgroundAudio()
                } catch {
                        logger.error("Could not initialize remote audio: \(error.localizedDescription)")
                }
            }
        } else {
            remoteAudioPlayer?.stop()
            remoteAudioPlayer = nil
            appleMediaPlaybackSynchronizer = nil
        }

        let fallbackWidth = framebufferWidth > 0 ? framebufferWidth : Int(offer.width)
        let fallbackHeight = framebufferHeight > 0 ? framebufferHeight : Int(offer.height)
        let twoDisplaySizes = await twoVirtualDisplaySizes(from: originatingTransport)
        func displaySize(at index: Int) -> (width: Int, height: Int) {
            if let twoDisplaySizes, twoDisplaySizes.indices.contains(index) {
                return twoDisplaySizes[index]
            }
            if activeVideoDisplayCount == 1, configuration.displaySizingMode == .matchClient,
               let size = latestVirtualDisplaySize {
                return (Int(size.width), Int(size.height))
            }
            if index == 0,
               activeVideoDisplayCount == 1,
               configuration.displaySizingMode != .matchClient,
               presentedDisplayCount > 1,
               remoteDisplayRegions.count >= presentedDisplayCount {
                let selected = remoteDisplayRegions.prefix(
                    presentedDisplayCount)
                if let first = selected.first {
                    let union = selected.dropFirst().reduce(first) {
                        $0.union($1)
                    }
                    return (Int(union.width), Int(union.height))
                }
            }
            if remoteDisplayRegions.indices.contains(index) {
                let region = remoteDisplayRegions[index]
                return (Int(region.width), Int(region.height))
            }
            if configuration.displaySizingMode == .matchClient,
               let preparedClientDisplaySize {
                return (
                    Int(preparedClientDisplaySize.pixelWidth),
                    Int(preparedClientDisplaySize.pixelHeight))
            }
            return (fallbackWidth, fallbackHeight)
        }
        let initialTileCount = await originatingTransport?.appleMediaDecoderTilesPerFrame
            ?? Int(AppleMediaVideoMode.negotiatedTilesPerFrame)
        guard transportSession === originatingTransport,
              videoStreamManager === manager else {
            return
        }
        let primarySize = displaySize(at: 0)
        let width = primarySize.width
        let height = primarySize.height
        videoBandRenderer.setScreenSize(width: width, height: height)
        videoBandRenderer.configureExpectedBandCount(initialTileCount)

        let renderer = videoBandRenderer
        // Coalesced main-thread delivery. A Task per decoded frame has no FIFO
        // guarantee (an older band frame could land after a newer one — visible
        // as flicker/regression) and floods the main thread at 240+ frames/sec
        // across bands. Instead: stage the newest buffer per band under a lock
        // and drain all staged bands in ONE main-queue hop (FIFO by definition);
        // under main-thread load intermediate frames are simply superseded.
        primaryBandCoalescer?.invalidate()
        let coalescer = BandFrameCoalescer(
            renderer: renderer,
            expectedSourceCount: initialTileCount)
        primaryBandCoalescer = coalescer
        // Diagnostic tap: with ROOTSHELL_VNC_FRAME_OUT_DIR set, periodically
        // save the EXACT decoded buffers handed to the renderer, so decode
        // output and on-screen result can be compared for the same session.
        let frameDumper = DiagnosticFrameDumper.fromEnvironment()
        let decodedBands = DecodedBandTracker()
        let callback: VideoStreamManager.FrameCallback = { pixelBuffer, ssrc in
            frameDumper?.maybeDump(pixelBuffer, ssrc: ssrc)
            decodedBands.record(ssrc)
            coalescer.submit(ssrc: ssrc, pixelBuffer: pixelBuffer)
        }

        appliedMediaGeometryGeneration = 1
        manager.onFrameGeometryChange = { [weak self, weak manager] geometry in
            guard let manager else { return }
            Task { @MainActor [weak self, weak manager] in
                guard let self, let manager else { return }
                await self.applyMediaStreamGeometry(geometry, from: manager)
            }
        }

        manager.startStream(
            streamID: offer.streamID,
            width: width,
            height: height,
            // Match the initial tiled offer generated by RFBTransport. DON
            // restores the compound frame's global decode order; later media
            // generations can switch between one and multiple tiles.
            usesDecodingOrderNumbers:
                initialTileCount > 1,
            numberOfTiles: initialTileCount,
            frameCallback: callback
        )
        // startStream clears the previous decoder's geometry fence. Restore
        // it before any buffered packets can reach this replacement.
        if activeVideoDisplayCount == 1, configuration.displaySizingMode == .matchClient,
           let size = latestVirtualDisplaySize {
            manager.expectVirtualDisplay(
                width: Int(size.width), height: Int(size.height),
                mediaGeneration: size.mediaGeneration)
        }

        let secondaryManager: VideoStreamManager?
        let secondaryCoalescer: BandFrameCoalescer?
        let secondaryDecodedBands: DecodedBandTracker?
        if activeVideoDisplayCount > 1 {
            let secondManager = secondaryVideoStreamManager ?? VideoStreamManager()
            secondaryVideoStreamManager = secondManager
            let secondSize = displaySize(at: 1)
            secondaryVideoBandRenderer.setScreenSize(
                width: secondSize.width,
                height: secondSize.height)
            secondaryVideoBandRenderer.configureExpectedBandCount(initialTileCount)
            secondaryBandCoalescer?.invalidate()
            let secondCoalescer = BandFrameCoalescer(
                renderer: secondaryVideoBandRenderer,
                expectedSourceCount: initialTileCount)
            secondaryBandCoalescer = secondCoalescer
            let secondDecodedBands = DecodedBandTracker()
            secondManager.onFrameGeometryChange = { [weak self] geometry in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if await self.applyTwoVirtualDisplayLayout() { return }
                    self.secondaryVideoBandRenderer.setScreenSize(
                        width: geometry.width,
                        height: geometry.height)
                }
            }
            secondManager.startStream(
                streamID: offer.streamID,
                width: secondSize.width,
                height: secondSize.height,
                usesDecodingOrderNumbers: initialTileCount > 1,
                numberOfTiles: initialTileCount
            ) { pixelBuffer, ssrc in
                secondDecodedBands.record(ssrc)
                secondCoalescer.submit(ssrc: ssrc, pixelBuffer: pixelBuffer)
            }
            secondaryManager = secondManager
            secondaryCoalescer = secondCoalescer
            secondaryDecodedBands = secondDecodedBands
        } else {
            secondaryBandCoalescer?.invalidate()
            secondaryBandCoalescer = nil
            secondaryVideoStreamManager?.stopStream()
            secondaryVideoStreamManager = nil
            secondaryManager = nil
            secondaryCoalescer = nil
            secondaryDecodedBands = nil
        }

        let streamGeneration = manager.decodeProgress.streamGeneration
        // Ownership takes two counters, not one. A replacement stream bumps
        // `streamGeneration`; an in-session renegotiation arrives through the
        // generation sink, which bumps only `mediaGeneration` and starts its
        // own per-generation watchdog. Checking `streamGeneration` alone lets
        // this watchdog act on a stream that a successor already owns.
        let startupMedia = MediaIdentity(stream: streamGeneration, generation: manager.currentMediaGeneration)
        let recoveryCoordinator = superviseVideoLoss(
            primary: manager, secondary: secondaryManager, transport: transportSession)

        // Startup liveness watchdog. Recovery stays in the negotiated media
        // protocol first (FIR for a fresh intra picture); if the bootstrap is
        // still dead after the retries — some servers never answer FIR with
        // an IRAP, so a damaged startup burst is unrecoverable in-session —
        // escalate to a reconnect with a reduced initial capacity.
        if let transport = transportSession {
            let log = logger
            Task { [weak self, weak transport, recoveryCoordinator] in
                var firAttempts = 0
                var lastStatus = (decoded: 0, sources: 0)
                for tick in 1...14 {
                    try? await Task.sleep(for: .seconds(1))
                    // A newer stream or media generation has its own watchdog.
                    // This one no longer counts the tiles that decode.
                    // A replacement offer can arrive during a deliberate
                    // stop. Resume starts a new generation with its own timer.
                    guard let transport, await transport.appleMediaPause == .off,
                          self?.ownsMedia(startupMedia, on: transport) == true else { return }
                    // This watchdog owns display zero's decoder. The transport
                    // source count includes every negotiated display, so use
                    // this display's negotiated band count here.
                    let sources = initialTileCount
                    let decoded = decodedBands.count
                    lastStatus = (decoded, sources)
                    if sources > 0 && decoded >= sources {
                        if firAttempts > 0 {
                            log.info("Dead-band watchdog: recovered, \(decoded)/\(sources) bands decoding")
                        }
                        self?.noteMediaBootstrapHealthy()
                        return
                    }
                    // A one-picture stream with no source after the grace is
                    // a profile rejection only when the capture is too big for
                    // one picture; four tiles on a smaller one overrun the cap.
                    if sources == 1, decoded == 0, tick >= Self.mediaSourceStartupGrace,
                       await transport.videoSourceCount == 0,
                       await transport.appleMediaCaptureExceedsOnePicture {
                        guard self?.ownsMedia(startupMedia, on: transport) == true else { return }
                        self?.forceMediaBootstrapReconnect(
                            reason: "one-picture profile produced no video source",
                            retryTilesPerFrame: 4)
                        return
                    }
                    // Not one video packet: the UDP media path does not work
                    // here, and only Standard can show anything.
                    if decoded == 0, tick >= Self.mediaSourceStartupGrace,
                       await transport.videoSourceCount == 0,
                       self?.ownsMedia(startupMedia, on: transport) == true,
                       self?.fallBackToStandard(
                           reason: "no video reached this device") == true {
                        return
                    }
                    guard firAttempts < 3,
                          await transport.isReadyForVideoKeyframeRecovery() || tick >= 6,
                          await recoveryCoordinator.begin() else {
                        continue
                    }
                    guard self?.ownsMedia(startupMedia, on: transport) == true else {
                        await recoveryCoordinator.finish()
                        return
                    }
                    firAttempts += 1
                    log.warning("Startup media watchdog: \(decoded)/\(sources) sources decoding "
                        + "(attempt \(firAttempts)); requesting native FIR after rate settled")
                    await transport.requestVideoKeyframe()
                    await recoveryCoordinator.finish()
                }
                guard let self, let transport, self.ownsMedia(startupMedia, on: transport) else { return }
                let reason = "\(lastStatus.decoded)/\(lastStatus.sources) bands decoding "
                    + "after \(firAttempts) FIR attempts"

                // Try the cheap repair first. A fresh stream offer carries new
                // parameter sets and an IRAP, which is what a damaged startup
                // burst actually needs; dropping the whole connection for it
                // costs a handshake, authentication and a media renegotiation,
                // and surfaces to the user as a dropped session. If the new
                // generation fails too, its own watchdog escalates from here.
                if self.requestMediaStreamRestart(reason: reason) {
                    // A server that simply ignores the re-request produces
                    // neither, so no replacement watchdog is ever spawned.
                    // Returning unconditionally here would leave the session
                    // `.connected` on a blank screen with nothing retrying,
                    // which is the exact failure `failAfterMediaBootstrapExhausted`
                    // exists to avoid. Hold the escalation open until a
                    // successor actually takes ownership.
                    for _ in 1...5 {
                        try? await Task.sleep(for: .seconds(1))
                        guard self.ownsMedia(startupMedia, on: transport) else { return }
                        // The re-request can also be answered with a fresh
                        // IRAP inside the current generation, in which case
                        // the bands simply start decoding and there is
                        // nothing left to escalate.
                        if lastStatus.sources > 0, decodedBands.count >= lastStatus.sources {
                            log.info(
                                "Dead-band watchdog: recovered after a media "
                                    + "stream re-request")
                            self.noteMediaBootstrapHealthy()
                            return
                        }
                    }
                    log.error(
                        "Media stream re-request produced no replacement "
                            + "generation; escalating to a reconnect")
                }

                self.forceMediaBootstrapReconnect(
                    reason: reason,
                    retryTilesPerFrame:
                        lastStatus.sources == 1 && lastStatus.decoded == 0 ? 4 : nil)
            }
        }

        if let transport = transportSession {
            Self.superviseDecodeOutput(
                of: manager, display: 0, decodedBands: decodedBands,
                transport: transport, queue: mediaQueue, log: logger)
            if let secondaryManager, let secondaryDecodedBands {
                Self.superviseDecodeOutput(
                    of: secondaryManager, display: 1, decodedBands: secondaryDecodedBands,
                    transport: transport, queue: mediaQueue, log: logger)
            }
        }

        // VideoToolbox can accept a damaged sample synchronously and report its
        // missing-reference failure later. Rebuild it on the serial media queue,
        // retain the last rendered surface, and use native FIR to refresh it.
        if let transport = transportSession {
            let recoveryQueue = mediaQueue
            let recoveryManager = manager
            manager.onDecoderFailure = { [weak transport, weak recoveryManager] failure in
                guard let transport, let recoveryManager else { return }
                // The rebuild is paced by VideoStreamManager's cooldown: a
                // session rebuilt mid-reference-loss fails every dependent
                // picture until intra refresh completes, so hammering rebuilds
                // per failure churned 30+ VT sessions a second. Retry on a
                // timer instead until either the rebuild lands or the latch
                // clears with the stream still healthy.
                Task { [weak transport, weak recoveryManager] in
                    for attempt in 1...8 {
                        guard let transport,
                              let recoveryManager,
                              recoveryManager.isStreamActive,
                              recoveryManager.hasLatchedDecoderFailure else { return }
                        let rebuilt = await withCheckedContinuation { continuation in
                            recoveryQueue.async {
                                continuation.resume(
                                    returning: recoveryManager.recoverDecoderInSession())
                            }
                        }
                        if rebuilt {
                            await transport.requestVideoKeyframe(ssrc: failure.ssrc)
                            return
                        }
                        try? await Task.sleep(for: .milliseconds(150 * attempt))
                    }
                }
            }
        } else {
            manager.onDecoderFailure = nil
        }

        // Fast path for the high-rate video RTP: deliver decrypted packets
        // straight from the transport's background executor onto the media queue,
        // bypassing the main-actor `events` stream. Routing ~3000 packets/sec
        // through the main thread both burned CPU and made us fall behind and
        // drop packets.
        //
        // Installed SYNCHRONOUSLY (awaited) inside offer handling, before the
        // event loop touches the next event. The previous fire-and-forget Task
        // raced the stream start: the first packets — parameter sets and the
        // session's initial IRAP — could flow through the (buffered, slower)
        // events path while later packets took the sink path, reordering the
        // stream right at the decoder bootstrap. One scramble there and every
        // band renders garbage for the rest of the session, because this
        // stream could not be recovered without its negotiated loss feedback.
        // This was the GUI-only "macroblock mess": headless probes that
        // awaited the sink install decoded the same stream pixel-perfectly.
        if let transport = transportSession {
            let queue = mediaQueue
            let sinkManager = manager // VideoStreamManager is Sendable
            let sinkAudioPlayer = remoteAudioPlayer
            let playbackSynchronizer = appleMediaPlaybackSynchronizer
            let generationCoalescer = coalescer
            let generationLog = logger
            let videoDelay: (@Sendable (Data) -> UInt64)?
            if let playbackSynchronizer {
                videoDelay = { packet in
                    playbackSynchronizer.videoDelayNanos(for: packet)
                }
            } else {
                videoDelay = nil
            }
            let videoPacketCoalescer = OrderedMediaPacketCoalescer(
                queue: queue,
                delayNanos: videoDelay
            ) { packets in
                // A repeated offer restarts this same manager and replaces
                // this coalescer, which can still hold a drain delayed for
                // audio sync. Bound to its own stream generation, that drain
                // is dropped instead of feeding the replacement stream.
                if let stats = RenderCommitStats.shared {
                    for packet in packets {
                        stats.noteVideoPacket(bytes: packet.count)
                        let result = sinkManager.feedRTPData(
                            packet,
                            streamGeneration: streamGeneration)
                        stats.noteSubmittedAccessUnits(result.decodedNALUnitCount)
                    }
                } else {
                    sinkManager.feedRTPBatch(packets, streamGeneration: streamGeneration)
                }
            }
            let secondaryVideoPacketCoalescer = secondaryManager.map { manager in
                let secondaryStreamGeneration = manager.decodeProgress.streamGeneration
                return OrderedMediaPacketCoalescer(
                    queue: queue,
                    delayNanos: videoDelay
                ) { packets in
                    manager.feedRTPBatch(
                        packets,
                        streamGeneration: secondaryStreamGeneration)
                }
            }
            secondaryManager?.onDecoderFailure = { [weak transport, weak secondaryManager] failure in
                guard let transport, let secondaryManager else { return }
                queue.async {
                    _ = secondaryManager.recoverDecoderInSession()
                    Task { await transport.requestVideoKeyframe(ssrc: failure.ssrc, display: 1) }
                }
            }
            let prepareDecoder: @Sendable (UInt64, Int) -> Void = {
                [weak self, weak transport, sinkManager] generation, numberOfTiles in
                queue.async { [weak self, weak transport, sinkManager] in
                    guard sinkManager.decodeProgress.streamGeneration == streamGeneration else { return }
                    sinkManager.prepareForStreamReconfiguration(
                        mediaGeneration: generation,
                        numberOfTiles: numberOfTiles)
                    decodedBands.reset()
                    generationCoalescer.beginStreamGeneration(
                        generation,
                        expectedSourceCount: numberOfTiles)
                    if let secondaryManager,
                       let secondaryCoalescer,
                       let secondaryDecodedBands {
                        secondaryManager.prepareForStreamReconfiguration(
                            mediaGeneration: generation,
                            numberOfTiles: numberOfTiles)
                        secondaryDecodedBands.reset()
                        secondaryCoalescer.beginStreamGeneration(
                            generation,
                            expectedSourceCount: numberOfTiles)
                    }

                    // The connection-level startup watchdog cannot validate a
                    // replacement generation: its SSRC set belongs to retired
                    // media. Require every new tile to decode before declaring
                    // this generation live, otherwise the atomic renderer can
                    // retain the old whole-screen frame forever.
                    let media = MediaIdentity(stream: streamGeneration, generation: generation)
                    Task { @MainActor [weak self, weak transport, recoveryCoordinator] in
                        guard let transport else { return }
                        // A resume may first have to wake the Mac's display. It
                        // had this many tiles before, so do not try others.
                        let isResuming: Bool
                        switch await transport.appleMediaPause {
                        case .stopped: return // A replacement decoder has nothing to decode yet.
                        case .off: isResuming = false
                        case .resuming, .awaitingPicture: isResuming = true
                        }
                        let attempts = isResuming ? Self.mediaSourceStartupGrace : 8
                        for attempt in 1...attempts {
                            for _ in 1...10 where decodedBands.count < numberOfTiles {
                                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                            }
                            // A repeated stream offer reuses the manager and
                            // media generation, but replaces decodedBands.
                            guard self?.ownsMedia(media, on: transport) == true else { return }
                            let decoded = decodedBands.count
                            if decoded >= numberOfTiles { break }
                            if !isResuming, numberOfTiles == 1, decoded == 0, attempt >= 3,
                               await transport.videoSourceCount == 0 {
                                guard self?.ownsMedia(media, on: transport) == true else { return }
                                self?.forceMediaBootstrapReconnect(
                                    reason: "one-picture reconfiguration produced no video source",
                                    retryTilesPerFrame: 4)
                                return
                            }
                            let ready = await transport.isReadyForVideoKeyframeRecovery()
                            guard (ready || attempt >= 4),
                                  await recoveryCoordinator.begin() else { continue }
                            guard self?.ownsMedia(media, on: transport) == true else {
                                await recoveryCoordinator.finish()
                                return
                            }
                            generationLog.warning(
                                "Media generation \(generation) has \(decoded)/"
                                    + "\(numberOfTiles) decoded tiles; requesting FIR "
                                    + "attempt \(attempt)")
                            await transport.requestVideoKeyframe()
                            await recoveryCoordinator.finish()
                        }
                        guard let self, self.ownsMedia(media, on: transport) else { return }
                        let decoded = decodedBands.count
                        if decoded >= numberOfTiles {
                            await self.noteMediaGenerationHealthy(
                                media, on: transport, endsPause: isResuming)
                            return
                        }
                        if isResuming {
                            self.giveUpPausingMedia(reason: "the stream did not come back")
                        }
                        self.forceMediaBootstrapReconnect(
                            reason: "generation \(generation): \(decoded)/"
                                + "\(numberOfTiles) tiles decoding",
                            retryTilesPerFrame:
                                !isResuming && numberOfTiles == 1 && decoded == 0 ? 4 : nil)
                    }
                }
            }
            await transport.installAppleMediaGenerationSink(
                initializingDecoder: prepareDecoder
            ) { generation, numberOfTiles in
                // Only a new negotiation retires the audio timeline. An offer
                // can replace the decoder while playback and clocks stay live.
                playbackSynchronizer?.reset()
                videoPacketCoalescer.discardPending()
                secondaryVideoPacketCoalescer?.discardPending()
                prepareDecoder(generation, numberOfTiles)
                sinkAudioPlayer?.reset()
            }
            if let playbackSynchronizer {
                await transport.setAppleMediaSenderClockSink {
                    [weak playbackSynchronizer] mapping in
                    playbackSynchronizer?.noteSenderClock(mapping)
                }
            } else {
                await transport.setAppleMediaSenderClockSink(nil)
            }
            await transport.setAppleRemoteDisplaySizeSink { [weak self, weak transport, weak sinkManager] width, height in
                let request = transport?.latestVirtualDisplayRequest
                if let request {
                    sinkManager?.expectVirtualDisplay(
                        width: Int(width), height: Int(height), mediaGeneration: request.mediaGeneration)
                }
                Task { @MainActor in
                    guard let self, let transport, self.transportSession === transport else { return }
                    await self.applyRequestedRemoteDisplayGeometry(
                        width: width, height: height, request: request)
                }
            }
            // Scoped to this offer: the transport detaches the sink when it
            // publishes the next one and holds that stream's first packets
            // until this function has restarted the decoder and installed the
            // replacement. Left attached, they would land in this stream's
            // coalescer, which is bound to a generation the restart retires.
            await transport.setAppleMediaRoutedRTPBatchSink({ packets in
                var primaryBatch: [Data] = []
                var secondaryBatch: [Data] = []
                primaryBatch.reserveCapacity(packets.count)
                for (packet, displayIndex) in packets {
                    if AppleRemoteAudioPlayer.canHandleRTPPacket(packet) {
                        sinkAudioPlayer?.enqueueRTPPacket(packet)
                    } else if displayIndex == 1,
                              secondaryVideoPacketCoalescer != nil {
                        secondaryBatch.append(packet)
                    } else {
                        primaryBatch.append(packet)
                    }
                }
                if !primaryBatch.isEmpty {
                    videoPacketCoalescer.enqueue(contentsOf: primaryBatch)
                }
                if !secondaryBatch.isEmpty {
                    secondaryVideoPacketCoalescer?.enqueue(contentsOf: secondaryBatch)
                }
            }, retiresOnStreamOffer: true)
        }
    }

    /// Route decrypted Apple media without allowing system audio to enter the
    /// HEVC demuxer. This also covers the brief event-stream path before the
    /// transport installs its direct high-rate sink.
    private func routeAppleMediaRTPPacket(_ packet: Data) {
        if AppleRemoteAudioPlayer.canHandleRTPPacket(packet) {
            remoteAudioPlayer?.enqueueRTPPacket(packet)
        } else {
            let manager = videoStreamManager
            mediaQueue.async { manager?.feedRTPData(packet) }
        }
    }


    private func mapProtocolError(_ error: VNCProtocolError) -> VNCError {
        switch error {
        case .authenticationFailed(let reason):
            return .authenticationFailed(reason)
        case .connectionClosed:
            return .connectionFailed(String(localized: "Connection closed by server", bundle: .module))
        case .timeout:
            return .connectionFailed(String(localized: "Connection timed out", bundle: .module))
        case .ioError(let detail):
            return .connectionFailed(detail)
        case .encryptionRefused:
            return .connectionFailed(error.localizedDescription)
        case .unsupportedVersion:
            return .unsupportedFeature(String(localized: "Server protocol version not supported", bundle: .module))
        case .unsupportedEncoding(let id):
            return .unsupportedFeature(String(localized: "Encoding \(id) not supported", bundle: .module))
        default:
            return .protocolError(error)
        }
    }
}

/// Carries a decoded pixel buffer across the (main-actor) hop to the renderer.
/// CVPixelBuffer isn't Sendable, but we hand off ownership and only touch it on
/// the main thread.
struct SendablePixelBuffer: @unchecked Sendable {
    let buffer: CVPixelBuffer
    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }
}

/// Diagnostic: saves periodic PNGs of decoded band buffers exactly as they are
/// handed to the renderer. Capture is strictly opt-in through
/// `ROOTSHELL_VNC_FRAME_OUT_DIR=<dir>`; ordinary Debug and Release sessions do
/// not write screen contents to disk.
/// Lets a live GUI session's decode output be compared against what the screen
/// shows, isolating decode-path vs display-path corruption. PNG encoding runs
/// on a background queue so the tap doesn't perturb delivery timing.
final class DiagnosticFrameDumper: @unchecked Sendable {
    private let dir: String
    private let lock = NSLock()
    private var perBandCounter: [UInt32: Int] = [:]
    private var dumpsRemaining = 60
    private let queue = DispatchQueue(label: "com.rootshell.vnc.framedump", qos: .utility)
    private let ciContext = CIContext()

    static func fromEnvironment() -> DiagnosticFrameDumper? {
        let fileManager = FileManager.default
        let environment = ProcessInfo.processInfo.environment
        guard let root = configuredRoot(environment: environment) else { return nil }

        let sessionDirectory = root.appendingPathComponent(
            UUID().uuidString,
            isDirectory: true)
        do {
            try fileManager.createDirectory(
                at: sessionDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
        } catch {
            VNCLogger(category: "FrameCapture").warning(
                "Could not create decoded-frame capture directory: \(error.localizedDescription)")
            return nil
        }
        VNCLogger(category: "FrameCapture").info(
            "Capturing decoded frames in \(sessionDirectory.path)")
        return DiagnosticFrameDumper(dir: sessionDirectory.path)
    }

    static func configuredRoot(environment: [String: String]) -> URL? {
        #if DEBUG
        guard let explicit = VNCDiagnostics.value(
            for: "ROOTSHELL_VNC_FRAME_OUT_DIR",
            environment: environment) else { return nil }
        return URL(fileURLWithPath: explicit, isDirectory: true)
        #else
        nil
        #endif
    }

    private init(dir: String) {
        self.dir = dir
    }

    func maybeDump(_ pixelBuffer: CVPixelBuffer, ssrc: UInt32) {
        #if DEBUG
        lock.lock()
        let n = perBandCounter[ssrc, default: 0]
        perBandCounter[ssrc] = n + 1
        // One dump per band every ~2 s of frames, bounded for the session.
        guard n % 120 == 0, dumpsRemaining > 0 else {
            lock.unlock()
            return
        }
        dumpsRemaining -= 1
        lock.unlock()

        let box = SendablePixelBuffer(pixelBuffer)
        let path = "\(dir)/gui_n\(n)_band\(ssrc & 0xffff).png"
        queue.async { [ciContext] in
            guard FileManager.default.createFile(
                atPath: path,
                contents: nil,
                attributes: [.posixPermissions: 0o600]) else { return }
            let ci = CIImage(cvPixelBuffer: box.buffer)
            guard let cg = ciContext.createCGImage(ci, from: ci.extent),
                  let dest = CGImageDestinationCreateWithURL(
                    URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) else { return }
            CGImageDestinationAddImage(dest, cg, nil)
            CGImageDestinationFinalize(dest)
        }
        #endif
    }
}

/// Tracks which video sources (bands) have delivered at least one decoded
/// frame; the dead-band watchdog compares this against the transport's count.
final class DecodedBandTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var ssrcs: Set<UInt32> = []
    private var frames: UInt64 = 0

    func record(_ ssrc: UInt32) {
        lock.lock()
        ssrcs.insert(ssrc)
        frames &+= 1
        lock.unlock()
    }

    func reset() {
        lock.lock()
        ssrcs.removeAll(keepingCapacity: true)
        frames = 0
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return ssrcs.count
    }

    var frameCount: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }
}

/// Detects a decoder/display wedge from progress counters. The detector is
/// deliberately ignorant of pixels: it fires only when new compressed access
/// units are submitted but delivered-frame progress remains unchanged.
struct DecodeOutputStallDetector {
    private var previousSubmittedFrameCount: UInt64 = 0
    private var previousDeliveredFrameCount: UInt64 = 0
    private var stalledSinceNanos: UInt64?
    private var lastRecoveryNanos: UInt64 = 0

    let stallThresholdNanos: UInt64
    let recoveryCooldownNanos: UInt64

    init(
        stallThresholdNanos: UInt64 = 1_000_000_000,
        recoveryCooldownNanos: UInt64 = 2_000_000_000
    ) {
        self.stallThresholdNanos = stallThresholdNanos
        self.recoveryCooldownNanos = recoveryCooldownNanos
    }

    mutating func observe(
        submittedFrameCount: UInt64,
        deliveredFrameCount: UInt64,
        nowNanos: UInt64
    ) -> Bool {
        let submissionsAdvanced = submittedFrameCount > previousSubmittedFrameCount
        let outputAdvanced = deliveredFrameCount > previousDeliveredFrameCount
        previousSubmittedFrameCount = submittedFrameCount
        previousDeliveredFrameCount = deliveredFrameCount

        if outputAdvanced {
            stalledSinceNanos = nil
            return false
        }
        guard submissionsAdvanced else { return false }
        guard let stalledSinceNanos else {
            self.stalledSinceNanos = nowNanos
            return false
        }
        guard nowNanos &- stalledSinceNanos >= stallThresholdNanos else { return false }
        guard lastRecoveryNanos == 0
                || nowNanos &- lastRecoveryNanos >= recoveryCooldownNanos else { return false }
        lastRecoveryNanos = nowNanos
        return true
    }
}

/// Escalation policy for a latched recovery gate. Pure timing state: the
/// caller performs the actions and commits them via the note methods, so an
/// action that could not run (busy recovery coordinator) is re-offered on the
/// next observation instead of being silently consumed.
///
/// Ladder: 2 s grace for NACK/AFB retransmission, first FIR when the rate
/// controller settles (bounded at 4 s — a busy screen may never settle), then
/// escalating retries that first step the advertised bitrate down, and a
/// decoder rebuild as last resort. Every threshold is an absolute bound on
/// gate age; nothing in the ladder can defer recovery indefinitely.
struct GatedRecoveryEscalator {
    enum Action: Equatable {
        case none
        case requestFIR
        case backoffThenFIR
        case rebuildDecoderAndFIR
    }

    private var gateObservedSinceNanos: UInt64?
    private var lastFIRNanos: UInt64?
    private var lastRebuildNanos: UInt64 = 0
    private(set) var firAttempts = 0

    let graceNanos: UInt64
    let forcedFirstFIRNanos: UInt64
    let retryIntervalsNanos: [UInt64]
    let rebuildGateAgeNanos: UInt64
    let rebuildAttemptThreshold: Int
    let rebuildCooldownNanos: UInt64

    init(
        graceNanos: UInt64 = 2_000_000_000,
        forcedFirstFIRNanos: UInt64 = 4_000_000_000,
        retryIntervalsNanos: [UInt64] = [1_500_000_000, 2_000_000_000, 3_000_000_000],
        rebuildGateAgeNanos: UInt64 = 12_000_000_000,
        rebuildAttemptThreshold: Int = 5,
        rebuildCooldownNanos: UInt64 = 10_000_000_000
    ) {
        self.graceNanos = graceNanos
        self.forcedFirstFIRNanos = forcedFirstFIRNanos
        self.retryIntervalsNanos = retryIntervalsNanos
        self.rebuildGateAgeNanos = rebuildGateAgeNanos
        self.rebuildAttemptThreshold = rebuildAttemptThreshold
        self.rebuildCooldownNanos = rebuildCooldownNanos
    }

    mutating func observe(gated: Bool, readyForKeyframe: Bool, nowNanos: UInt64) -> Action {
        guard gated else {
            gateObservedSinceNanos = nil
            lastFIRNanos = nil
            firAttempts = 0
            return .none
        }
        let since: UInt64
        if let existing = gateObservedSinceNanos {
            since = existing
        } else {
            gateObservedSinceNanos = nowNanos
            since = nowNanos
        }
        let gateAge = nowNanos &- since
        guard gateAge >= graceNanos else { return .none }

        guard let lastFIRNanos else {
            // First FIR: prefer waiting for the rate controller to settle,
            // but a busy screen can stay unsettled forever — bound it.
            return (readyForKeyframe || gateAge >= forcedFirstFIRNanos)
                ? .requestFIR
                : .none
        }
        let intervalIndex = min(max(firAttempts - 1, 0), retryIntervalsNanos.count - 1)
        guard nowNanos &- lastFIRNanos >= retryIntervalsNanos[intervalIndex] else {
            return .none
        }
        if gateAge >= rebuildGateAgeNanos || firAttempts >= rebuildAttemptThreshold,
           lastRebuildNanos == 0 || nowNanos &- lastRebuildNanos >= rebuildCooldownNanos {
            return .rebuildDecoderAndFIR
        }
        // Retries do not wait for readiness — the bound is the point. The
        // caller steps the advertised bitrate down first so the retry IDR is
        // smaller and deliverable while motion continues.
        return .backoffThenFIR
    }

    mutating func noteFIRRequested(nowNanos: UInt64) {
        lastFIRNanos = nowNanos
        firAttempts += 1
    }

    /// A rebuild re-enters the retry ladder with a fresh decoder; the FIR
    /// that accompanies it is counted separately via noteFIRRequested.
    mutating func noteDecoderRebuilt(nowNanos: UInt64) {
        lastRebuildNanos = nowNanos
        firAttempts = 0
    }
}

/// Retains a complete compound HEVC surface set. Moving bands are frozen into
/// one coherent publish set; Apple change-gates static tiles, so the bounded
/// fallback may pair a dirty tile with the last displayed static surface.
struct AtomicBandFrameAccumulator<Value> {
    let expectedSourceCount: Int
    private var sources: Set<UInt32> = []
    private var latest: [UInt32: Value] = [:]
    private var pendingSources: Set<UInt32> = []
    /// Freeze a synchronized surface set as soon as every band has advanced.
    /// Later decoder callbacks belong to the next set and must not overwrite
    /// one member of this set before the main thread presents it.
    private var synchronizedFrame: [UInt32: Value]?

    init(expectedSourceCount: Int) {
        self.expectedSourceCount = expectedSourceCount
    }

    mutating func submit(source: UInt32, value: Value) {
        sources.insert(source)
        latest[source] = value
        pendingSources.insert(source)
        promoteSynchronizedFrameIfPossible()
    }

    var hasSynchronizedFrame: Bool {
        synchronizedFrame != nil
    }

    var hasCompletePendingSnapshot: Bool {
        sources.count == expectedSourceCount
            && sources.allSatisfy { latest[$0] != nil }
            && !pendingSources.isEmpty
    }

    mutating func takeSynchronizedFrame() -> [UInt32: Value]? {
        guard let frame = synchronizedFrame else { return nil }
        synchronizedFrame = nil
        promoteSynchronizedFrameIfPossible()
        return frame
    }

    /// Bounded-latency escape hatch for Apple's change-gated tiles. If only a
    /// dirty band emits, publish it with the retained static bands after the
    /// coalescing deadline instead of waiting forever.
    mutating func takeLatestPendingSnapshot() -> [UInt32: Value]? {
        guard synchronizedFrame == nil, hasCompletePendingSnapshot else {
            return nil
        }
        pendingSources.removeAll(keepingCapacity: true)
        return latest.filter { sources.contains($0.key) }
    }

    private mutating func promoteSynchronizedFrameIfPossible() {
        guard synchronizedFrame == nil,
              sources.count == expectedSourceCount,
              pendingSources.count == expectedSourceCount else { return }
        synchronizedFrame = latest.filter { sources.contains($0.key) }
        pendingSources.removeAll(keepingCapacity: true)
    }
}

/// Env-gated (`ROOTSHELL_VNC_RENDER_STATS=1`) per-second render-path telemetry.
/// Prints decoded-frame arrivals, commit counts by path, main-thread hop
/// latency, and `setBands` duration — the GUI-only stretch of the pipeline
/// that headless probes cannot observe.
final class RenderCommitStats: @unchecked Sendable {
    static let shared: RenderCommitStats? =
        VNCDiagnostics.isEnabled("ROOTSHELL_VNC_RENDER_STATS")
            ? RenderCommitStats()
            : nil

    private let lock = NSLock()
    private var framesIn = 0
    private var immediateCommits = 0
    private var fallbackCommits = 0
    private var committedBands = 0
    private var hopLatenciesNanos: [UInt64] = []
    private var setBandsDurationsNanos: [UInt64] = []
    private var videoPackets = 0
    private var videoBytes = 0
    private var submittedAccessUnits = 0
    private var tick = 0
    private let timer: DispatchSourceTimer

    private init() {
        timer = DispatchSource.makeTimerSource(
            queue: DispatchQueue(label: "com.rootshell.vnc.render-stats"))
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.emit() }
        timer.resume()
    }

    func noteFrameIn() {
        lock.lock(); framesIn += 1; lock.unlock()
    }

    func noteVideoPacket(bytes: Int) {
        lock.lock(); videoPackets += 1; videoBytes += bytes; lock.unlock()
    }

    func noteSubmittedAccessUnits(_ count: Int) {
        guard count > 0 else { return }
        lock.lock(); submittedAccessUnits += count; lock.unlock()
    }

    func noteCommit(
        immediate: Bool,
        bandCount: Int,
        hopLatencyNanos: UInt64,
        setBandsNanos: UInt64
    ) {
        lock.lock()
        if immediate { immediateCommits += 1 } else { fallbackCommits += 1 }
        committedBands += bandCount
        if hopLatenciesNanos.count < 4096 { hopLatenciesNanos.append(hopLatencyNanos) }
        if setBandsDurationsNanos.count < 4096 { setBandsDurationsNanos.append(setBandsNanos) }
        lock.unlock()
    }

    private func emit() {
        lock.lock()
        tick += 1
        let t = tick
        let frames = framesIn
        let immediate = immediateCommits
        let fallback = fallbackCommits
        let bands = committedBands
        let hops = hopLatenciesNanos.sorted()
        let durations = setBandsDurationsNanos.sorted()
        let packets = videoPackets
        let kilobytes = videoBytes / 1024
        let submitted = submittedAccessUnits
        framesIn = 0
        immediateCommits = 0
        fallbackCommits = 0
        committedBands = 0
        videoPackets = 0
        videoBytes = 0
        submittedAccessUnits = 0
        hopLatenciesNanos.removeAll(keepingCapacity: true)
        setBandsDurationsNanos.removeAll(keepingCapacity: true)
        lock.unlock()

        func ms(_ sorted: [UInt64], _ p: Double) -> Double {
            guard !sorted.isEmpty else { return 0 }
            let idx = min(sorted.count - 1, Int(Double(sorted.count) * p))
            return Double(sorted[idx]) / 1_000_000
        }
        VNCLogger(category: "RenderStats").debug(String(
            format: "RSTAT t=%03d pkts=%d kB=%d sub=%d in=%d commits=%d (imm=%d fb=%d) bands=%d "
                + "hop p50=%.1fms p95=%.1fms max=%.1fms "
                + "setBands p50=%.2fms max=%.2fms",
            t, packets, kilobytes, submitted,
            frames, immediate + fallback, immediate, fallback, bands,
            ms(hops, 0.5), ms(hops, 0.95), ms(hops, 1.0),
            ms(durations, 0.5), ms(durations, 1.0)))
    }
}

/// Delivers synchronized decoded screen bands to the main-thread renderer.
/// Multi-band Metal compositing runs on a dedicated `.userInteractive` serial
/// queue off `@MainActor` so GPU scheduling and completion waits never stall
/// pointer/keyboard input; `@MainActor` only enqueues the finished surface.
final class BandFrameCoalescer: @unchecked Sendable {
    private struct PreparedFrame: @unchecked Sendable {
        let bands: [UInt32: CVPixelBuffer]
        let composedFrame: CVPixelBuffer?
        let composedConfig: VideoBandLayerRenderer.CompositeConfiguration
        let immediate: Bool
        let generation: UInt64
        let scheduledNanos: UInt64
    }

    private let lock = NSLock()
    private var accumulator = AtomicBandFrameAccumulator<CVPixelBuffer>(
        expectedSourceCount: Int(AppleMediaVideoMode.negotiatedTilesPerFrame))
    private var immediateHopScheduled = false
    private var fallbackHopScheduled = false
    private var mainHopScheduled = false
    private var invalidated = false
    private var pendingPresentation: PreparedFrame?
    private var streamGeneration: UInt64 = 0
    private let renderer: VideoBandLayerRenderer
    private let compositeQueue = DispatchQueue(
        label: "com.rootshell.vnc.band.composite",
        qos: .userInteractive)
    /// Half a 60 Hz refresh and roughly one 120 Hz refresh. Normally every
    /// moving band arrives first and is presented immediately; this deadline
    /// applies only when the server suppresses an unchanged band.
    private let fallbackDelay = DispatchTimeInterval.milliseconds(8)

    init(
        renderer: VideoBandLayerRenderer,
        expectedSourceCount: Int = Int(AppleMediaVideoMode.negotiatedTilesPerFrame)
    ) {
        self.renderer = renderer
        accumulator = AtomicBandFrameAccumulator(
            expectedSourceCount: expectedSourceCount)
    }

    /// Test hook: true once background composition has staged a prepared frame
    /// waiting for its main-thread presentation callback.
    var hasPendingPresentationForTesting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return pendingPresentation != nil
    }

    /// Permanently retire this coalescer on disconnect or stream replacement so
    /// in-flight composite work and queued main-thread callbacks can never
    /// repopulate the renderer with a previous desktop.
    func invalidate() {
        lock.lock()
        invalidated = true
        streamGeneration &+= 1
        accumulator = AtomicBandFrameAccumulator<CVPixelBuffer>(
            expectedSourceCount: accumulator.expectedSourceCount)
        immediateHopScheduled = false
        fallbackHopScheduled = false
        mainHopScheduled = false
        pendingPresentation = nil
        lock.unlock()
    }

    /// Drop decoded values staged from the retired media generation and queue
    /// the visual handoff before any subsequently submitted frame can queue its
    /// own main-thread hop. The renderer keeps showing its last committed
    /// surfaces until that first replacement frame exists.
    func beginStreamGeneration(
        _ generation: UInt64,
        expectedSourceCount: Int
    ) {
        lock.lock()
        guard !invalidated else {
            lock.unlock()
            return
        }
        streamGeneration = generation
        accumulator = AtomicBandFrameAccumulator<CVPixelBuffer>(
            expectedSourceCount: expectedSourceCount)
        immediateHopScheduled = false
        fallbackHopScheduled = false
        mainHopScheduled = false
        pendingPresentation = nil
        lock.unlock()

        // Enqueue the renderer reset through `compositeQueue` before any
        // new-generation frame can stage on `DispatchQueue.main`. Retired
        // main-queue callbacks check `expectedGeneration == streamGeneration`
        // and exit without touching the new generation's slot.
        compositeQueue.async { [self, renderer] in
            lock.lock()
            let active = !invalidated && streamGeneration == generation
            lock.unlock()
            guard active else { return }
            DispatchQueue.main.async { [self] in
                lock.lock()
                let stillActive = !invalidated && streamGeneration == generation
                lock.unlock()
                guard stillActive else { return }
                MainActor.assumeIsolated {
                    renderer.beginStreamGeneration(
                        expectedBandCount: expectedSourceCount)
                }
            }
        }
    }

    func submit(ssrc: UInt32, pixelBuffer: CVPixelBuffer) {
        RenderCommitStats.shared?.noteFrameIn()
        lock.lock()
        guard !invalidated else {
            lock.unlock()
            return
        }
        accumulator.submit(source: ssrc, value: pixelBuffer)
        let shouldScheduleImmediate = accumulator.hasSynchronizedFrame
            && !immediateHopScheduled
        let shouldScheduleFallback = accumulator.hasCompletePendingSnapshot
            && !fallbackHopScheduled
        let generation = streamGeneration
        if shouldScheduleImmediate { immediateHopScheduled = true }
        if shouldScheduleFallback { fallbackHopScheduled = true }
        lock.unlock()

        if shouldScheduleImmediate {
            scheduleImmediateComposite(generation: generation)
        }
        if shouldScheduleFallback {
            scheduleFallbackComposite(generation: generation)
        }
    }

    private func scheduleImmediateComposite(generation: UInt64) {
        let scheduledNanos = DispatchTime.now().uptimeNanoseconds
        compositeQueue.async { [self] in
            lock.lock()
            guard !invalidated, generation == streamGeneration else {
                // This hop was queued by the retired media generation. Its
                // accumulator was deliberately discarded; leave the new
                // generation's scheduled-hop state untouched.
                lock.unlock()
                return
            }
            let frames = accumulator.takeSynchronizedFrame()
            immediateHopScheduled = false
            let scheduleNext = accumulator.hasSynchronizedFrame
            if scheduleNext { immediateHopScheduled = true }
            let scheduleFallback = accumulator.hasCompletePendingSnapshot
                && !fallbackHopScheduled
            if scheduleFallback { fallbackHopScheduled = true }
            lock.unlock()

            if let frames, !frames.isEmpty {
                composeAndStageForMain(
                    frames: frames,
                    immediate: true,
                    generation: generation,
                    scheduledNanos: scheduledNanos)
            }
            if scheduleNext {
                scheduleImmediateComposite(generation: generation)
            }
            if scheduleFallback {
                scheduleFallbackComposite(generation: generation)
            }
        }
    }

    private func scheduleFallbackComposite(generation: UInt64) {
        let deadlineNanos = DispatchTime.now().uptimeNanoseconds
            &+ UInt64(8_000_000)
        compositeQueue.asyncAfter(deadline: .now() + fallbackDelay) { [self] in
            lock.lock()
            guard !invalidated, generation == streamGeneration else {
                lock.unlock()
                return
            }
            let frames = accumulator.takeLatestPendingSnapshot()
            fallbackHopScheduled = false
            lock.unlock()
            guard let frames, !frames.isEmpty else { return }
            composeAndStageForMain(
                frames: frames,
                immediate: false,
                generation: generation,
                scheduledNanos: deadlineNanos)
        }
    }

    private func composeAndStageForMain(
        frames: [UInt32: CVPixelBuffer],
        immediate: Bool,
        generation: UInt64,
        scheduledNanos: UInt64
    ) {
        let config = renderer.compositeConfiguration
        let composedFrame: CVPixelBuffer?
        if config.isPresentationSuspended {
            // Skip GPU compositing while presentation is suspended; the
            // renderer retains the latest bands and composes once on resume.
            composedFrame = nil
        } else if config.width > 0, config.height > 0 {
            composedFrame = renderer.sharedCompositor.compose(
                bands: frames,
                width: config.width,
                height: config.height,
                centersSinglePicture: config.centersSinglePicture)
        } else {
            composedFrame = nil
        }

        lock.lock()
        guard !invalidated, generation == streamGeneration else {
            lock.unlock()
            return
        }
        // Latest-wins staging keeps MainActor immune to frame bursts and bounds
        // the compositor's CVPixelBufferPool to a few in-flight surfaces.
        pendingPresentation = PreparedFrame(
            bands: frames,
            composedFrame: composedFrame,
            composedConfig: config,
            immediate: immediate,
            generation: generation,
            scheduledNanos: scheduledNanos)
        let shouldScheduleMain = !mainHopScheduled
        if shouldScheduleMain { mainHopScheduled = true }
        lock.unlock()

        if shouldScheduleMain {
            DispatchQueue.main.async { [self] in
                drainPendingPresentationOnMain(expectedGeneration: generation)
            }
        }
    }

    private func drainPendingPresentationOnMain(expectedGeneration: UInt64) {
        lock.lock()
        guard !invalidated, expectedGeneration == streamGeneration else {
            lock.unlock()
            return
        }
        let prepared = pendingPresentation
        pendingPresentation = nil
        mainHopScheduled = false
        lock.unlock()

        guard let prepared, prepared.generation == expectedGeneration else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let hopLatency = now > prepared.scheduledNanos ? now &- prepared.scheduledNanos : 0
        let started = now
        let immediate = prepared.immediate
        let bandCount = prepared.bands.count
        MainActor.assumeIsolated {
            renderer.presentPreparedBands(
                prepared.bands,
                composedFrame: prepared.composedFrame,
                composedConfig: prepared.composedConfig)
        }
        RenderCommitStats.shared?.noteCommit(
            immediate: immediate,
            bandCount: bandCount,
            hopLatencyNanos: hopLatency,
            setBandsNanos: DispatchTime.now().uptimeNanoseconds &- started)
    }
}

#if canImport(UIKit) && !targetEnvironment(macCatalyst)
/// Keeps the app running in the background until `end()` or expiry.
@MainActor
private final class BackgroundTaskAssertion {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init?(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            self?.end()
        }
        guard identifier != .invalid else { return nil }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
#endif
