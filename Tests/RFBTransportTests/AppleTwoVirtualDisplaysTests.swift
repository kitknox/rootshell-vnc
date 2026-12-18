import XCTest
import RFBProtocol
@testable import RFBTransport

/// The two-display request matches Apple's viewer.
final class AppleTwoVirtualDisplaysTests: XCTestCase {
    private func bytes() -> Data {
        let displays = AppleTwoVirtualDisplays.displays(
            pixelWidth: 3840, pixelHeight: 2160, pointWidth: 1920, pointHeight: 1080)
        return ClientMessage.appleDisplayConfiguration(
            AppleDisplayConfiguration(displays: displays)).serialize()
    }

    private func uint16(_ data: Data, _ offset: Int) -> UInt16 {
        UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    private func uint32(_ data: Data, _ offset: Int) -> UInt32 {
        (0..<4).reduce(UInt32(0)) { $0 << 8 | UInt32(data[offset + $1]) }
    }

    func testTwoRecordsLikeApple() {
        let data = bytes()
        XCTAssertEqual(data[0], 29)
        XCTAssertEqual(data[7], 2, "display count")
        // 12 bytes of header, then per display 156 bytes and one mode of 28 bytes.
        XCTAssertEqual(data.count, 12 + 2 * (156 + 28))
        for index in 0..<2 {
            let record = 12 + index * 184
            XCTAssertEqual(uint32(data, record + 122), 0, "display flags: no dynamic resolution")
            XCTAssertEqual(uint32(data, record + 138), 3840, "maximum width")
            XCTAssertEqual(uint32(data, record + 142), 2160, "maximum height")
            XCTAssertEqual(uint16(data, record + 146), 0, "nativeDisplayModeIndex")
            XCTAssertEqual(uint16(data, record + 148), 0, "preferredDisplayModeIndex")
            XCTAssertEqual(uint32(data, record + 150), 7, "rotations")
            XCTAssertEqual(uint16(data, record + 154), 1, "mode count")
            XCTAssertEqual(uint32(data, record + 156), 3840, "mode pixel width")
            XCTAssertEqual(uint32(data, record + 160), 2160, "mode pixel height")
            XCTAssertEqual(uint32(data, record + 164), 1920, "mode point width")
            XCTAssertEqual(uint32(data, record + 168), 1080, "mode point height")
            XCTAssertEqual(uint32(data, record + 180), 0, "mode flags: SDR")
        }
    }

    func testMillimetersMatchApple() {
        let display = AppleTwoVirtualDisplays.displays(
            pixelWidth: 3840, pixelHeight: 2160, pointWidth: 1920, pointHeight: 1080)[0]
        XCTAssertEqual(display.widthInMillimeters, 369.4545, accuracy: 0.01)
        XCTAssertEqual(display.heightInMillimeters, 207.8182, accuracy: 0.01)
    }

    func testLargerWindowRaisesTheMaximum() {
        let display = AppleTwoVirtualDisplays.displays(
            pixelWidth: 5120, pixelHeight: 2880, pointWidth: 2560, pointHeight: 1440)[1]
        XCTAssertEqual(display.maximumPixelWidth, 5120)
        XCTAssertEqual(display.maximumPixelHeight, 2880)
    }
}
