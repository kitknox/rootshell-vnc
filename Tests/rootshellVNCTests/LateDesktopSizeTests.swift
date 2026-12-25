import CoreGraphics
import Foundation
import RFBProtocol
@testable import RFBRendering
@testable import rootshellVNC
import XCTest

/// The size of the Mac's own desktop, handled after the virtual display's video
/// started, must not stay as the size of the canvas.
@MainActor
final class LateDesktopSizeTests: XCTestCase {
    private func session(
        sizing: VNCConfiguration.DisplaySizingMode, tiles: Int = 1
    ) async -> (VNCSession, VideoStreamManager) {
        let session = VNCSession(configuration: VNCConfiguration(
            videoQualityMode: .adaptive, displaySizingMode: sizing))
        session.isHighPerformanceMode = true
        await session.applyServerDesktopSize(width: 2384, height: 1456)
        let manager = VideoStreamManager()
        manager.onFrameGeometryChange = { [weak session] geometry in
            Task { @MainActor in await session?.applyAcceptedMediaStreamGeometry(geometry) }
        }
        manager.startStream(
            streamID: 1, width: 2384, height: 1456,
            usesDecodingOrderNumbers: tiles > 1, numberOfTiles: tiles) { _, _ in }
        session.videoStreamManager = manager
        return (session, manager)
    }

    private func size(_ session: VNCSession) -> CGSize {
        CGSize(width: session.framebufferWidth, height: session.framebufferHeight)
    }

    /// Give a wrong report time to arrive.
    private func settle() async throws { try await Task.sleep(for: .milliseconds(200)) }

    func testTheVideoPutsALateDesktopSizeRight() async throws {
        let (session, manager) = await session(sizing: .matchClient)
        defer { manager.stopStream() }
        manager.acceptCodedDimensions(width: 2384, height: 1456)
        await session.applyServerDesktopSize(width: 5120, height: 2880)
        try await settle()
        XCTAssertEqual(size(session), CGSize(width: 2384, height: 1456))
        XCTAssertEqual(session.videoBandRenderer.screenWidth, 2384)
        XCTAssertEqual(manager.frameGeometrySnapshot.width, 2384)
    }

    /// The display gets another size: the message can come before or after the
    /// video of that size. The new size stays in both orders.
    func testANewSizeOfTheVirtualDisplayStays() async throws {
        for messageFirst in [true, false] {
            let (session, manager) = await session(sizing: .matchClient)
            defer { manager.stopStream() }
            manager.acceptCodedDimensions(width: 2384, height: 1456)
            if messageFirst {
                await session.applyServerDesktopSize(width: 3632, height: 2272)
                try await settle()
            }
            manager.acceptCodedDimensions(width: 3632, height: 2272)
            if !messageFirst { await session.applyServerDesktopSize(width: 3632, height: 2272) }
            try await settle()
            XCTAssertEqual(
                size(session), CGSize(width: 3632, height: 2272), "message first: \(messageFirst)")
        }
    }

    /// Without a virtual display, before the first video, and with a tiled
    /// stream (its coded size is one band), the size of the server counts.
    func testElsewhereTheSizeOfTheServerCounts() async throws {
        let cases: [(VNCConfiguration.DisplaySizingMode, Int, Bool)] = [
            (.remoteDisplay, 1, true), (.matchClient, 1, false), (.matchClient, 4, true),
        ]
        for (sizing, tiles, hasVideo) in cases {
            let (session, manager) = await session(sizing: sizing, tiles: tiles)
            defer { manager.stopStream() }
            if hasVideo {
                manager.acceptCodedDimensions(width: 2384, height: tiles > 1 ? 364 : 1456)
            }
            await session.applyServerDesktopSize(width: 5120, height: 2880)
            try await settle()
            XCTAssertEqual(
                size(session), CGSize(width: 5120, height: 2880),
                "\(sizing), \(tiles) tiles, video: \(hasVideo)")
        }
    }
}
