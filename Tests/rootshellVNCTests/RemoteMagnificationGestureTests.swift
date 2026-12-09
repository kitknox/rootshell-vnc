import RFBProtocol
import XCTest
@testable import rootshellVNC

final class RemoteMagnificationGestureTests: XCTestCase {
    func testCumulativeScaleBecomesIncrementalDeltasAtTheInitialAnchor() throws {
        var gesture = RemoteMagnificationGesture(x: 300, y: 450)
        XCTAssertEqual(gesture.boundary(.began), AppleMagnifyEvent(
            magnification: 0, x: 300, y: 450, phase: .began))
        let opening = try XCTUnwrap(gesture.update(to: 1.25))
        let reversal = try XCTUnwrap(gesture.update(to: 1))
        XCTAssertEqual(opening, AppleMagnifyEvent(
            magnification: 0.25, x: 300, y: 450, phase: .changed))
        XCTAssertEqual(reversal.magnification, -0.2, accuracy: 0.0001)
        XCTAssertEqual(reversal.x, opening.x)
        XCTAssertEqual(reversal.y, opening.y)
        XCTAssertEqual(gesture.boundary(.cancelled), AppleMagnifyEvent(
            magnification: 0, x: 300, y: 450, phase: .cancelled))
    }

    func testInvalidOrUnchangedScalesDoNotAdvanceTheGesture() {
        var gesture = RemoteMagnificationGesture(x: 100, y: 100)
        XCTAssertNil(gesture.update(to: .nan))
        XCTAssertNil(gesture.update(to: 0))
        XCTAssertNil(gesture.update(to: 1))
        XCTAssertEqual(gesture.update(to: 1.5)?.magnification, 0.5)
    }

    func testQueueCoalescesScaleWithoutCrossingGestureBoundaries() {
        func sample(_ phase: AppleMagnifyEvent.Phase, _ delta: Double = 0) -> SessionInputEvent {
            .magnify(AppleMagnifyEvent(magnification: delta, x: 150, y: 200, phase: phase))
        }
        var queue = SessionInputQueue()
        for event in [sample(.began), sample(.changed, 0.5), sample(.changed, 0.5), sample(.ended)] {
            queue.enqueue(event)
        }
        XCTAssertEqual(queue.dequeue(), sample(.began))
        XCTAssertEqual(queue.dequeue(), sample(.changed, 1.25))
        XCTAssertEqual(queue.dequeue(), sample(.ended))
        XCTAssertTrue(queue.isEmpty)
    }
}
