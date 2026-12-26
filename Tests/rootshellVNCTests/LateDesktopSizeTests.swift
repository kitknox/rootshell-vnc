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
        await session.applyServerDesktopSize(
            width: 5120, height: 2880, requestGeneration: 0)
        try await settle()
        XCTAssertEqual(size(session), CGSize(width: 2384, height: 1456))
        XCTAssertEqual(session.videoBandRenderer.screenWidth, 2384)
        XCTAssertEqual(manager.frameGeometrySnapshot.width, 2384)
    }

    func testQueuedPhysicalDesktopCannotUndoASentResizeBeforeVideoChanges() async throws {
        let (session, manager) = await session(sizing: .matchClient)
        defer { manager.stopStream() }
        manager.acceptCodedDimensions(width: 2384, height: 1456)
        let target = try XCTUnwrap(RemoteDisplaySize.fixed(
            pointSize: CGSize(width: 5120, height: 2880)))
        await session.applyRequestedRemoteDisplayGeometry(target)
        await session.applyServerDesktopSize(
            width: 2384, height: 1456, requestGeneration: 0)
        try await settle()
        XCTAssertEqual(size(session), CGSize(width: 5120, height: 2880))
        XCTAssertEqual(manager.frameGeometrySnapshot.width, 5120)
        XCTAssertEqual(session.videoBandRenderer.screenWidth, 5120)
    }

    func testLiveDesktopSizeSurvivesSwitchFromOneTileToFour() async throws {
        let (session, manager) = await session(sizing: .matchClient)
        defer { manager.stopStream() }
        manager.acceptCodedDimensions(width: 2384, height: 1456)
        let target = try XCTUnwrap(RemoteDisplaySize.fixed(
            pointSize: CGSize(width: 5120, height: 2880)))
        await session.applyRequestedRemoteDisplayGeometry(target)
        await session.applyServerDesktopSize(
            width: target.pixelWidth, height: target.pixelHeight, requestGeneration: 1)
        try await settle()
        XCTAssertEqual(size(session), CGSize(width: 5120, height: 2880))

        manager.prepareForStreamReconfiguration(mediaGeneration: 2, numberOfTiles: 4)
        manager.acceptCodedDimensions(width: 5120, height: 720)
        XCTAssertEqual(session.videoBandRenderer.screenWidth, 5120)
        XCTAssertEqual(manager.frameGeometrySnapshot.width, 5120)
        XCTAssertEqual(manager.frameGeometrySnapshot.height, 2880)
        XCTAssertEqual(manager.frameGeometrySnapshot.expectedBandCount, 4)
    }

    func testOldParameterSetsCannotUndoAResizeBeforeFourTileVideoStarts() async throws {
        let (session, manager) = await session(sizing: .matchClient)
        defer { manager.stopStream() }
        manager.acceptCodedDimensions(width: 2384, height: 1456)
        let queued = try XCTUnwrap(manager.codedFrameGeometry)
        let target = try XCTUnwrap(RemoteDisplaySize.fixed(
            pointSize: CGSize(width: 5120, height: 2880)))
        await session.applyRequestedRemoteDisplayGeometry(target)

        // Both a fresh repeat of the old SPS and an already queued owner
        // callback arrive before the new AVC negotiation.
        XCTAssertNil(manager.acceptCodedDimensions(width: 2384, height: 1456))
        await session.applyAcceptedMediaStreamGeometry(queued)
        XCTAssertEqual(size(session), CGSize(width: 5120, height: 2880))
        XCTAssertEqual(session.videoBandRenderer.screenWidth, 5120)
        XCTAssertEqual(manager.frameGeometrySnapshot.height, 2880)

        manager.prepareForStreamReconfiguration(mediaGeneration: 2, numberOfTiles: 4)
        manager.acceptCodedDimensions(width: 5120, height: 720)
        XCTAssertEqual(manager.frameGeometrySnapshot.expectedBandCount, 4)
        XCTAssertEqual(manager.frameGeometrySnapshot.width, 5120)

        // A subsequent one-tile format is authoritative again.
        manager.onFrameGeometryChange = nil
        manager.prepareForStreamReconfiguration(mediaGeneration: 3, numberOfTiles: 1)
        let newer = try XCTUnwrap(manager.acceptCodedDimensions(width: 2880, height: 1800))
        await session.applyAcceptedMediaStreamGeometry(newer)
        XCTAssertEqual(size(session), CGSize(width: 2880, height: 1800))
    }

    func testServerSizeWinsWhenRequestNotificationArrivesLate() async throws {
        let (session, manager) = await session(sizing: .matchClient)
        defer { manager.stopStream() }
        let requested = try XCTUnwrap(RemoteDisplaySize.fixed(
            pointSize: CGSize(width: 5120, height: 2880)))
        manager.acceptCodedDimensions(width: 2384, height: 1456)
        let queued = try XCTUnwrap(manager.codedFrameGeometry)
        // The reply arrives while send is suspended, before either the
        // transport's decoder update or the main actor's size notification.
        await session.applyServerDesktopSize(width: 4096, height: 2304, requestGeneration: 1)
        await session.applyAcceptedMediaStreamGeometry(queued)
        XCTAssertNil(manager.acceptCodedDimensions(width: 2384, height: 1456))
        XCTAssertEqual(size(session), CGSize(width: 4096, height: 2304))
        XCTAssertEqual(session.videoBandRenderer.screenWidth, 4096)
        manager.expectVirtualDisplay(width: 5120, height: 2880, mediaGeneration: 2)
        XCTAssertEqual(manager.frameGeometrySnapshot.width, 4096)
        await session.applyRequestedRemoteDisplayGeometry(requested)
        XCTAssertEqual(size(session), CGSize(width: 4096, height: 2304))
        // Repairing a stale physical resize must also use the confirmed size.
        await session.applyServerDesktopSize(width: 2384, height: 1456, requestGeneration: 0)
        try await settle()
        XCTAssertEqual(size(session), CGSize(width: 4096, height: 2304))
        XCTAssertEqual(session.standardFramebufferSize, size(session))
        XCTAssertEqual(session.videoBandRenderer.screenWidth, 4096)
        XCTAssertEqual(manager.frameGeometrySnapshot.height, 2304)
        manager.prepareForStreamReconfiguration(mediaGeneration: 2, numberOfTiles: 4)
        manager.acceptCodedDimensions(width: 4096, height: 576)
        XCTAssertEqual(manager.frameGeometrySnapshot.expectedBandCount, 4)

        // The confirmation applies to one request only.
        await session.applyRequestedRemoteDisplayGeometry(requested)
        XCTAssertEqual(size(session), CGSize(width: 5120, height: 2880))
    }

    func testConfirmationOfUnchangedCanvasCorrectsProvisionalDecoderSize() async throws {
        let (session, manager) = await session(sizing: .matchClient)
        defer { manager.stopStream() }
        manager.expectVirtualDisplay(width: 5120, height: 2880, mediaGeneration: 2)
        manager.prepareForStreamReconfiguration(mediaGeneration: 2, numberOfTiles: 4)
        await session.applyServerDesktopSize(width: 2384, height: 1456, requestGeneration: 1)
        try await settle()
        XCTAssertEqual(manager.frameGeometrySnapshot.width, 2384)
        XCTAssertEqual(manager.frameGeometrySnapshot.height, 1456)
    }

    func testDelayedLiveResizeCannotReplaceNewerVirtualDisplay() async throws {
        let (session, manager) = await session(sizing: .matchClient)
        defer { manager.stopStream() }
        let first = try XCTUnwrap(RemoteDisplaySize.fixed(
            pointSize: CGSize(width: 1192, height: 728)))
        let second = try XCTUnwrap(RemoteDisplaySize.fixed(
            pointSize: CGSize(width: 1440, height: 900)))
        await session.applyRequestedRemoteDisplayGeometry(first)
        await session.applyRequestedRemoteDisplayGeometry(second)
        manager.onFrameGeometryChange = nil
        manager.prepareForStreamReconfiguration(mediaGeneration: 2, numberOfTiles: 1)
        manager.acceptCodedDimensions(width: 2880, height: 1800)
        await session.applyAcceptedMediaStreamGeometry(try XCTUnwrap(manager.codedFrameGeometry))
        await session.applyServerDesktopSize(
            width: first.pixelWidth, height: first.pixelHeight, requestGeneration: 1)
        XCTAssertEqual(size(session), CGSize(width: 2880, height: 1800))
        XCTAssertEqual(session.standardFramebufferSize, size(session))
        XCTAssertEqual(session.videoBandRenderer.screenWidth, 2880)
        // A current announcement can still resize before the video changes.
        await session.applyServerDesktopSize(width: 2560, height: 1440, requestGeneration: 2)
        XCTAssertEqual(size(session), CGSize(width: 2560, height: 1440))
    }

    func testReplayCapturedBeforeRequestIsRejectedBeforeRenegotiation() async throws {
        let (session, manager) = await session(sizing: .matchClient)
        defer { manager.stopStream() }
        manager.acceptCodedDimensions(width: 2384, height: 1456)
        let queued = try XCTUnwrap(manager.codedFrameGeometry)
        let target = try XCTUnwrap(RemoteDisplaySize.fixed(
            pointSize: CGSize(width: 5120, height: 2880)))
        await session.applyRequestedRemoteDisplayGeometry(target)
        // Neither the stream nor its media generation has changed yet.
        XCTAssertEqual(manager.codedFrameGeometry, queued)
        await session.applyReplayedGeometry(queued, from: manager, requestGeneration: 0)
        XCTAssertEqual(size(session), CGSize(width: 5120, height: 2880))
        XCTAssertEqual(session.standardFramebufferSize, size(session))
        XCTAssertEqual(session.videoBandRenderer.screenWidth, 5120)
        try await settle()
        manager.prepareForStreamReconfiguration(mediaGeneration: 2, numberOfTiles: 4)
        manager.acceptCodedDimensions(width: 5120, height: 720)
        XCTAssertEqual(manager.frameGeometrySnapshot.expectedBandCount, 4)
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
                XCTAssertEqual(size(session), CGSize(width: 3632, height: 2272))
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
            await session.applyServerDesktopSize(
                width: 5120, height: 2880, requestGeneration: 0)
            try await settle()
            XCTAssertEqual(
                size(session), CGSize(width: 5120, height: 2880),
                "\(sizing), \(tiles) tiles, video: \(hasVideo)")
        }
    }
}
