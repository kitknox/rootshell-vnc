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

    func testSizesTooWideForTwoPixelsPerPointFallToOne() {
        // 6400x1200 fits the 60 fps area but not the 5120-pixel decoder width.
        XCTAssertEqual(
            RemoteDisplaySize.fixed(pointSize: CGSize(width: 3200, height: 600)),
            RemoteDisplaySize(pixelWidth: 3200, pixelHeight: 600, pointWidth: 3200, pointHeight: 600))
        XCTAssertEqual(
            RemoteDisplaySize.fixed(pointSize: CGSize(width: 640, height: 2800))?.pixelHeight, 2800,
            "1280x5600 fits the area but not the decoder height")
    }

    func testARefusedSizeKeepsTheMirroredDisplayDensity() {
        var configuration = VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .matchClient)
        configuration.fixedVirtualDisplayPointSize = CGSize(width: 1366, height: 768)
        let session = VNCSession(configuration: configuration)
        session.matchClientPixelDensity = 1
        let view = CGSize(width: 1280, height: 800)
        let size = session.matchingClientDisplaySize(viewSize: view, displayScale: 2)
        XCTAssertEqual(size, RemoteDisplaySize.matching(viewSize: view, pixelDensity: 1))
        XCTAssertEqual(size?.pixelWidth, 1280, "a 1x mirror, not twice the view")
    }

    func testAFixedSizeWinsOverTheMirroredDisplayDensity() {
        var configuration = VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .matchClient)
        configuration.fixedVirtualDisplayPointSize = CGSize(width: 1440, height: 900)
        let session = VNCSession(configuration: configuration)
        session.matchClientPixelDensity = 1
        let size = session.matchingClientDisplaySize(
            viewSize: CGSize(width: 1280, height: 800), displayScale: 2)
        XCTAssertEqual(size?.pixelWidth, 2880)
    }

    func testConnectingBeforeAViewportStagesTheFixedSize() {
        var configuration = VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .matchClient)
        configuration.fixedVirtualDisplayPointSize = CGSize(width: 1920, height: 1080)
        let session = VNCSession(configuration: configuration)
        XCTAssertNil(session.preparedClientDisplaySize, "no viewport yet")
        XCTAssertEqual(
            session.stageClientDisplaySizeForConnect(),
            RemoteDisplaySize(pixelWidth: 3840, pixelHeight: 2160, pointWidth: 1920, pointHeight: 1080))
    }

    func testConnectingWithoutAFixedSizeOrViewportRequestsNothing() {
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .matchClient))
        XCTAssertNil(session.stageClientDisplaySizeForConnect())
    }

    func testChangingTheFixedSizeRestagesWithoutAViewport() {
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .matchClient))
        session.configuration.fixedVirtualDisplayPointSize = CGSize(width: 1440, height: 900)
        XCTAssertEqual(session.preparedClientDisplaySize?.pointWidth, 1440)
        session.configuration.fixedVirtualDisplayPointSize = nil
        XCTAssertNil(session.preparedClientDisplaySize)
    }

    func testChangingTheFixedSizeRestagesFromTheLastViewport() {
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .matchClient))
        session.updateRemoteDisplaySize(viewSize: CGSize(width: 1280, height: 800), displayScale: 2)
        XCTAssertEqual(session.preparedClientDisplaySize?.pointWidth, 1280)
        session.configuration.fixedVirtualDisplayPointSize = CGSize(width: 1920, height: 1080)
        XCTAssertEqual(session.preparedClientDisplaySize?.pointWidth, 1920)
        session.configuration.fixedVirtualDisplayPointSize = nil
        XCTAssertEqual(session.preparedClientDisplaySize?.pointWidth, 1280, "the window decides again")
    }

    func testReassigningTheSameConfigurationKeepsTheStagedSize() {
        // Hosts (rootshell, OpenScreens) assign the whole configuration before connecting.
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .matchClient))
        session.updateRemoteDisplaySize(viewSize: CGSize(width: 1280, height: 800), displayScale: 2)
        session.matchClientPixelDensity = 1
        let staged = session.preparedClientDisplaySize
        session.configuration = session.configuration
        XCTAssertEqual(session.preparedClientDisplaySize, staged)
    }

    func testAChangeWhileSuspendedStaysPendingUntilConnected() {
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: .matchClient))
        session.suspendsRemoteDisplaySizeUpdates = true
        session.configuration.fixedVirtualDisplayPointSize = CGSize(width: 1440, height: 900)
        XCTAssertEqual(session.preparedClientDisplaySize?.pointWidth, 1440)
        XCTAssertTrue(session.clientDisplaySizeRequestPending)
        // Resuming without a connection cannot send it yet.
        session.suspendsRemoteDisplaySizeUpdates = false
        XCTAssertTrue(session.clientDisplaySizeRequestPending)
        // The connect-time request carries it.
        XCTAssertEqual(session.stageClientDisplaySizeForConnect()?.pointWidth, 1440)
        XCTAssertFalse(session.clientDisplaySizeRequestPending)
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
