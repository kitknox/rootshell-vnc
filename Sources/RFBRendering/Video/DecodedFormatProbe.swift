import Foundation
import CoreVideo

/// Reports the pixel format and colour tags of decoded video frames, once per
/// change. Used to find out what the server sends (8-bit or 10-bit, SDR or an
/// HDR transfer curve) before any HDR presentation work is done.
public final class DecodedFormatProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var last: String?

    public init() {}

    /// Returns the format text when it differs from the last frame, else nil.
    public func observe(_ pixelBuffer: CVPixelBuffer) -> String? {
        let text = Self.describe(pixelBuffer)
        lock.lock()
        defer { lock.unlock() }
        guard text != last else { return nil }
        last = text
        return text
    }

    public func reset() {
        lock.lock()
        last = nil
        lock.unlock()
    }

    /// Example: "x444 10-bit 3840x2160 primaries=ITU_R_2020 transfer=SMPTE_ST_2084_PQ matrix=ITU_R_2020".
    public static func describe(_ pixelBuffer: CVPixelBuffer) -> String {
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let primaries = attachment(pixelBuffer, kCVImageBufferColorPrimariesKey)
        let transfer = attachment(pixelBuffer, kCVImageBufferTransferFunctionKey)
        let matrix = attachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey)
        return "\(fourCC(format)) \(bitDepth(format))-bit \(width)x\(height)"
            + " primaries=\(primaries) transfer=\(transfer) matrix=\(matrix)"
    }

    public static func fourCC(_ format: OSType) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((format >> UInt32($0)) & 0xFF) }
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }) {
            return String(decoding: bytes, as: UTF8.self)
        }
        return String(format: "0x%08X", format)
    }

    /// 10 for the 10-bit YCbCr and 64-bit half-float formats VideoToolbox
    /// can return for Main 10 streams; 8 otherwise.
    public static func bitDepth(_ format: OSType) -> Int {
        switch format {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_422YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_ARGB2101010LEPacked,
             kCVPixelFormatType_64RGBAHalf:
            return 10
        default:
            // Lossless-compressed Apple surfaces ("&xv0", "&8f4", ...) carry
            // the depth in the fourCC digits; "x" or a 10 in the name means 10-bit.
            let code = fourCC(format)
            return code.contains("x") || code.contains("10") ? 10 : 8
        }
    }

    private static func attachment(_ pixelBuffer: CVPixelBuffer, _ key: CFString) -> String {
        guard let value = CVBufferCopyAttachment(pixelBuffer, key, nil),
              CFGetTypeID(value) == CFStringGetTypeID(),
              let text = value as? String else {
            return "none"
        }
        return text
    }
}
