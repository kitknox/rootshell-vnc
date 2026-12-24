import CoreGraphics
import RFBProtocol
import RFBRendering
import XCTest
@testable import rootshellVNC

/// Where pointer positions start on a Mac with two displays. The layout is from
/// a real Mac: the first display of its list is to the right of the other one.
@MainActor
final class PointerOriginTests: XCTestCase {
    private let displays = [
        AppleDisplayInfo(
            displayIndex: 3, originX: 3024, originY: 0,
            width: 5120, height: 2880, flags: 0),
        AppleDisplayInfo(
            displayIndex: 1, originX: 0, originY: 458,
            width: 3024, height: 1964, flags: 0),
    ]

    private func session(
        highPerformance: Bool,
        displayMode: VNCConfiguration.DisplayMode = .oneDisplay,
        framebuffer: (Int, Int) = (8144, 2880)
    ) async -> VNCSession {
        var configuration = VNCConfiguration(
            videoQualityMode: highPerformance ? .adaptive : .standard,
            displayMode: displayMode)
        configuration.displaySizingMode = .remoteDisplay
        let session = VNCSession(configuration: configuration)
        await session.handleServerInit(ServerInit(
            framebufferWidth: UInt16(framebuffer.0),
            framebufferHeight: UInt16(framebuffer.1),
            pixelFormat: .bgra8888,
            name: "Mac"))
        session.isHighPerformanceMode = highPerformance
        await session.updateRemoteDisplayRegions(displays)
        return session
    }

    func testHighPerformanceDisplayStartsAtZeroInsideTheWholeDesktop() async {
        let session = await session(highPerformance: true)

        XCTAssertEqual(
            session.presentedFramebufferRegion,
            CGRect(x: 3024, y: 0, width: 5120, height: 2880))
        XCTAssertEqual(session.presentedInputOrigin, .zero)
        XCTAssertEqual(session.loginPasswordFocusPoint.x, 2560)
        XCTAssertEqual(session.loginPasswordFocusPoint.y, 1440)
    }

    func testAllDisplaysInHighPerformanceStartAtZero() async {
        let session = await session(
            highPerformance: true, displayMode: .allDisplaysCombined)

        XCTAssertEqual(session.presentedInputOrigin, .zero)
        XCTAssertEqual(session.loginPasswordFocusPoint.x, 4072)
    }

    func testStandardDisplayInItsOwnFramebufferStartsAtZero() async {
        let session = await session(
            highPerformance: false, framebuffer: (5120, 2880))

        XCTAssertEqual(session.presentedInputOrigin, .zero)
        XCTAssertEqual(session.loginPasswordFocusPoint.x, 2560)
    }

    func testStandardCropOfTheWholeDesktopKeepsTheOffset() async {
        let session = await session(highPerformance: false)

        XCTAssertEqual(session.presentedInputOrigin, CGPoint(x: 3024, y: 0))
        XCTAssertEqual(session.loginPasswordFocusPoint.x, 4072)
    }

    // MARK: - From pull request 1

    func testHighPerformanceInputDoesNotAddUnselectedMonitorOffset() async throws {
        for origin in [CGPoint(x: 1920, y: 0), CGPoint(x: 0, y: 1080)] {
            let session = VNCSession(configuration: VNCConfiguration(
                videoQualityMode: .adaptive,
                displaySizingMode: .remoteDisplay))
            await session.updateRemoteDisplayRegions([
                AppleDisplayInfo(
                    displayIndex: 1, originX: Int32(origin.x), originY: Int32(origin.y),
                    width: 2560, height: 1440, flags: 0),
                AppleDisplayInfo(
                    displayIndex: 2, originX: 0, originY: 0,
                    width: 1920, height: 1080, flags: 0),
            ])
            session.isHighPerformanceMode = true

            XCTAssertEqual(session.presentedVideoDisplayRegions.first?.origin, .zero)
            XCTAssertEqual(session.presentedInputOrigin, .zero)
            // A half-size viewport must still target framebuffer pixel (20, 12).
            let point = try XCTUnwrap(RemoteViewportState().framebufferPoint(
                for: CGPoint(x: 10, y: 6),
                viewSize: CGSize(width: 1280, height: 720),
                framebufferSize: session.presentedFramebufferSize))
            XCTAssertEqual(CGPoint(
                x: point.x + session.presentedInputOrigin.x,
                y: point.y + session.presentedInputOrigin.y), CGPoint(x: 20, y: 12))

            // Rendering/cropping metadata retains the physical desktop origin.
            XCTAssertEqual(session.presentedFramebufferRegion?.origin, origin)
            session.isHighPerformanceMode = false
            XCTAssertEqual(session.presentedInputOrigin, origin,
                "Fallback to Standard must restore the framebuffer crop offset")
        }
    }

    func testHighPerformanceInputOriginForOtherDisplayModes() async {
        for mode in [VNCConfiguration.DisplayMode.oneDisplay, .allDisplaysCombined,
                     .twoVirtualDisplays] {
            let session = VNCSession(configuration: VNCConfiguration(
                videoQualityMode: .adaptive,
                displaySizingMode: mode == .twoVirtualDisplays ? .matchClient : .remoteDisplay,
                displayMode: mode))
            await session.updateRemoteDisplayRegions([
                AppleDisplayInfo(
                    displayIndex: 1, originX: 0, originY: 0,
                    width: 2560, height: 1440, flags: 0),
                AppleDisplayInfo(
                    displayIndex: 2, originX: 2560, originY: 0,
                    width: 1920, height: 1080, flags: 0),
            ])
            session.isHighPerformanceMode = true
            XCTAssertEqual(session.presentedInputOrigin, .zero)
        }
    }

    func testDisplayLayoutBeforeOfferSetsCanvasWithoutCodedGeometry() async {
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive, displayMode: .twoVirtualDisplays))
        await session.handleServerInit(ServerInit(
            framebufferWidth: 640, framebufferHeight: 480,
            pixelFormat: .bgra8888, name: "Mac"))
        await session.updateRemoteDisplayRegions([
            AppleDisplayInfo(displayIndex: 1, originX: 0, originY: 0,
                             width: 800, height: 600, flags: 0),
            AppleDisplayInfo(displayIndex: 2, originX: 800, originY: 0,
                             width: 1024, height: 768, flags: 0),
        ])
        XCTAssertEqual(session.framebufferWidth, 640)

        await session.activateVideoDisplays(offeredCount: 2)

        XCTAssertEqual(session.framebufferWidth, 1824)
        XCTAssertEqual(session.framebufferHeight, 768)
        XCTAssertEqual(session.videoBandRenderer.screenWidth, 800)
        XCTAssertEqual(session.secondaryVideoBandRenderer.screenWidth, 1024)
    }

    /// With displays of different sizes the pointer must use the canvas the
    /// picture uses, not two times the first display.
    func testTwoVirtualDisplaysOfDifferentSizesShareOneCanvas() async {
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive,
            displaySizingMode: .matchClient,
            displayMode: .twoVirtualDisplays))
        await session.activateVideoDisplays(offeredCount: 2)
        await session.updateRemoteDisplayRegions([
            AppleDisplayInfo(
                displayIndex: 10, originX: 0, originY: 0,
                width: 2880, height: 1800, flags: 0),
            AppleDisplayInfo(
                displayIndex: 11, originX: 2880, originY: 0,
                width: 3840, height: 2160, flags: 0),
        ])
        await session.applyAcceptedMediaStreamGeometry(VideoFrameGeometry(
            width: 2880, height: 1800, mediaGeneration: 1))

        let regions = session.presentedVideoDisplayRegions
        XCTAssertEqual(regions, [
            CGRect(x: 0, y: 0, width: 2880, height: 1800),
            CGRect(x: 2880, y: 0, width: 3840, height: 2160),
        ])
        XCTAssertEqual(session.presentedFramebufferSize, CGSize(width: 6720, height: 2160))
        XCTAssertEqual(session.presentedFramebufferSize, regions[0].union(regions[1]).size)
        XCTAssertEqual(session.framebufferWidth, 6720)
        XCTAssertEqual(session.framebufferHeight, 2160)
        XCTAssertEqual(session.loginPasswordFocusPoint.x, 1440, "the middle of the first display")
        XCTAssertEqual(session.loginPasswordFocusPoint.y, 900)
    }

    /// The user changes the resolution of either display in the Mac's System
    /// Settings. A tiled stream does not report it: the layout alone must
    /// resize the canvas and the renderer of that display.
    func testANewLayoutResizesTheRendererOfTheChangedDisplay() async {
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive,
            displaySizingMode: .matchClient,
            displayMode: .twoVirtualDisplays))
        await session.activateVideoDisplays(offeredCount: 2)
        let sizes = [(3840, 2160), (2880, 1800)]
        for first in sizes {
            for second in sizes {
                await session.updateRemoteDisplayRegions([
                    AppleDisplayInfo(
                        displayIndex: 10, originX: 0, originY: 0,
                        width: UInt32(first.0), height: UInt32(first.1), flags: 0),
                    AppleDisplayInfo(
                        displayIndex: 11, originX: Int32(first.0), originY: 0,
                        width: UInt32(second.0), height: UInt32(second.1), flags: 0),
                ])
                let renderers = [session.videoBandRenderer, session.secondaryVideoBandRenderer]
                XCTAssertEqual(renderers.map(\.screenWidth), [CGFloat(first.0), CGFloat(second.0)])
                XCTAssertEqual(renderers.map(\.screenHeight), [CGFloat(first.1), CGFloat(second.1)])
                XCTAssertEqual(session.framebufferWidth, first.0 + second.0)
                XCTAssertEqual(session.framebufferHeight, max(first.1, second.1))
                XCTAssertEqual(
                    session.presentedFramebufferSize,
                    CGSize(width: first.0 + second.0, height: max(first.1, second.1)))
            }
        }
    }

    func testMatchClientInputIgnoresPreviousPhysicalDisplayOrigin() async {
        for count in [1, 2] {
            let session = VNCSession(configuration: VNCConfiguration(
                videoQualityMode: .adaptive,
                displaySizingMode: .matchClient,
                displayMode: count == 1 ? .oneDisplay : .twoVirtualDisplays))
            await session.updateRemoteDisplayRegions([
                AppleDisplayInfo(
                    displayIndex: 1, originX: 1920, originY: 1080,
                    width: 2560, height: 1440, flags: 0),
                AppleDisplayInfo(
                    displayIndex: 2, originX: 0, originY: 0,
                    width: 1920, height: 1080, flags: 0),
            ])
            session.isHighPerformanceMode = true
            XCTAssertEqual(session.presentedInputOrigin, .zero)
            XCTAssertNil(session.presentedFramebufferRegion)
        }
    }

    // MARK: - One of two video displays in a view

    private func twoVirtualDisplaySession() async -> VNCSession {
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive,
            displaySizingMode: .matchClient,
            displayMode: .twoVirtualDisplays))
        await session.handleServerInit(ServerInit(
            framebufferWidth: 5760,
            framebufferHeight: 1800,
            pixelFormat: .bgra8888,
            name: "Mac"))
        session.isHighPerformanceMode = true
        session.activeVideoDisplayCount = 2
        return session
    }

    func testEachOfTwoVideoDisplaysHasItsRegion() async {
        let session = await twoVirtualDisplaySession()

        XCTAssertEqual(
            session.presentedVideoDisplayRegion(at: 0),
            CGRect(x: 0, y: 0, width: 2880, height: 1800))
        XCTAssertEqual(
            session.presentedVideoDisplayRegion(at: 1),
            CGRect(x: 2880, y: 0, width: 2880, height: 1800))
        XCTAssertNil(session.presentedVideoDisplayRegion(at: 2))
    }

    func testOneVideoDisplayHasNoRegionToChoose() async {
        let session = await twoVirtualDisplaySession()
        session.activeVideoDisplayCount = 1

        XCTAssertNil(session.presentedVideoDisplayRegion(at: 0))
        XCTAssertNil(session.presentedVideoDisplayRegion(at: 1))
    }

    func testSecondWindowWaitsThroughNegotiationAndStandardFallback() async {
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive, displayMode: .twoVirtualDisplays))
        let desktop = RemoteDesktopView(session: session)
        let first = desktop.showsVideoDisplay(0)
        let second = desktop.showsVideoDisplay(1)
        await session.handleServerInit(ServerInit(
            framebufferWidth: 5760, framebufferHeight: 1800,
            pixelFormat: .bgra8888, name: "Mac"))

        XCTAssertTrue(session.connectionState.isConnected)
        XCTAssertTrue(second.waitsForVideoDisplay)
        XCTAssertFalse(first.waitsForVideoDisplay)
        XCTAssertFalse(desktop.waitsForVideoDisplay)

        session.isHighPerformanceMode = true
        XCTAssertTrue(second.waitsForVideoDisplay)
        session.activeVideoDisplayCount = 2
        XCTAssertFalse(second.waitsForVideoDisplay)
        session.activeVideoDisplayCount = 1
        XCTAssertTrue(second.waitsForVideoDisplay)
        session.isHighPerformanceMode = false
        XCTAssertTrue(second.waitsForVideoDisplay)
        XCTAssertFalse(first.waitsForVideoDisplay)
        XCTAssertFalse(second.showsVideoDisplay(nil).waitsForVideoDisplay)
    }

    func testAPointInTheViewOfTheSecondDisplayAddsItsOffset() async throws {
        let session = await twoVirtualDisplaySession()
        let region = try XCTUnwrap(session.presentedVideoDisplayRegion(at: 1))

        // The view shows only this display, at half size.
        let point = try XCTUnwrap(RemoteViewportState().framebufferPoint(
            for: CGPoint(x: 720, y: 450),
            viewSize: CGSize(width: 1440, height: 900),
            framebufferSize: region.size))
        XCTAssertEqual(CGPoint(
            x: point.x + session.presentedInputOrigin.x + region.minX,
            y: point.y + session.presentedInputOrigin.y + region.minY),
            CGPoint(x: 4320, y: 900))
    }
}
