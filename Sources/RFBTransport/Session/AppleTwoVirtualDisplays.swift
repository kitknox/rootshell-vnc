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
/// - Maximum 3840x2160 pixels.
/// - The bytes this library names `originX`, `originY` and `identifier` are
///   logged by the server as `nativeDisplayModeIndex`, `preferredDisplayModeIndex`
///   and `rotations`. Apple sends 0, 0 and 7 in both records. The older code put
///   the display's x position (3840) and 8 in the second record: a mode index
///   past the end of its one-mode list.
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
        pointHeight: UInt16,
        hdr: Bool = false
    ) -> [AppleVirtualDisplay] {
        let mode = AppleVirtualDisplayMode(
            pixelWidth: UInt32(pixelWidth),
            pixelHeight: UInt32(pixelHeight),
            pointWidth: UInt32(pointWidth),
            pointHeight: UInt32(pointHeight),
            refreshRate: 60,
            flags: hdr ? AppleVirtualDisplayMode.hdrFlag : 0)
        return (0..<2).map { index in
            AppleVirtualDisplay(
                name: "rootshell Virtual Display \(index + 1)",
                flags: displayFlags,
                widthInMillimeters: Float(pointWidth) * millimetersPerPoint,
                heightInMillimeters: Float(pointHeight) * millimetersPerPoint,
                maximumPixelWidth: max(maximumPixelWidth, UInt32(pixelWidth)),
                maximumPixelHeight: max(maximumPixelHeight, UInt32(pixelHeight)),
                originX: nativeModeIndex,
                originY: preferredModeIndex,
                identifier: rotations,
                modes: [mode])
        }
    }
}
