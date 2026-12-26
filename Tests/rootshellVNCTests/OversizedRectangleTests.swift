import CoreGraphics
import Foundation
import ImageIO
import RFBProtocol
import RFBRendering
import UniformTypeIdentifiers
import XCTest

/// A decoder makes room for the whole rectangle before it cuts it to the
/// desktop, so the size in the header alone decides how much memory it takes.
final class OversizedRectangleTests: XCTestCase {
    private func apply(
        _ payload: Data, _ encoding: Encoding, width: UInt16, height: UInt16
    ) throws -> [UInt8] {
        let framebuffer = Framebuffer(width: 8, height: 8, pixelFormat: .bgra8888)
        let renderer = FramebufferRenderer(framebuffer: framebuffer, pixelFormat: .bgra8888)
        try renderer.applyRect(
            rect: FramebufferRect(x: 0, y: 0, width: width, height: height, encoding: encoding),
            data: payload)
        return [UInt8](try XCTUnwrap(renderer.snapshot()?.dataProvider?.data as Data?))
    }

    /// Tight JPEG of one white 8x8 picture.
    private func jpegPayload() throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let jpeg = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            jpeg, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertLessThan(jpeg.length, 1 << 14)
        return Data([0x90, UInt8(jpeg.length & 0x7F) | 0x80, UInt8(jpeg.length >> 7)]) + (jpeg as Data)
    }

    func testAJPEGOfNormalSizeIsDrawn() throws {
        let pixels = try apply(try jpegPayload(), .tight, width: 8, height: 8)
        XCTAssertGreaterThan(pixels[0], 250)
    }

    /// Just over the limit, so that a decoder without one still ends the test.
    func testATooBigJPEGIsRefused() throws {
        let payload = try jpegPayload()
        XCTAssertThrowsError(try apply(payload, .tight, width: 16_385, height: 16_384)) {
            guard case VNCProtocolError.protocolViolation = $0 else { return XCTFail("\($0)") }
        }
    }

    func testTooBigCompressedRectanglesAreRefusedBeforeTheyAreInflated() {
        let anything = Data([0, 0, 0, 1, 0])
        for (encoding, payload) in [
            (Encoding.zlib, anything), (.zrle, anything), (.tight, Data([0x00, 1, 0])),
        ] {
            XCTAssertThrowsError(
                try apply(payload, encoding, width: .max, height: .max), "\(encoding)"
            ) {
                guard case VNCProtocolError.protocolViolation(let text) = $0,
                      text.contains("too big") else { return XCTFail("\(encoding): \($0)") }
            }
        }
    }

    func testRejectedTightJPEGStillResetsStreamZero() throws {
        let framebuffer = Framebuffer(width: 4, height: 1, pixelFormat: .bgra8888)
        let renderer = FramebufferRenderer(framebuffer: framebuffer, pixelFormat: .bgra8888)
        let row = FramebufferRect(x: 0, y: 0, width: 4, height: 1, encoding: .tight)
        let oversized = FramebufferRect(
            x: 0, y: 0, width: 16_385, height: 16_384, encoding: .tight)
        // Four black and four white RGB pixels, each beginning a new zlib
        // stream with Z_SYNC_FLUSH. Only the intervening JPEG requests a reset.
        let black = Data([0, 12, 120, 156, 98, 96, 64, 0, 0, 0, 0, 0, 255, 255])
        let white = Data([0, 12, 120, 156, 250, 255, 31, 1, 0, 0, 0, 0, 255, 255])
        var jpeg = try jpegPayload()
        jpeg[0] = 0x91
        let result = renderer.applyBatch([(row, black), (oversized, jpeg), (row, white)])
        XCTAssertEqual(result.issues.count, 1, "\(result.issues)")
        let pixels = try XCTUnwrap(result.image?.dataProvider?.data as Data?)
        XCTAssertEqual(Array(pixels.prefix(3)), [255, 255, 255])
    }

    func testRejectedSyntheticResizeDoesNotPublishGeometryOrDirtyTheFrame() {
        let framebuffer = Framebuffer(width: 8, height: 8, pixelFormat: .bgra8888)
        let renderer = FramebufferRenderer(framebuffer: framebuffer, pixelFormat: .bgra8888)
        let rejected = FramebufferRect(
            x: 0, y: 0, width: 16_385, height: 16_384, encoding: .desktopSize)
        let result = renderer.applyBatch([(rejected, Data())], snapshot: false)
        XCTAssertNil(result.resizedWidth)
        XCTAssertNil(result.resizedHeight)
        XCTAssertTrue(result.dirtyRects.isEmpty)
        XCTAssertEqual(result.issues.count, 1)
        XCTAssertEqual(framebuffer.width, 8)
        XCTAssertEqual(framebuffer.height, 8)

        let accepted = FramebufferRect(
            x: 0, y: 0, width: 16, height: 12, encoding: .desktopSize)
        let mixed = renderer.applyBatch([(accepted, Data()), (rejected, Data())], snapshot: false)
        XCTAssertEqual(mixed.resizedWidth, 16)
        XCTAssertEqual(mixed.resizedHeight, 12)
        XCTAssertEqual(framebuffer.width, 16)
        XCTAssertEqual(framebuffer.height, 12)
    }

    /// One color for a rectangle takes no memory. It is still cut to the desktop.
    func testATooBigFillIsStillDrawn() throws {
        let pixels = try apply(Data([0x80, 10, 20, 30]), .tight, width: .max, height: .max)
        XCTAssertEqual(Array(pixels.suffix(4).prefix(3)), [30, 20, 10])
    }
}
