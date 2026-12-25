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

    /// One color for a rectangle takes no memory. It is still cut to the desktop.
    func testATooBigFillIsStillDrawn() throws {
        let pixels = try apply(Data([0x80, 10, 20, 30]), .tight, width: .max, height: .max)
        XCTAssertEqual(Array(pixels.suffix(4).prefix(3)), [30, 20, 10])
    }
}
