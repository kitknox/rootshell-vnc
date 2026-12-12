import Foundation

/// Apple's native magnification sample, separately framed from the begin/end
/// envelope. Pinch uses input event version 2 and subtype 3.
/// Wire reference: OpenScreens' published Apple Screen Sharing protocol notes.
public struct AppleMagnifyEvent: Equatable, Sendable {
    public static let messageType: UInt8 = 0x17
    static let payloadByteCount: UInt16 = 32
    static let inputEventVersion: UInt16 = 2
    static let magnifySubtype: UInt16 = 3
    static let gestureMask: UInt64 = 4

    public enum Phase: UInt64, Sendable {
        case began = 1
        case changed = 2
        case ended = 4
        case cancelled = 8
    }

    public let magnification: Double
    public package(set) var x: UInt16
    public package(set) var y: UInt16
    public let phase: Phase

    public init(magnification: Double, x: UInt16, y: UInt16, phase: Phase) {
        self.magnification = magnification
        self.x = x
        self.y = y
        self.phase = phase
    }

    public static func isSupported(
        serverVersion: ProtocolVersion?,
        capabilities: AppleServerCapabilities?
    ) -> Bool {
        // Apple Standard ServerInit can omit the command bitmap.
        serverVersion?.isApple == true
            && (capabilities?.supportsServerCommand(Self.messageType) ?? true)
    }
}
