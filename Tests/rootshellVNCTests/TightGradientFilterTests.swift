import Foundation
import RFBProtocol
import RFBRendering
import XCTest
import zlib

/// The Tight gradient filter as the RFB specification describes it: the
/// predicted value is left + up - up-left, limited to 0...MAX.
final class TightGradientFilterTests: XCTestCase {
    /// By hand, one gray picture of 2x2. The last pixel is predicted as
    /// 110 + 110 - 100 = 120, so its difference is 0. A prediction limited to
    /// the values left and above gives 110.
    func testTheWorkedExample() throws {
        let differences: [UInt8] = [100, 10, 10, 0]
        let shown = try decode(
            Data(differences.flatMap { [$0, $0, $0] }), width: 2, height: 2)
        XCTAssertEqual(shown.map { $0[0] }, [100, 110, 110, 120])
    }

    func testAnEncodedPictureComesBack() throws {
        let width = 40, height = 24
        let ramp = (0..<width * height).map { i -> [UInt8] in
            let x = i % width, y = i / width
            return [UInt8(x * 3 + y * 2), UInt8(200 - x * 2 - y), UInt8(y * 5)]
        }
        // Black and white squares: predictions below 0 and above 255.
        let squares = (0..<width * height).map { i -> [UInt8] in
            [UInt8](repeating: (i % width / 5 + i / width / 3) % 2 == 0 ? 0 : 255, count: 3)
        }
        for picture in [ramp, squares] {
            let shown = try decode(
                Self.differences(of: picture, width: width), width: width, height: height)
            XCTAssertEqual(shown, picture)
        }
    }

    /// The pseudo-code of the specification.
    private static func differences(of picture: [[UInt8]], width: Int) -> Data {
        var data = Data()
        for i in picture.indices {
            for component in 0..<3 {
                func value(_ dx: Int, _ dy: Int) -> Int {
                    i % width < dx || i / width < dy ? 0 : Int(picture[i - dx - dy * width][component])
                }
                let predicted = min(max(value(1, 0) + value(0, 1) - value(1, 1), 0), 255)
                data.append(UInt8(truncatingIfNeeded: Int(picture[i][component]) - predicted))
            }
        }
        return data
    }

    /// Send one gradient rectangle and return the R, G, B of each pixel.
    private func decode(_ differences: Data, width: Int, height: Int) throws -> [[UInt8]] {
        var size = compressBound(uLong(differences.count))
        var compressed = [UInt8](repeating: 0, count: Int(size))
        XCTAssertEqual(
            compress(&compressed, &size, [UInt8](differences), uLong(differences.count)), Z_OK)
        XCTAssertLessThan(size, 1 << 14)
        // Basic compression with a filter, filter 2, a length of two bytes.
        var payload = Data([0x40, 2, UInt8(size & 0x7F) | 0x80, UInt8(size >> 7)])
        payload += compressed.prefix(Int(size))

        let framebuffer = Framebuffer(width: width, height: height, pixelFormat: .bgra8888)
        let renderer = FramebufferRenderer(framebuffer: framebuffer, pixelFormat: .bgra8888)
        try renderer.applyRect(
            rect: FramebufferRect(
                x: 0, y: 0, width: UInt16(width), height: UInt16(height), encoding: .tight),
            data: payload)
        let bytes = try XCTUnwrap(renderer.snapshot()?.dataProvider?.data as Data?)
        return (0..<width * height).map {
            let pixel = bytes.startIndex + $0 * 4
            return [bytes[pixel + 2], bytes[pixel + 1], bytes[pixel]]
        }
    }
}
