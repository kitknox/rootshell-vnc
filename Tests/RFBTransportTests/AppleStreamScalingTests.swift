import XCTest
import RFBProtocol
@testable import RFBTransport

final class AppleStreamScalingTests: XCTestCase {
    private var capabilities: AppleServerCapabilities? {
        var field = Data(count: AppleServerCapabilities.serverInitPrefixByteCount)
        field[7] = 0x80 // command 8
        return AppleServerCapabilities(serverInitNameField: field)
    }

    func testDefaultsAndIncompatibleSessionsSendNothing() {
        var scaling = AppleStreamScaling()
        for (mode, server, media, virtual, layout) in [
            (AppleStreamResolution.original, capabilities, false, false, true),
            (.half, nil, false, false, true),
            (.half, capabilities, true, false, true),
            (.half, capabilities, false, true, true),
            (.half, capabilities, false, false, false),
            (.automatic, capabilities, true, false, true),
        ] {
            XCTAssertNil(scaling.configure(
                mode, capabilities: server, usesMedia: media, virtual: virtual,
                hasDisplayInfo: layout))
            XCTAssertNil(scaling.observe(bytes: 200_000, started: 1, now: 500_000_000))
            XCTAssertEqual(scaling.desktopCoordinate(100), 100)
        }
    }

    func testLargeFastFrameAndTimeoutDoNotChangeInputScale() {
        var scaling = AppleStreamScaling()
        _ = scaling.configure(.automatic, capabilities: capabilities,
                              usesMedia: false, virtual: false, hasDisplayInfo: true)
        XCTAssertNil(scaling.observe(bytes: 5_000_000, started: 0, now: 350_000_000))
        XCTAssertNotNil(scaling.observe(bytes: 100_000, started: 400_000_000, now: 800_000_000))
        XCTAssertFalse(scaling.confirmLayout(from: (3456, 2234), to: (1920, 1080)))
        XCTAssertFalse(scaling.confirmLayout(from: (1728, 1117), to: (3456, 2234)))
        scaling.cancelPending()
        XCTAssertFalse(scaling.confirmLayout(from: (3456, 2234), to: (1728, 1117)))
        XCTAssertEqual(scaling.desktopCoordinate(100), 100)
        XCTAssertNotNil(scaling.observe(
            bytes: 100_000, started: 13_000_000_000, now: 13_500_000_000))
    }

    func testAutomaticWaitsForConfirmationAndSustainedRecovery() {
        var scaling = AppleStreamScaling()
        XCTAssertNil(scaling.configure(
            .automatic, capabilities: capabilities, usesMedia: false,
            virtual: false, hasDisplayInfo: true))
        var now: UInt64 = 0
        func sample(ms: UInt64, bytes: Int = 100_000) -> Data? {
            let start = now
            now += ms * 1_000_000
            return scaling.observe(bytes: bytes, started: start, now: now)
        }
        XCTAssertNil(sample(ms: 500, bytes: 64))
        XCTAssertNil(sample(ms: 120))
        XCTAssertEqual(sample(ms: 120), MessageWriter.writeAppleServerScaling(halfSize: true))
        XCTAssertNil(sample(ms: 500))
        XCTAssertEqual(scaling.desktopCoordinate(50), 50)
        XCTAssertTrue(scaling.confirmLayout(from: (3456, 2234), to: (1728, 1117)))
        XCTAssertEqual(scaling.desktopCoordinate(50), 100)
        for _ in 0..<8 { XCTAssertNil(sample(ms: 10)) }
        now += 5_000_000_000
        for _ in 0..<4 { XCTAssertNil(sample(ms: 10)) }
        XCTAssertNil(sample(ms: 200))
        for _ in 0..<4 { XCTAssertNil(sample(ms: 10)) }
        XCTAssertEqual(sample(ms: 10), Data([8, 0, 0x3f, 0xf0, 0, 0, 0, 0, 0, 0]))
        XCTAssertEqual(scaling.desktopCoordinate(50), 100)
        XCTAssertTrue(scaling.confirmLayout(from: (1728, 1117), to: (3456, 2234)))
        XCTAssertEqual(scaling.desktopCoordinate(50), 50)
    }
}
