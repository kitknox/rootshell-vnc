import CoreGraphics

/// One physical display that a Mac announces.
public struct VNCRemoteDisplay: Sendable, Equatable, Identifiable {
    /// The server's display ID.
    public let id: UInt32
    /// Position and size in the server's desktop, in pixels.
    public let frame: CGRect

    public init(id: UInt32, frame: CGRect) {
        self.id = id
        self.frame = frame
    }
}
