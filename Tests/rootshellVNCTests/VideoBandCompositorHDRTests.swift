import CoreVideo
import XCTest
@testable import rootshellVNC

/// HDR bands that cannot pass through untouched (several tiles, or a padded
/// picture) must still reach the display layer as HDR.
final class VideoBandCompositorHDRTests: XCTestCase {
    private static let tenBitFullRange = kCVPixelFormatType_444YpCbCr10BiPlanarFullRange

    /// A 10-bit 4:4:4 band of one color, tagged as the Mac tags an HDR
    /// virtual display (Display P3 primaries, PQ, Rec. 709 matrix).
    private func makeBand(
        width: Int,
        height: Int,
        luma: UInt16,
        cb: UInt16,
        cr: UInt16,
        transfer: CFString = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
    ) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, Self.tenBitFullRange,
            attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let band = buffer else {
            throw XCTSkip("10-bit YCbCr pixel buffers unavailable (status=\(status))")
        }
        CVBufferSetAttachment(
            band, kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_P3_D65, .shouldPropagate)
        CVBufferSetAttachment(band, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
        CVBufferSetAttachment(
            band, kCVImageBufferYCbCrMatrixKey,
            kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)

        CVPixelBufferLockBaseAddress(band, [])
        defer { CVPixelBufferUnlockBaseAddress(band, []) }
        let lumaBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(band, 0))
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(band, 0)
        let chromaBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(band, 1))
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(band, 1)
        for row in 0..<height {
            // Ten bits sit in the high bits of each 16-bit sample.
            let lumaRow = (lumaBase + row * lumaStride).assumingMemoryBound(to: UInt16.self)
            let chromaRow = (chromaBase + row * chromaStride).assumingMemoryBound(to: UInt16.self)
            for column in 0..<width {
                lumaRow[column] = luma << 6
                chromaRow[column * 2] = cb << 6
                chromaRow[column * 2 + 1] = cr << 6
            }
        }
        return band
    }

    private func sample(
        _ frame: CVPixelBuffer, x: Int, y: Int
    ) throws -> (luma: Int, cb: Int, cr: Int) {
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let lumaBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, 0))
        let chromaBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame, 1))
        let lumaRow = (lumaBase + y * CVPixelBufferGetBytesPerRowOfPlane(frame, 0))
            .assumingMemoryBound(to: UInt16.self)
        let chromaRow = (chromaBase + y * CVPixelBufferGetBytesPerRowOfPlane(frame, 1))
            .assumingMemoryBound(to: UInt16.self)
        return (Int(lumaRow[x] >> 6), Int(chromaRow[x * 2] >> 6), Int(chromaRow[x * 2 + 1] >> 6))
    }

    private func tag(_ frame: CVPixelBuffer, _ key: CFString) -> String? {
        CVBufferCopyAttachment(frame, key, nil) as? String
    }

    private func assertHDRFrame(
        _ frame: CVPixelBuffer, transfer: CFString, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(
            CVPixelBufferGetPixelFormatType(frame), Self.tenBitFullRange,
            "An 8-bit frame cannot hold HDR", file: file, line: line)
        XCTAssertEqual(
            tag(frame, kCVImageBufferTransferFunctionKey), transfer as String, file: file, line: line)
        XCTAssertEqual(
            tag(frame, kCVImageBufferColorPrimariesKey),
            kCVImageBufferColorPrimaries_P3_D65 as String, file: file, line: line)
        XCTAssertEqual(
            tag(frame, kCVImageBufferYCbCrMatrixKey),
            kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String, file: file, line: line)
    }

    /// Luma 940 in PQ is far above standard-range white; an sRGB frame has no
    /// value for it.
    func testStitchedHDRBandsKeepTheirSamplesAndTags() throws {
        let compositor = VideoBandCompositor()
        let bands: [UInt32: CVPixelBuffer] = [
            1: try makeBand(width: 32, height: 16, luma: 940, cb: 512, cr: 512),
            2: try makeBand(width: 32, height: 16, luma: 300, cb: 450, cr: 600),
        ]
        let frame = try XCTUnwrap(compositor.compose(bands: bands, width: 32, height: 32))

        assertHDRFrame(frame, transfer: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
        XCTAssertEqual(CVPixelBufferGetWidth(frame), 32)
        XCTAssertEqual(CVPixelBufferGetHeight(frame), 32)
        let top = try sample(frame, x: 8, y: 4)
        XCTAssertEqual(top.luma, 940, accuracy: 1)
        XCTAssertEqual(top.cb, 512, accuracy: 1)
        XCTAssertEqual(top.cr, 512, accuracy: 1)
        let bottom = try sample(frame, x: 8, y: 20)
        XCTAssertEqual(bottom.luma, 300, accuracy: 1)
        XCTAssertEqual(bottom.cb, 450, accuracy: 1)
        XCTAssertEqual(bottom.cr, 600, accuracy: 1)
    }

    func testPaddedHDRPictureIsCroppedAsHDR() throws {
        let compositor = VideoBandCompositor()
        let padded = try makeBand(width: 48, height: 40, luma: 880, cb: 500, cr: 530)
        let frame = try XCTUnwrap(compositor.compose(
            bands: [1: padded], width: 32, height: 32, centersSinglePicture: true))

        XCTAssertFalse(frame === padded)
        assertHDRFrame(frame, transfer: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
        XCTAssertEqual(CVPixelBufferGetWidth(frame), 32)
        XCTAssertEqual(CVPixelBufferGetHeight(frame), 32)
        for (x, y) in [(0, 0), (31, 31), (16, 16)] {
            let value = try sample(frame, x: x, y: y)
            XCTAssertEqual(value.luma, 880, accuracy: 1, "(\(x),\(y))")
            XCTAssertEqual(value.cb, 500, accuracy: 1, "(\(x),\(y))")
            XCTAssertEqual(value.cr, 530, accuracy: 1, "(\(x),\(y))")
        }
    }

    func testStitchedHLGBandsStayHLG() throws {
        let compositor = VideoBandCompositor()
        let hlg = kCVImageBufferTransferFunction_ITU_R_2100_HLG
        let bands: [UInt32: CVPixelBuffer] = [
            1: try makeBand(width: 32, height: 16, luma: 800, cb: 512, cr: 512, transfer: hlg),
            2: try makeBand(width: 32, height: 16, luma: 200, cb: 512, cr: 512, transfer: hlg),
        ]
        let frame = try XCTUnwrap(compositor.compose(bands: bands, width: 32, height: 32))

        assertHDRFrame(frame, transfer: hlg)
        XCTAssertEqual(try sample(frame, x: 8, y: 4).luma, 800, accuracy: 1)
        XCTAssertEqual(try sample(frame, x: 8, y: 20).luma, 200, accuracy: 1)
    }

    /// The pool follows the content: standard-range bands after HDR ones get
    /// the 8-bit frame again.
    func testStandardRangeBandsAfterHDRGetAnEightBitFrame() throws {
        let compositor = VideoBandCompositor()
        let hdr: [UInt32: CVPixelBuffer] = [
            1: try makeBand(width: 32, height: 16, luma: 940, cb: 512, cr: 512),
            2: try makeBand(width: 32, height: 16, luma: 300, cb: 512, cr: 512),
        ]
        let sRGB = kCVImageBufferTransferFunction_sRGB
        let sdr: [UInt32: CVPixelBuffer] = [
            1: try makeBand(width: 32, height: 16, luma: 600, cb: 512, cr: 512, transfer: sRGB),
            2: try makeBand(width: 32, height: 16, luma: 300, cb: 512, cr: 512, transfer: sRGB),
        ]
        let first = try XCTUnwrap(compositor.compose(bands: hdr, width: 32, height: 32))
        let second = try XCTUnwrap(compositor.compose(bands: sdr, width: 32, height: 32))

        XCTAssertEqual(CVPixelBufferGetPixelFormatType(first), Self.tenBitFullRange)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(second), kCVPixelFormatType_32BGRA)
        XCTAssertEqual(tag(second, kCVImageBufferTransferFunctionKey), sRGB as String)
    }
}
