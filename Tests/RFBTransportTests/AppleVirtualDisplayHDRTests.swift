import Foundation
import RFBProtocol
import XCTest
@testable import RFBTransport

/// HDR on a client-sized virtual display, against a scripted Mac.
final class AppleVirtualDisplayHDRTests: XCTestCase {
    /// The whole request for 3632x2272 pixels at 1816x1136 points, without HDR,
    /// written out by hand. This size and layout gave HDR on a real Mac (macOS
    /// 27). HDR changes only the last byte.
    private static let sdrRequest: Data = {
        var data = Data([0x1d, 0x00, 0x00, 0xc0, 0x00, 0x01, 0x00, 0x01, 0, 0, 0, 0])
        data.append(contentsOf: [0x00, 0xb8])
        let name = Data("rootshell Virtual Display".utf8)
        data.append(name + Data(repeating: 0, count: 120 - name.count))
        data.append(contentsOf: [0, 0, 0, 1, 0, 0, 0, 0]) // Dynamic Resolution, attributes
        data.append(contentsOf: [0x43, 0xd1, 0xaa, 0x5b, 0x43, 0x83, 0x28, 0x08]) // millimeters
        data.append(contentsOf: [0, 0, 0x20, 0, 0, 0, 0x20, 0]) // maximum 8192 x 8192
        data.append(contentsOf: [0, 0, 0, 0, 0, 0, 0, 7, 0, 1])
        data.append(contentsOf: [
            0x00, 0x00, 0x0e, 0x30, 0x00, 0x00, 0x08, 0xe0,
            0x00, 0x00, 0x07, 0x18, 0x00, 0x00, 0x04, 0x70,
        ])
        data.append(contentsOf: [0x40, 0x4e, 0, 0, 0, 0, 0, 0]) // 60 Hz
        data.append(contentsOf: [0, 0, 0, 0]) // mode flags
        return data
    }()

    private static let hdrRequest = sdrRequest.dropLast() + Data([1])

    private func requestDisplay(_ session: TransportSession) async throws {
        _ = try await session.requestRemoteDisplaySize(
            pixelWidth: 3632, pixelHeight: 2272, pointWidth: 1816, pointHeight: 1136)
    }

    /// A session whose virtual display is up and shows video.
    private func connectedMac() async throws -> ScriptedHighPerformanceMac {
        let mac = await ScriptedHighPerformanceMac()
        try await mac.session.connect()
        try await requestDisplay(mac.session)
        let first = try await mac.runMediaGeneration()
        XCTAssertEqual(try first.hdrModeBitmap(ofStream: 0), 1)
        let requests = await mac.displayRequests(count: 1)
        XCTAssertEqual(requests, [Self.sdrRequest])
        try await mac.runMediaGeneration()
        let settled = await mac.displayChangeSettles()
        XCTAssertTrue(settled)
        return mac
    }

    func testTurningHDROnAndOffSendsTheDisplayAgainWithOnlyTheFlagChanged() async throws {
        let mac = try await connectedMac()

        let turnedOn = try await mac.session.setVirtualDisplayHDR(true)
        XCTAssertTrue(turnedOn)
        var requests = await mac.displayRequests(count: 2)
        XCTAssertEqual(requests, [Self.sdrRequest, Self.hdrRequest])
        let hdr = try await mac.runMediaGeneration(hdr: true)
        XCTAssertEqual(try hdr.hdrModeBitmap(ofStream: 0), 9, "The next offer says HDR")
        let settled = await mac.displayChangeSettles()
        XCTAssertTrue(settled)

        let turnedOff = try await mac.session.setVirtualDisplayHDR(false)
        XCTAssertTrue(turnedOff)
        requests = await mac.displayRequests(count: 3)
        XCTAssertEqual(requests.last, Self.sdrRequest)
        let sdr = try await mac.runMediaGeneration()
        XCTAssertEqual(try sdr.hdrModeBitmap(ofStream: 0), 1, "The next offer says SDR")
        await mac.session.disconnect()
    }

    func testSettingTheSameValueSendsNothing() async throws {
        let mac = try await connectedMac()
        let sent = try await mac.session.setVirtualDisplayHDR(false)
        XCTAssertFalse(sent)
        let requests = await mac.displayRequests()
        XCTAssertEqual(requests.count, 1)
        await mac.session.disconnect()
    }

    func testHDRBeforeTheFirstDisplayGoesWithItsRequest() async throws {
        let mac = await ScriptedHighPerformanceMac()
        try await mac.session.connect()
        let sent = try await mac.session.setVirtualDisplayHDR(true)
        XCTAssertFalse(sent, "There is no display to send again yet")
        try await requestDisplay(mac.session)
        try await mac.runMediaGeneration()
        let requests = await mac.displayRequests(count: 1)
        XCTAssertEqual(requests, [Self.hdrRequest])
        await mac.session.disconnect()
    }

    /// A change that arrives while the Mac rebuilds the display waits, and only
    /// the last choice is sent.
    func testChangesWhileTheDisplayIsRebuiltSendOnlyTheLastChoice() async throws {
        let mac = try await connectedMac()
        try await mac.session.setVirtualDisplayHDR(true)
        var requests = await mac.displayRequests(count: 2)
        XCTAssertEqual(requests.count, 2)

        try await mac.session.setVirtualDisplayHDR(false)
        requests = await mac.displayRequests()
        XCTAssertEqual(requests.count, 2, "The HDR display is still on its way")

        try await mac.runMediaGeneration(hdr: true)
        requests = await mac.displayRequests(count: 3)
        XCTAssertEqual(requests.last, Self.sdrRequest)
        await mac.session.disconnect()
    }

    func testServerWithoutVirtualDisplaysGetsNoRequest() async throws {
        let mac = await ScriptedHighPerformanceMac(serverCommands: [])
        try await mac.session.connect()
        try await mac.runMediaGeneration()
        let sent = try await mac.session.setVirtualDisplayHDR(true)
        XCTAssertFalse(sent)
        let requests = await mac.displayRequests()
        XCTAssertEqual(requests, [])
        await mac.session.disconnect()
    }
}
