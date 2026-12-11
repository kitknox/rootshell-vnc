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

    /// Every item the host menu shows sends the keys its title names: the
    /// menu's platform is the keyboard handler's, also after the session
    /// learns that the server is a Mac.
    func testTheMenuShowsThePlatformTheKeyboardSends() throws {
        let keys = SentKeys()
        var isMac = false
        let handler = KeyboardInputHandler(
            sendKeyEvent: { down, key in if down { keys.sent.append(key) } },
            usesAppleModifierConvention: { isMac })
        let controls = VNCDesktopControls()
        XCTAssertEqual(controls.commandPlatform, .other)

        for mac in [false, true, false] {
            isMac = mac
            controls.follow(handler)
            let platform = controls.commandPlatform
            XCTAssertEqual(platform, mac ? .mac : .other)

            let shown = RemoteMenuShortcut.available(RemoteMenuShortcut.allCases, on: platform)
            XCTAssertFalse(shown.isEmpty)
            for shortcut in shown {
                let chord = try XCTUnwrap(shortcut.chord(for: platform))
                keys.sent = []
                handler.handleMenuShortcut(shortcut)
                XCTAssertEqual(
                    keys.sent,
                    KeyboardInputHandler.keysyms(for: chord.modifiers, appleModifierConvention: mac)
                        + [chord.key.keysym],
                    "\(shortcut) shows \(shortcut.menuTitle(for: platform))")
            }

            let commands = (platform == .mac ? RemoteCommand.macSpecific : [])
                + RemoteCommand.keys + RemoteCommand.systemCommands(for: platform)
            for command in commands {
                let chord = command.remoteChord(appleModifierConvention: mac, platform: platform)
                keys.sent = []
                handler.handleRemoteCommand(command)
                XCTAssertFalse(keys.sent.isEmpty, "\(command) sends nothing")
                XCTAssertEqual(keys.sent, chord.modifiers + [chord.key], "\(command)")
            }
        }
    }
}

@MainActor
private final class SentKeys {
    var sent: [UInt32] = []
}
