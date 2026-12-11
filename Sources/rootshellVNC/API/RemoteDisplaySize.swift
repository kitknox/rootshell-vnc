import CoreGraphics

struct RemoteDisplaySize: Sendable, Equatable {
    /// Apple's compound screen codec can advertise an 8192-pixel virtual
    /// display, but the public VideoToolbox path rejects full-width bands above
    /// 5120 pixels asynchronously with kVTVideoDecoderBadDataErr. Keep Match
    /// Client inside the largest coded dimension this receiver can sustain.
    private static let maximumDecodedPixelDimension: CGFloat = 5120

    /// The negotiated screen profile uses a 60 fps tier through 3840×2160 and
    /// a 30 fps tier for larger areas such as 3840×2304 and 3696×2416. A Match
    /// Client window larger than UHD must therefore trade
    /// a few percent of backing resolution for the full 60 fps.
    private static let maximumSustained60FPSPixelArea: CGFloat = 3840 * 2160

    let pixelWidth: UInt16
    let pixelHeight: UInt16
    let pointWidth: UInt16
    let pointHeight: UInt16

    /// A virtual display of a size the user chose, in whole points. It gets
    /// 2x2 pixels per point while that stays in the 60 fps tier and within
    /// the decoder's width and height, else one pixel per point. Nil for a
    /// size the codec cannot carry: smaller than 640x480 points, wider or
    /// taller than the decoder takes, or not whole 16-pixel columns and
    /// 8-pixel rows.
    static func fixed(pointSize: CGSize) -> RemoteDisplaySize? {
        guard pointSize.width.isFinite, pointSize.height.isFinite,
              pointSize.width >= 640, pointSize.height >= 480,
              pointSize.width <= maximumDecodedPixelDimension,
              pointSize.height <= maximumDecodedPixelDimension else { return nil }
        let pointWidth = Int(pointSize.width.rounded(.down))
        let pointHeight = Int(pointSize.height.rounded(.down))
        // 2x only while it stays in the 60 fps tier and within the decoder on
        // both axes; 1x always fits the decoder (checked above).
        let retinaFits = CGFloat(pointWidth * 2) * CGFloat(pointHeight * 2) <= maximumSustained60FPSPixelArea
            && CGFloat(pointWidth * 2) <= maximumDecodedPixelDimension
            && CGFloat(pointHeight * 2) <= maximumDecodedPixelDimension
        let scale = retinaFits ? 2 : 1
        let pixelWidth = pointWidth * scale
        let pixelHeight = pointHeight * scale
        guard pixelWidth % 16 == 0, pixelHeight % 8 == 0,
              CGFloat(pixelWidth) <= maximumDecodedPixelDimension,
              CGFloat(pixelHeight) <= maximumDecodedPixelDimension else { return nil }
        return RemoteDisplaySize(
            pixelWidth: UInt16(pixelWidth), pixelHeight: UInt16(pixelHeight),
            pointWidth: UInt16(pointWidth), pointHeight: UInt16(pointHeight))
    }

    /// A literal iPhone viewport is too small to be a usable macOS workspace,
    /// so first expand it to a 1024×600-point minimum while preserving the
    /// client aspect ratio. Backing density is discrete: Apple recognizes a
    /// virtual display as HiDPI only when every point is backed by exactly 2×2
    /// pixels.
    ///
    /// `pixelDensity` is how many pixels of the display that finally shows the
    /// view each view point covers, when that is not the client's own screen
    /// (the view mirrored to an external display). The remote then takes
    /// exactly those pixels, backed 2× when the density is at least √2 and 1×
    /// below, whichever keeps its points nearest the view's, and 1× too when
    /// only 1× points reach the minimum workspace. Without one the
    /// view's points are backed 2×, as on the client's screen.
    static func matching(viewSize: CGSize, pixelDensity: CGFloat? = nil) -> RemoteDisplaySize? {
        guard viewSize.width.isFinite,
              viewSize.height.isFinite,
              viewSize.width >= 1,
              viewSize.height >= 1 else { return nil }

        var uiScale = 2
        var basePointWidth = viewSize.width
        var basePointHeight = viewSize.height
        if let pixelDensity, pixelDensity.isFinite, pixelDensity > 0 {
            uiScale = pixelDensity >= CGFloat(2).squareRoot() ? 2 : 1
            // Where 2× points fall short of the minimum workspace but 1× ones
            // do not, 1× matches the display instead of being expanded past it.
            let pixelWidth = viewSize.width * pixelDensity
            let pixelHeight = viewSize.height * pixelDensity
            if uiScale == 2, pixelWidth / 2 < 1024 || pixelHeight / 2 < 600,
               pixelWidth >= 1024, pixelHeight >= 600 {
                uiScale = 1
            }
            let pointsPerViewPoint = pixelDensity / CGFloat(uiScale)
            basePointWidth *= pointsPerViewPoint
            basePointHeight *= pointsPerViewPoint
        }
        let workspaceScale = max(
            1,
            1024 / basePointWidth,
            600 / basePointHeight)
        var pointWidthValue = basePointWidth * workspaceScale
        var pointHeightValue = basePointHeight * workspaceScale

        // Each HEVC band is full desktop width. Fit both axes together so a
        // large or unusually shaped window cannot negotiate a coded dimension
        // that creates a valid VT session but then fails every submitted frame.
        let maximumDecodedPointDimension = maximumDecodedPixelDimension
            / CGFloat(uiScale)
        let decodeFit = min(
            1,
            maximumDecodedPointDimension / pointWidthValue,
            maximumDecodedPointDimension / pointHeightValue)
        pointWidthValue *= decodeFit
        pointHeightValue *= decodeFit

        // Stay inside the encoder's 60 fps area tier (see
        // maximumSustained60FPSPixelArea): shrink both axes uniformly so the
        // negotiated pixel area never crosses into the server's 30 fps mode.
        let maximumPointArea = maximumSustained60FPSPixelArea
            / CGFloat(uiScale * uiScale)
        let fpsFit = min(
            1,
            (maximumPointArea / (pointWidthValue * pointHeightValue))
                .squareRoot())
        pointWidthValue *= fpsFit
        pointHeightValue *= fpsFit

        // Apple's compound HEVC encoder requires each full-width band on a
        // 16-pixel codec boundary. Quantize in point space so Match Client can
        // accept arbitrary window shapes while preserving an exact 2× backing
        // ratio (8 points × 2 = 16 pixels) instead of silently falling to 1×.
        // A requested 1× display aligns its points to 16 instead.
        let pointAlignment = CGFloat(16 / uiScale)
        // When the fps cap engaged, alignment must not round back up across
        // the area threshold it just enforced.
        let alignmentRounding: FloatingPointRoundingRule =
            fpsFit < 1 ? .down : .toNearestOrAwayFromZero
        let roundedPointWidth = (pointWidthValue / pointAlignment)
            .rounded(alignmentRounding) * pointAlignment
        let roundedPointHeight = (pointHeightValue / pointAlignment)
            .rounded(alignmentRounding) * pointAlignment
        let maximumPointDimension = min(
            CGFloat(Int(UInt16.max) / uiScale),
            maximumDecodedPointDimension)
        guard roundedPointWidth <= maximumPointDimension,
              roundedPointHeight <= maximumPointDimension else { return nil }

        let pointWidth = max(1, Int(roundedPointWidth))
        let pointHeight = max(1, Int(roundedPointHeight))
        let pixelWidth = pointWidth * uiScale
        let pixelHeight = pointHeight * uiScale

        guard pixelWidth <= Int(UInt16.max),
              pixelHeight <= Int(UInt16.max),
              pointWidth <= Int(UInt16.max),
              pointHeight <= Int(UInt16.max) else { return nil }
        return RemoteDisplaySize(
            pixelWidth: UInt16(pixelWidth),
            pixelHeight: UInt16(pixelHeight),
            pointWidth: UInt16(pointWidth),
            pointHeight: UInt16(pointHeight))
    }
}
