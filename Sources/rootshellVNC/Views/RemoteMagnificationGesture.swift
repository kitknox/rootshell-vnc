import RFBProtocol

/// Converts UIKit's cumulative scale to native remote magnification deltas.
/// The gesture owns its initial framebuffer point until end or cancellation.
struct RemoteMagnificationGesture {
    let x: UInt16
    let y: UInt16
    private var scale: Double = 1

    init(x: UInt16, y: UInt16) {
        self.x = x
        self.y = y
    }

    mutating func update(to newScale: Double) -> AppleMagnifyEvent? {
        guard newScale.isFinite, newScale > 0 else { return nil }
        let delta = newScale / scale - 1
        guard delta.isFinite, delta > -1, delta != 0 else { return nil }
        scale = newScale
        return AppleMagnifyEvent(magnification: delta, x: x, y: y, phase: .changed)
    }

    func boundary(_ phase: AppleMagnifyEvent.Phase) -> AppleMagnifyEvent {
        AppleMagnifyEvent(magnification: 0, x: x, y: y, phase: phase)
    }
}
