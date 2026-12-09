import XCTest
@testable import rootshellVNC

final class RemoteModifierHoldTests: XCTestCase {
    @MainActor
    func testReleasingOrdinaryChordKeepsHeldShiftDown() {
        let hold = RemoteModifierHold()
        let shift = KeyboardInputHandler.keysymShiftL
        XCTAssertTrue(hold.setHeld(true, keysym: shift))
        XCTAssertFalse(hold.setHeld(true, keysym: shift))

        XCTAssertFalse(hold.forwardOrdinaryTransition(down: true, keysym: shift))
        XCTAssertTrue(hold.forwardOrdinaryTransition(down: true, keysym: KeyboardInputHandler.keysymTab))
        XCTAssertTrue(hold.forwardOrdinaryTransition(down: false, keysym: KeyboardInputHandler.keysymTab))
        XCTAssertFalse(hold.forwardOrdinaryTransition(down: false, keysym: shift))

        XCTAssertTrue(hold.isHolding(shift))
        XCTAssertTrue(hold.setHeld(false, keysym: shift))
        XCTAssertFalse(hold.setHeld(false, keysym: shift))
    }

    @MainActor
    func testReleasingHoldPreservesAnAlreadyPressedModifier() {
        let hold = RemoteModifierHold()
        let shift = KeyboardInputHandler.keysymShiftL

        XCTAssertTrue(hold.forwardOrdinaryTransition(down: true, keysym: shift))
        XCTAssertFalse(hold.setHeld(true, keysym: shift))
        XCTAssertTrue(hold.isHolding(shift))
        XCTAssertFalse(hold.setHeld(false, keysym: shift))
        XCTAssertTrue(hold.forwardOrdinaryTransition(down: false, keysym: shift))
    }

    @MainActor
    func testReleasingAllUsesReverseOrderAndSkipsOrdinaryHolds() {
        let hold = RemoteModifierHold()
        let shift = KeyboardInputHandler.keysymShiftL
        let option = KeyboardInputHandler.keysymMetaL
        let command = KeyboardInputHandler.keysymSuperL

        XCTAssertTrue(hold.setHeld(true, keysym: shift))
        XCTAssertTrue(hold.setHeld(true, keysym: option))
        XCTAssertTrue(hold.setHeld(true, keysym: command))
        XCTAssertFalse(hold.forwardOrdinaryTransition(down: true, keysym: option))

        XCTAssertEqual(hold.releaseAll(), [command, shift])
        XCTAssertFalse(hold.isHolding(option))
        XCTAssertTrue(hold.forwardOrdinaryTransition(down: false, keysym: option))
        XCTAssertTrue(hold.releaseAll().isEmpty)
    }

    @MainActor
    func testTransportResetDiscardsBothModifierOwners() {
        let hold = RemoteModifierHold()
        let shift = KeyboardInputHandler.keysymShiftL
        let command = KeyboardInputHandler.keysymSuperL

        XCTAssertTrue(hold.setHeld(true, keysym: shift))
        XCTAssertTrue(hold.forwardOrdinaryTransition(down: true, keysym: command))
        hold.reset()

        XCTAssertFalse(hold.isHolding(shift))
        XCTAssertTrue(hold.setHeld(true, keysym: command))
    }
}
