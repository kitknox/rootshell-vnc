import Foundation
@testable import RFBProtocol
import XCTest

final class FramebufferSizeLimitTests: XCTestCase {
    private func rect(_ width: UInt16, _ height: UInt16, y: UInt16 = 0, encoding: Int32) throws -> FramebufferRect {
        var data = Data()
        for value in [0, y, width, height] { data += [UInt8(value >> 8), UInt8(value & 0xFF)] }
        withUnsafeBytes(of: encoding.bigEndian) { data += $0 }
        var reader = MessageReader(data: data)
        return try FramebufferRect(reader: &reader)
    }

    func testInclusiveLimitAndInvalidDimensions() throws {
        XCTAssertNoThrow(try rect(16_384, 16_384, encoding: Encoding.desktopSize.rawValue))
        XCTAssertThrowsError(try rect(16_385, 16_384, encoding: Encoding.desktopSize.rawValue))
        XCTAssertFalse(FramebufferSizeLimit.allows(width: .max, height: 2))
        XCTAssertFalse(FramebufferSizeLimit.allows(width: -1, height: 1))
    }

    func testRealDesktopsFit() throws {
        XCTAssertEqual(try rect(4 * 6016, 3384, encoding: -223).width, 24064)
        XCTAssertEqual(try rect(4 * 6016, 2 * 3384, encoding: -223).height, 6768)
        XCTAssertEqual(try rect(7680, 4320, encoding: -308).height, 4320)
    }

    func testATooBigDesktopIsAnError() {
        XCTAssertThrowsError(try rect(.max, .max, encoding: -223))
        XCTAssertThrowsError(try rect(.max, .max, encoding: -308))
    }

    /// y is a status there: a refused layout request is not a size.
    func testARefusedLayoutIsNotChecked() {
        XCTAssertNoThrow(try rect(.max, .max, y: 3, encoding: -308))
    }

    func testServerInit() {
        var data = Data([0xFF, 0xFF, 0xFF, 0xFF])
        data += [32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0]
        data += [0, 0, 0, 0]
        var reader = MessageReader(data: data)
        XCTAssertThrowsError(try ServerInit(reader: &reader)) { error in
            guard case VNCProtocolError.protocolViolation = error else { return XCTFail("\(error)") }
        }
        data.replaceSubrange(0..<4, with: [0x0F, 0x00, 0x08, 0x70])
        reader = MessageReader(data: data)
        XCTAssertEqual(try ServerInit(reader: &reader).framebufferWidth, 3840)
    }
}
