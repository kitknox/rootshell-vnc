import XCTest
@testable import rootshellVNC

// Commands and Pointer from the host's menu.
@MainActor
final class VNCDesktopControlsTests: XCTestCase {
    func testCommandsAreTakenOnceInOrder() {
        let controls = VNCDesktopControls()
        controls.send(.shortcut(.copy))
        controls.send(.command(.missionControl))

        XCTAssertEqual(controls.commandRequests, 2)
        XCTAssertEqual(
            controls.takePendingCommands(newest: 2),
            [.shortcut(.copy), .command(.missionControl)])
        XCTAssertEqual(controls.takePendingCommands(newest: 2), [])
    }

    func testCommandsSentWithoutAViewAreNotReplayed() {
        let controls = VNCDesktopControls()
        controls.send(.command(.logOutUser))

        // A view that appears now has already seen the first request.
        let seen = controls.commandRequests
        controls.send(.shortcut(.copy))

        XCTAssertEqual(
            controls.takePendingCommands(newest: controls.commandRequests - seen),
            [.shortcut(.copy)])
        XCTAssertEqual(controls.takePendingCommands(newest: 1), [])
    }

    func testSetPointerModeIsARequestUntilTheViewAppliesIt() {
        let controls = VNCDesktopControls()
        controls.setPointerMode(.trackpad)

        XCTAssertEqual(controls.requestedPointerMode, .trackpad)
        XCTAssertEqual(controls.pointerModeRequests, 1)
        XCTAssertEqual(controls.pointerMode, .direct)
    }
}
