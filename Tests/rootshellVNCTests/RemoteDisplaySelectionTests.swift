import CoreGraphics
import RFBProtocol
import XCTest
@testable import rootshellVNC

/// The presented region follows the chosen display.
@MainActor
final class RemoteDisplaySelectionTests: XCTestCase {
    private let displays = [
        AppleDisplayInfo(
            displayIndex: 1, originX: 0, originY: 0,
            width: 2560, height: 1440, flags: 0),
        AppleDisplayInfo(
            displayIndex: 7, originX: 2560, originY: 0,
            width: 1920, height: 1080, flags: 0),
    ]

    private func session(
        preferred: UInt32?, displayCount: Int = 1,
        mode: VNCConfiguration.VideoQualityMode = .standard
    ) -> VNCSession {
        var configuration = VNCConfiguration(
            videoQualityMode: mode,
            displayCount: displayCount)
        configuration.preferredDisplayID = preferred
        configuration.displaySizingMode = .remoteDisplay
        return VNCSession(configuration: configuration)
    }

    func testFirstDisplayIsSelectedWithoutAPreference() async {
        let session = session(preferred: nil)
        await session.updateRemoteDisplayRegions(displays)

        XCTAssertEqual(session.remoteDisplays.map(\.id), [1, 7])
        XCTAssertEqual(session.selectedRemoteDisplayID, 1)
    }

    func testChosenDisplayLeadsThePresentedRegions() async {
        let session = session(preferred: 7)
        await session.updateRemoteDisplayRegions(displays)

        XCTAssertEqual(
            session.remoteDisplays.map(\.id), [1, 7],
            "The list keeps the order of the server")
        XCTAssertEqual(session.selectedRemoteDisplayID, 7)
        XCTAssertEqual(
            session.remoteDisplayRegions.first,
            CGRect(x: 2560, y: 0, width: 1920, height: 1080))
    }

    /// The Mac sends the High Performance video of its main display whatever
    /// SetDisplay says. A chosen display would only move the pointer there.
    func testHighPerformanceAlwaysShowsTheFirstDisplay() async {
        let session = session(preferred: 7, mode: .adaptive)
        await session.updateRemoteDisplayRegions(displays)

        XCTAssertEqual(session.selectedRemoteDisplayID, 1)
        XCTAssertEqual(
            session.remoteDisplayRegions.first,
            CGRect(x: 0, y: 0, width: 2560, height: 1440))
        XCTAssertFalse(session.canSelectRemoteDisplay)
        XCTAssertFalse(session.selectRemoteDisplay(id: 7))
    }

    func testMissingChosenDisplayFallsBackToTheFirst() async {
        let session = session(preferred: 42)
        await session.updateRemoteDisplayRegions(displays)

        XCTAssertEqual(session.selectedRemoteDisplayID, 1)
    }

    func testAllDisplaysSelectsNone() async {
        let session = session(preferred: 7, displayCount: 2)
        await session.updateRemoteDisplayRegions(displays)

        XCTAssertNil(session.selectedRemoteDisplayID)
        XCTAssertFalse(session.canSelectRemoteDisplay)
        XCTAssertEqual(session.remoteDisplays.count, 2)
    }

    /// A switch adopted without a layout answer still moves the presented
    /// region to the display the transport now shows.
    func testTheShownDisplayLeadsThePresentedRegions() async {
        let session = session(preferred: nil)
        await session.updateRemoteDisplayRegions(displays)

        await session.noteActiveAppleDisplay(7)

        XCTAssertEqual(session.selectedRemoteDisplayID, 7)
        XCTAssertEqual(
            session.remoteDisplayRegions.first,
            CGRect(x: 2560, y: 0, width: 1920, height: 1080))
    }

    /// The chosen display is not the one shown (not attached, or a switch
    /// is on its way): the session reports and presents the shown one.
    func testTheShownDisplayWinsOverTheChosenOne() async {
        let session = session(preferred: 7)
        await session.noteActiveAppleDisplay(1)
        await session.updateRemoteDisplayRegions(displays)

        XCTAssertEqual(session.selectedRemoteDisplayID, 1)
        XCTAssertEqual(
            session.remoteDisplayRegions.first,
            CGRect(x: 0, y: 0, width: 2560, height: 1440))
    }

    func testNoSwitchBeforeTheSessionIsConnected() async {
        let session = session(preferred: nil)
        await session.updateRemoteDisplayRegions(displays)

        XCTAssertFalse(session.selectRemoteDisplay(id: 7))
        XCTAssertNil(session.configuration.preferredDisplayID)
    }
}
