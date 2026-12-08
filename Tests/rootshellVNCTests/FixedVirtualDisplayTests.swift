import CoreGraphics
import XCTest
@testable import rootshellVNC

/// A virtual display that keeps the size the user chose.
@MainActor
final class FixedVirtualDisplayTests: XCTestCase {
    func testSizesGetTwoPixelsPerPointWhileTheyFitSixtyFrames() {
        XCTAssertEqual(
            RemoteDisplaySize.fixed(pointSize: CGSize(width: 1920, height: 1080)),
            RemoteDisplaySize(pixelWidth: 3840, pixelHeight: 2160, pointWidth: 1920, pointHeight: 1080))
        XCTAssertEqual(
            RemoteDisplaySize.fixed(pointSize: CGSize(width: 2560, height: 1440)),
            RemoteDisplaySize(pixelWidth: 2560, pixelHeight: 1440, pointWidth: 2560, pointHeight: 1440),
            "5120x2880 would fall to 30 frames")
        XCTAssertNil(RemoteDisplaySize.fixed(pointSize: CGSize(width: 100, height: 100)))
    }

    func testTheWindowDoesNotChangeAFixedSize() {
        var configuration = VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .matchClient)
        configuration.fixedVirtualDisplayPointSize = CGSize(width: 1440, height: 900)
        let session = VNCSession(configuration: configuration)
        for view in [CGSize(width: 800, height: 600), CGSize(width: 2000, height: 1200)] {
            let size = session.matchingClientDisplaySize(viewSize: view, displayScale: 2)
            XCTAssertEqual(size?.pointWidth, 1440)
            XCTAssertEqual(size?.pixelHeight, 1800)
        }
    }

    func testWithoutAFixedSizeTheWindowDecides() {
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .matchClient))
        let size = session.matchingClientDisplaySize(
            viewSize: CGSize(width: 1280, height: 800), displayScale: 2)
        XCTAssertEqual(size?.pointWidth, 1280)
    }

    func testCommonSizesAreAccepted() {
        for (width, height) in [(1280, 720), (1440, 900), (1920, 1080), (2560, 1440)] {
            let size = RemoteDisplaySize.fixed(pointSize: CGSize(width: width, height: height))
            XCTAssertEqual(size?.pointWidth, UInt16(width), "\(width)x\(height)")
            XCTAssertEqual(size?.pointHeight, UInt16(height), "\(width)x\(height)")
        }
    }

    func testSizesTheCodecCannotCarryAreRefused() {
        for size in [
            CGSize(width: 1366, height: 768),   // 2732 pixels: not whole 16-pixel columns
            CGSize(width: 6000, height: 3000),  // wider than the decoder takes
            CGSize(width: CGFloat.infinity, height: 1080),
            CGSize(width: CGFloat.nan, height: 1080),
            CGSize(width: 1e20, height: 1e20),
            CGSize(width: -1920, height: 1080),
        ] {
            XCTAssertNil(RemoteDisplaySize.fixed(pointSize: size), "\(size)")
        }
    }

    func testARefusedSizeLeavesItToTheWindow() {
        var configuration = VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .matchClient)
        configuration.fixedVirtualDisplayPointSize = CGSize(width: CGFloat.infinity, height: 900)
        let session = VNCSession(configuration: configuration)
        let size = session.matchingClientDisplaySize(
            viewSize: CGSize(width: 1280, height: 800), displayScale: 2)
        XCTAssertEqual(size?.pointWidth, 1280)
    }

    func testOtherSizingModesIgnoreTheFixedSize() {
        var configuration = VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .matchClient)
        configuration.fixedVirtualDisplayPointSize = CGSize(width: 1920, height: 1080)
        configuration.displaySizingMode = .remoteDisplay
        let session = VNCSession(configuration: configuration)
        XCTAssertNil(session.matchingClientDisplaySize(
            viewSize: CGSize(width: 1280, height: 800), displayScale: 2))
    }
}
