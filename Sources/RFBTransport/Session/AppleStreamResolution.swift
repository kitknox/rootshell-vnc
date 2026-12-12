import Foundation
import RFBProtocol

/// Server-side scaling for the physical desktop in Apple Standard sessions.
public enum AppleStreamResolution: String, Sendable {
    case original, half, automatic
}

/// Apple scales the image and cursor shape, but input still uses desktop pixels.
/// Wait for the new geometry before changing coordinates or requesting another scale.
struct AppleStreamScaling {
    private(set) var resolution: AppleStreamResolution = .original
    private(set) var halfSize = false
    private(set) var pendingHalfSize: Bool?
    private var slowSamples = 0
    private var fastSamples = 0
    private var lastSample: UInt64?
    private var lastChange: UInt64?

    mutating func configure(
        _ requested: AppleStreamResolution,
        capabilities: AppleServerCapabilities?,
        usesMedia: Bool, virtual: Bool, hasDisplayInfo: Bool
    ) -> Data? {
        self = Self()
        // The HEVC encoder ignores SetServerScaling even though the control
        // channel reports scaled dimensions. Never mix those two geometries.
        guard !usesMedia, !virtual, hasDisplayInfo,
              capabilities?.supportsServerCommand(
                AppleServerCapabilities.serverScalingCommand) == true else { return nil }
        resolution = requested
        guard requested == .half else { return nil }
        pendingHalfSize = true
        return MessageWriter.writeAppleServerScaling(halfSize: true)
    }

    // A display selection or topology change can also produce a resize.
    // Accept only the requested ratio on both axes, allowing odd pixel sizes.
    mutating func confirmLayout(
        from source: (UInt16, UInt16), to target: (UInt16, UInt16)
    ) -> Bool {
        guard let pendingHalfSize else { return false }
        func matches(_ before: UInt16, _ after: UInt16) -> Bool {
            let (small, large) = pendingHalfSize ? (after, before) : (before, after)
            return small > 0 && small < large && abs(Int(small) * 2 - Int(large)) <= 1
        }
        guard matches(source.0, target.0), matches(source.1, target.1) else { return false }
        halfSize = pendingHalfSize
        self.pendingHalfSize = nil
        return true
    }

    mutating func cancelPending() {
        pendingHalfSize = nil
    }

    /// Full Quality can acknowledge the scale with DesktopSize alone. Move
    /// the last known monitor rectangles into the new framebuffer space too.
    static func rescaledLayout(
        _ displays: [AppleDisplayInfo],
        from source: (UInt16, UInt16), to target: (UInt16, UInt16)
    ) -> [AppleDisplayInfo] {
        guard source.0 > 0, source.1 > 0 else { return displays }
        // Scale edges rather than sizes so adjacent displays still meet
        // when the server rounds an odd pixel count.
        func x(_ value: Int64) -> Int64 { value * Int64(target.0) / Int64(source.0) }
        func y(_ value: Int64) -> Int64 { value * Int64(target.1) / Int64(source.1) }
        return displays.map { display in
            let left = Int64(display.originX)
            let top = Int64(display.originY)
            return AppleDisplayInfo(
                displayIndex: display.displayIndex,
                originX: Int32(clamping: x(left)),
                originY: Int32(clamping: y(top)),
                width: UInt32(clamping: x(left + Int64(display.width)) - x(left)),
                height: UInt32(clamping: y(top + Int64(display.height)) - y(top)),
                flags: display.flags)
        }
    }

    func desktopCoordinate(_ value: UInt16) -> UInt16 {
        halfSize ? UInt16(clamping: Int(value) * 2) : value
    }

    /// Time only the transfer of a substantial update, starting after its type
    /// byte. A static desktop can wait minutes between updates on a fast link.
    /// Require more evidence and headroom to quadruple the pixel count again.
    mutating func observe(bytes: Int, started: UInt64, now: UInt64) -> Data? {
        guard resolution == .automatic, pendingHalfSize == nil,
              bytes >= 16_384, now > started else { return nil }
        if let lastChange, now - lastChange < 5_000_000_000 { return nil }
        if let lastSample, now - lastSample > 3_000_000_000 {
            slowSamples = 0
            fastSamples = 0
        }
        lastSample = now
        let seconds = Double(now - started) / 1e9
        let mbps = Double(bytes) * 8 / seconds / 1e6
        if halfSize {
            fastSamples = seconds < 0.045 && mbps > 32 ? fastSamples + 1 : 0
            guard fastSamples >= 5 else { return nil }
        } else {
            guard seconds > 0.090, mbps < 20 else {
                slowSamples = 0
                return nil
            }
            slowSamples += 1
            guard slowSamples >= 2 || seconds > 0.300 else { return nil }
        }
        slowSamples = 0
        fastSamples = 0
        lastChange = now
        pendingHalfSize = !halfSize
        return MessageWriter.writeAppleServerScaling(halfSize: !halfSize)
    }
}
