import Foundation
import RFBProtocol
@testable import RFBRendering
import XCTest

/// The pointer loops give the same pixels as the plain ones below.
final class TightPixelsTests: XCTestCase {
    private func bytes(_ count: Int, seed: UInt64 = 7) -> Data {
        var state = seed
        return Data((0..<count).map { _ in
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return UInt8(truncatingIfNeeded: state >> 33)
        })
    }

    func testRGB() {
        // A slice, so the first index is not 0.
        let source = bytes(4 + 3 * 1001).dropFirst(4)
        var expected = Data()
        let plain = [UInt8](source)
        for i in 0..<1001 { expected += [plain[i * 3 + 2], plain[i * 3 + 1], plain[i * 3], 0xFF] }
        XCTAssertEqual(TightPixels.expandRGB(source, pixelCount: 1001), expected)
        XCTAssertEqual(TightPixels.expandRGB(Data(), pixelCount: 0), Data())
    }

    func testPalette() {
        for size in [2, 4] {
            for colors in [1, 2, 3, 16, 256] {
                for (width, height) in [(1, 1), (7, 3), (8, 2), (17, 5)] {
                    let palette = (0..<colors).map { bytes(size, seed: UInt64($0 + 1)) }
                    let rowBytes = colors == 2 ? (width + 7) / 8 : width
                    let indices = bytes(rowBytes * height)
                    var expected = Data()
                    for y in 0..<height {
                        for x in 0..<width {
                            let index = colors == 2
                                ? Int(indices[y * rowBytes + x / 8] >> (7 - UInt8(x % 8))) & 1
                                : min(Int(indices[y * width + x]), colors - 1)
                            expected += palette[index]
                        }
                    }
                    XCTAssertEqual(
                        TightPixels.expandPalette(
                            indices, palette: palette, width: width, height: height, bytesPerPixel: size),
                        expected, "\(colors) colors, \(width)x\(height), \(size) bytes")
                }
            }
        }
    }

    /// Encode a picture as a server does, and decode it. A sharp edge gives
    /// estimates outside the range of the pixels left and above.
    func testGradientGivesTheEncodedPictureBack() {
        let width = 33, height = 17
        let noise = [UInt8](bytes(width * height * 3))
        let smooth = (0..<width * height * 3).map { UInt8(truncatingIfNeeded: ($0 / 3 % width) * 5 + ($0 / 3 / width) * 9) }
        for picture in [noise, smooth] {
            func value(_ x: Int, _ y: Int, _ c: Int) -> Int {
                x < 0 || y < 0 ? 0 : Int(picture[(y * width + x) * 3 + c])
            }
            var residuals = Data(), expected = Data()
            for y in 0..<height {
                for x in 0..<width {
                    for c in 0..<3 {
                        let estimate = value(x - 1, y, c) + value(x, y - 1, c) - value(x - 1, y - 1, c)
                        residuals.append(UInt8(truncatingIfNeeded: value(x, y, c) - min(max(estimate, 0), 255)))
                    }
                    expected += [UInt8(value(x, y, 2)), UInt8(value(x, y, 1)), UInt8(value(x, y, 0)), 0xFF]
                }
            }
            XCTAssertEqual(TightPixels.decodeGradient(residuals, width: width, height: height), expected)
        }
    }
}
