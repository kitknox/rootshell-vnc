import Foundation

/// The biggest picture this library makes room for. The size comes from the
/// server as two 16-bit numbers, so without a limit a broken or hostile server
/// can ask for 17 GB of memory, which ends the app.
public enum FramebufferSizeLimit {
    /// 1 GB at 4 bytes per pixel. A desktop of eight 6K displays fits: they
    /// have 163 million pixels.
    public static let maximumPixels = 256 * 1024 * 1024

    public static func allows(width: Int, height: Int) -> Bool {
        width * height <= maximumPixels
    }

    package static func check(width: UInt16, height: UInt16) throws {
        guard allows(width: Int(width), height: Int(height)) else {
            throw VNCProtocolError.protocolViolation(
                "The server sent a picture size that is too big: \(width)x\(height)")
        }
    }
}
