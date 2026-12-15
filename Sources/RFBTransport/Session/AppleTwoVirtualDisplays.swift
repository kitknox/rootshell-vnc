import Foundation
import RFBProtocol

/// The display request of Apple's viewer for two virtual displays
/// (High Performance), as seen in the unified logs of Screen Sharing and
/// screensharingd (macOS 27).
///
/// - Apple sends it right after login, before SetEncodings and before the media
///   configuration, so the server builds both displays (about 2 s) before it
///   offers the two video streams.
/// - Display flags 0: no dynamic resolution with two displays.
/// - Mode flags 0: SDR.
/// - Maximum 3840x2160 pixels.
/// - Both records carry the same mode index 0, 0 and rotations 7. The server
///   lists one mode per display, so any other index is past the end of the list.
enum AppleTwoVirtualDisplays {
    /// Apple's viewer starts each display at 1920x1080 points, 2x.
    static let defaultPixelWidth: UInt16 = 3840
    static let defaultPixelHeight: UInt16 = 2160
    static let defaultPointWidth: UInt16 = 1920
    static let defaultPointHeight: UInt16 = 1080

    static let maximumPixelWidth: UInt32 = 3840
    static let maximumPixelHeight: UInt32 = 2160

    /// Apple's record says 369.45 x 207.82 mm for 1920x1080 points.
    static let millimetersPerPoint = Float(25.4 / 132.0)

    static let displayFlags: UInt32 = 0
    static let nativeModeIndex: UInt16 = 0
    static let preferredModeIndex: UInt16 = 0
    static let rotations: UInt32 = 7

    /// Two equal records, each with one mode of the given size.
    static func displays(
        pixelWidth: UInt16,
        pixelHeight: UInt16,
        pointWidth: UInt16,
        pointHeight: UInt16
    ) -> [AppleVirtualDisplay] {
        let mode = AppleVirtualDisplayMode(
            pixelWidth: UInt32(pixelWidth),
            pixelHeight: UInt32(pixelHeight),
            pointWidth: UInt32(pointWidth),
            pointHeight: UInt32(pointHeight),
            refreshRate: 60,
            flags: 0)
        return (0..<2).map { index in
            AppleVirtualDisplay(
                name: "rootshell Virtual Display \(index + 1)",
                flags: displayFlags,
                widthInMillimeters: Float(pointWidth) * millimetersPerPoint,
                heightInMillimeters: Float(pointHeight) * millimetersPerPoint,
                maximumPixelWidth: max(maximumPixelWidth, UInt32(pixelWidth)),
                maximumPixelHeight: max(maximumPixelHeight, UInt32(pixelHeight)),
                nativeModeIndex: nativeModeIndex,
                preferredModeIndex: preferredModeIndex,
                rotations: rotations,
                modes: [mode])
        }
    }
}
