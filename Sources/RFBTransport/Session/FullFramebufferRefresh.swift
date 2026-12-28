import Foundation
import RFBProtocol

struct AppleDCTCoverageRegion: Equatable {
    let minX: Int
    let minY: Int
    let maxX: Int
    let maxY: Int

    func intersection(_ covered: Self) -> Self? {
        let intersectionMinX = max(minX, covered.minX)
        let intersectionMinY = max(minY, covered.minY)
        let intersectionMaxX = min(maxX, covered.maxX)
        let intersectionMaxY = min(maxY, covered.maxY)
        guard intersectionMinX < intersectionMaxX,
              intersectionMinY < intersectionMaxY else { return nil }
        return Self(minX: intersectionMinX, minY: intersectionMinY,
                    maxX: intersectionMaxX, maxY: intersectionMaxY)
    }

    func subtracting(_ covered: Self) -> [Self] {
        guard let overlap = intersection(covered) else { return [self] }

        var remainder: [AppleDCTCoverageRegion] = []
        if minY < overlap.minY {
            remainder.append(.init(
                minX: minX, minY: minY,
                maxX: maxX, maxY: overlap.minY))
        }
        if overlap.maxY < maxY {
            remainder.append(.init(
                minX: minX, minY: overlap.maxY,
                maxX: maxX, maxY: maxY))
        }
        if minX < overlap.minX {
            remainder.append(.init(
                minX: minX, minY: overlap.minY,
                maxX: overlap.minX, maxY: overlap.maxY))
        }
        if overlap.maxX < maxX {
            remainder.append(.init(
                minX: overlap.maxX, minY: overlap.minY,
                maxX: maxX, maxY: overlap.maxY))
        }
        return remainder
    }
}

/// Coverage of one non-incremental request. A type-1 band can finish a base
/// received during this request, but can also refer entirely to an older frame.
struct FullFramebufferRefresh {
    typealias Region = AppleDCTCoverageRegion

    let id: UUID
    let targets: [Region]
    let needsSnapshot: Bool
    private var uncovered: [Region]
    private var unrefined: [Region] = []
    private var baseReceivedAt: ContinuousClock.Instant?
    private var baseCredits = 0
    private var finalCredits: Int?

    init(id: UUID, targets: [Region], needsSnapshot: Bool = false) {
        self.id = id
        self.targets = targets
        self.needsSnapshot = needsSnapshot
        uncovered = targets
    }

    var hasBase: Bool { uncovered.isEmpty }
    var finished: Bool { finalCredits == 0 }

    // Stop delivery at the qualifying batch, before its credit returns.
    // A transport-only request has no snapshot consumer to release this hold.
    var holdsDecoder: Bool { needsSnapshot && finalCredits != nil }

    /// At the fallback deadline, draw the same boundary as for a fully
    /// refined image. Every batch already delivered must still decode.
    mutating func prepareSnapshot(at now: ContinuousClock.Instant, outstanding: Int) -> Bool {
        if let finalCredits { return finalCredits == 0 }
        guard let baseReceivedAt, baseCredits == 0,
              now - baseReceivedAt >= .seconds(2) else { return false }
        finalCredits = outstanding
        return finished
    }

    /// Apple origins may be negative. Only a combined framebuffer matching
    /// the layout's bounds shares its coordinates. SetDisplay can instead
    /// leave a single monitor at (0, 0) with the full layout still announced.
    static func targets(
        width: UInt16, height: UInt16, displays: [AppleDisplayInfo],
        screens: [RFBScreenLayout]
    ) -> [Region] {
        let frame = Region(minX: 0, minY: 0, maxX: Int(width), maxY: Int(height))
        var regions = displays.filter { $0.width > 0 && $0.height > 0 }.map {
            Region(minX: Int($0.originX), minY: Int($0.originY),
                   maxX: Int($0.originX) + Int($0.width), maxY: Int($0.originY) + Int($0.height))
        }
        if regions.isEmpty {
            regions = screens.filter { $0.width > 0 && $0.height > 0 }.map {
                Region(minX: Int($0.x), minY: Int($0.y),
                       maxX: Int($0.x) + Int($0.width), maxY: Int($0.y) + Int($0.height))
            }
        }
        guard regions.count > 1,
              let x = regions.map(\.minX).min(), let y = regions.map(\.minY).min(),
              regions.map(\.maxX).max() == x + Int(width),
              regions.map(\.maxY).max() == y + Int(height) else { return [frame] }
        return regions.map {
            Region(minX: $0.minX - x, minY: $0.minY - y, maxX: $0.maxX - x, maxY: $0.maxY - y)
        }
    }

    mutating func ingest(_ rects: [(FramebufferRect, Data)], outstanding: Int) {
        guard finalCredits == nil else { return }
        for (rect, payload) in rects where rect.width > 0 && rect.height > 0 {
            let covered = Region(
                minX: Int(rect.x), minY: Int(rect.y),
                maxX: Int(rect.x) + Int(rect.width), maxY: Int(rect.y) + Int(rect.height))
            let isBase: Bool
            switch rect.encoding {
            case .appleMultiVariantScreenshare:
                guard payload.count >= 5 else { continue }
                switch payload[payload.startIndex + 4] {
                case 0: isBase = true
                case 1:
                    unrefined = unrefined.flatMap { $0.subtracting(covered) }
                    continue
                default: continue
                }
            case .raw, .zlib, .zrle, .tight:
                isBase = false
            default:
                // CopyRect can reuse pre-request pixels. Metadata supplies none.
                continue
            }
            uncovered = uncovered.flatMap { $0.subtracting(covered) }
            unrefined = unrefined.flatMap { $0.subtracting(covered) }
            if isBase {
                unrefined += targets.compactMap { $0.intersection(covered) }
            }
        }
        // Freeze each credit count at the corresponding wire boundary. Later
        // traffic must not postpone the fallback on a continuously moving desktop.
        if hasBase {
            if baseReceivedAt == nil {
                baseReceivedAt = .now
                baseCredits = outstanding
            }
            if unrefined.isEmpty { finalCredits = outstanding }
        }
    }

    mutating func acknowledge() {
        if baseCredits > 0 { baseCredits -= 1 }
        if let finalCredits, finalCredits > 0 { self.finalCredits = finalCredits - 1 }
    }
}
