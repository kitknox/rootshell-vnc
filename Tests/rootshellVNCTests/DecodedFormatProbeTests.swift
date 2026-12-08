import XCTest
import CoreVideo
@testable import RFBRendering

final class DecodedFormatProbeTests: XCTestCase {
    private func makeBuffer(_ format: OSType, width: Int = 64, height: Int = 32) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, nil, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        return try XCTUnwrap(buffer)
    }

    func testDescribesEightBitSDRFrame() throws {
        let buffer = try makeBuffer(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        let text = DecodedFormatProbe.describe(buffer)
        XCTAssertTrue(text.hasPrefix("420v 8-bit 64x32"), text)
        XCTAssertTrue(text.contains("transfer=ITU_R_709_2"), text)
        XCTAssertTrue(text.contains("primaries=none"), text)
    }

    func testDescribesTenBitPQFrame() throws {
        let buffer = try makeBuffer(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                              kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        let text = DecodedFormatProbe.describe(buffer)
        XCTAssertTrue(text.hasPrefix("x420 10-bit"), text)
        XCTAssertTrue(text.contains("SMPTE_ST_2084_PQ"), text)
    }

    func testObserveReportsOnlyChanges() throws {
        let probe = DecodedFormatProbe()
        let sdr = try makeBuffer(kCVPixelFormatType_32BGRA)
        XCTAssertNotNil(probe.observe(sdr))
        XCTAssertNil(probe.observe(sdr))
        XCTAssertNotNil(probe.observe(try makeBuffer(kCVPixelFormatType_32BGRA, width: 128)))
        probe.reset()
        XCTAssertNotNil(probe.observe(sdr))
    }

    func testFourCCFallsBackToHexForNonPrintableCodes() {
        XCTAssertEqual(DecodedFormatProbe.fourCC(kCVPixelFormatType_32BGRA), "BGRA")
        XCTAssertEqual(DecodedFormatProbe.fourCC(0x0000_0020), "0x00000020")
        XCTAssertEqual(DecodedFormatProbe.bitDepth(kCVPixelFormatType_444YpCbCr8BiPlanarFullRange), 8)
    }
}
