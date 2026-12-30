import XCTest
@testable import RFBTransport
@testable import rootshellVNC

@MainActor
final class VNCFileTransferControllerTests: XCTestCase {
    private typealias P = AppleFileTransferProtocol

    // MARK: - Drag-out

    func testTargetAppearsOnlyWhenTheMacAnnouncesAFileDrag() {
        let controller = VNCFileTransferController()
        controller.updateSupport(upload: true, download: true)
        controller.observePointer(buttonMask: 1, x: 100, y: 100)
        controller.observePointer(buttonMask: 1, x: 160, y: 100)
        XCTAssertTrue(controller.remoteDragInProgress)
        XCTAssertFalse(controller.showsDragOutTarget, "A window drag is not a file drag")

        controller.handle(reply(paths: ["/Users/x/Desktop/a.txt"]))
        XCTAssertTrue(controller.showsDragOutTarget)
        XCTAssertEqual(controller.remoteDraggedNames, ["a.txt"])

        controller.observePointer(buttonMask: 0, x: 160, y: 100)
        XCTAssertFalse(controller.showsDragOutTarget)
        XCTAssertTrue(controller.remoteDraggedNames.isEmpty)
        XCTAssertTrue(controller.transfers.isEmpty, "Released outside the target")
    }

    func testReleaseOverTargetDownloadsWhicheverHandleTheMacUses() {
        let controller = VNCFileTransferController()
        controller.updateSupport(upload: true, download: true)
        controller.dragOutTarget = CGRect(x: 0, y: 0, width: 200, height: 50)
        controller.observePointer(buttonMask: 1, x: 300, y: 300)
        controller.observePointer(buttonMask: 1, x: 100, y: 20)
        controller.handle(reply(paths: ["/Users/x/a.txt"], handle: 1))
        controller.observePointer(buttonMask: 1, x: 100, y: 21)
        XCTAssertTrue(controller.remoteDragOverTarget)
        controller.observePointer(buttonMask: 0, x: 100, y: 21)

        // The Mac answers with its own handle; empty replies are skipped.
        controller.handle(reply(paths: [], handle: 1))
        XCTAssertTrue(controller.transfers.isEmpty)
        controller.handle(reply(paths: ["/Users/x/a.txt"], handle: 1))
        XCTAssertEqual(controller.transfers.map(\.direction), [.download])
        XCTAssertEqual(controller.transfers.first?.name, "a.txt")

        // Only the first reply after a request starts a download.
        controller.handle(reply(paths: ["/Users/x/a.txt"], handle: 1))
        XCTAssertEqual(controller.transfers.count, 1)
        controller.remove(controller.transfers[0].id)
    }

    func testEitherWindowCanReceiveADropAndOnlyItHighlights() {
        for x: UInt16 in [100, 2980] {
            let controller = VNCFileTransferController()
            controller.updateSupport(upload: true, download: true)
            let first = VNCFileTransferController.DragOutTargetID.window(UUID())
            let second = VNCFileTransferController.DragOutTargetID.window(UUID())
            let rect = CGRect(x: 0, y: 0, width: 200, height: 50)
            controller.setDragOutTarget(rect, for: first)
            controller.setDragOutTarget(rect.offsetBy(dx: 2880, dy: 0), for: second)

            controller.observePointer(buttonMask: 1, x: 300, y: 300)
            controller.observePointer(buttonMask: 1, x: 100, y: 20)
            controller.handle(reply(paths: ["/Users/x/a.txt"]))
            XCTAssertEqual(controller.hoveredDragOutTarget, first)
            controller.observePointer(buttonMask: 1, x: 2980, y: 20)
            XCTAssertEqual(controller.hoveredDragOutTarget, second)

            // Use the release location even if the last move was in another window.
            controller.observePointer(buttonMask: 0, x: x, y: 20)
            XCTAssertFalse(controller.remoteDragOverTarget)
            controller.handle(reply(paths: ["/Users/x/a.txt"]))
            XCTAssertEqual(controller.transfers.map(\.direction), [.download])
            if let transfer = controller.transfers.first { controller.remove(transfer.id) }
        }
    }

    func testMovingAndRemovingATargetLeavesTheOtherWindowIntact() {
        let controller = VNCFileTransferController()
        controller.updateSupport(upload: true, download: true)
        let first = VNCFileTransferController.DragOutTargetID.window(UUID())
        let second = VNCFileTransferController.DragOutTargetID.window(UUID())
        let rect = CGRect(x: 0, y: 0, width: 200, height: 50)
        controller.setDragOutTarget(rect, for: first)
        controller.setDragOutTarget(rect.offsetBy(dx: 2880, dy: 0), for: second)
        controller.observePointer(buttonMask: 1, x: 300, y: 300)
        controller.observePointer(buttonMask: 1, x: 100, y: 20)
        controller.handle(reply(paths: ["/Users/x/a.txt"]))

        controller.setDragOutTarget(rect.offsetBy(dx: 300, dy: 0), for: first)
        XCTAssertFalse(controller.remoteDragOverTarget)
        controller.observePointer(buttonMask: 1, x: 400, y: 20)
        XCTAssertEqual(controller.hoveredDragOutTarget, first)
        controller.setDragOutTarget(nil, for: first)
        XCTAssertFalse(controller.remoteDragOverTarget)
        controller.observePointer(buttonMask: 1, x: 2980, y: 20)
        XCTAssertEqual(controller.hoveredDragOutTarget, second)
        controller.observePointer(buttonMask: 0, x: 400, y: 20)
        controller.handle(reply(paths: ["/Users/x/a.txt"]))
        XCTAssertTrue(controller.transfers.isEmpty)
    }

    // MARK: - Upload drag

    func testCancelledUploadDragLeavesNothingBehind() {
        let session = VNCSession()
        let controller = session.fileTransfers
        controller.updateSupport(upload: true, download: true)
        XCTAssertTrue(controller.beginUploadDrag(names: ["a.txt"], x: 10, y: 10))
        XCTAssertEqual(controller.transfers.first?.state, .dragging)
        XCTAssertFalse(controller.beginUploadDrag(names: ["b.txt"], x: 10, y: 10), "One drag at a time")
        controller.cancelUploadDrag()
        XCTAssertTrue(controller.transfers.isEmpty)
    }

    func testUploadRequestForAnotherDragIsIgnored() {
        let session = VNCSession()
        let controller = session.fileTransfers
        controller.updateSupport(upload: true, download: false)
        XCTAssertTrue(controller.beginUploadDrag(names: ["a.txt"], x: 10, y: 10))
        controller.dropUpload(itemProviders: [], x: 10, y: 10)
        controller.handle(P.UploadRequest(handle: 0, destinationPath: "/Users/x/Desktop"))
        XCTAssertNil(controller.transfers.first?.remoteFolder)
        controller.remove(controller.transfers[0].id)
    }

    // MARK: - Download writer

    func testWriterRecreatesTreePermissionsAndLinks() async throws {
        let folder = try temporaryFolder()
        let events = WriterEvents()
        let writer = DownloadWriter(folder: folder) { events.append($0) }
        writer.addSession(1)
        feed(writer, [
            .item(session: 1, .init(kind: .folder, name: "top", level: 0)),
            .item(session: 1, .init(kind: .file, name: "run.sh", level: 1, dataSize: 3, mode: 0o100755)),
            .fileData(session: 1, Data("ok\n".utf8)),
            .item(session: 1, .init(kind: .symbolicLink, name: "link", level: 1, symbolicLinkTarget: "run.sh")),
            .item(session: 1, .init(kind: .file, name: "empty", level: 1)),
            .end(session: 1, status: 0),
        ])
        let finished = try await events.finished()
        XCTAssertNil(finished.error)
        let top = try XCTUnwrap(finished.url)
        XCTAssertEqual(try String(contentsOf: top.appendingPathComponent("run.sh"), encoding: .utf8), "ok\n")
        let mode = try FileManager.default.attributesOfItem(
            atPath: top.appendingPathComponent("run.sh").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o755)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: top.appendingPathComponent("link").path),
            "run.sh")
        XCTAssertTrue(FileManager.default.fileExists(atPath: top.appendingPathComponent("empty").path))
    }

    /// A dangling link followed by a file of the same name must not write
    /// through the link.
    func testWriterNeverWritesThroughALink() async throws {
        let folder = try temporaryFolder()
        let events = WriterEvents()
        let writer = DownloadWriter(folder: folder) { events.append($0) }
        writer.addSession(1)
        feed(writer, [
            .item(session: 1, .init(kind: .folder, name: "top", level: 0)),
            .item(session: 1, .init(kind: .symbolicLink, name: "x", level: 1, symbolicLinkTarget: "escaped")),
            .item(session: 1, .init(kind: .file, name: "x", level: 1, dataSize: 4)),
            .fileData(session: 1, Data("evil".utf8)),
            .end(session: 1, status: 0),
        ])
        let finished = try await events.finished()
        let top = try XCTUnwrap(finished.url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: top.appendingPathComponent("escaped").path))
        XCTAssertEqual(try String(contentsOf: top.appendingPathComponent("x 2"), encoding: .utf8), "evil")
    }

    func testWriterKeepsLinksFromClimbingOutThroughOtherLinks() async throws {
        let folder = try temporaryFolder()
        let events = WriterEvents()
        let writer = DownloadWriter(folder: folder) { events.append($0) }
        writer.addSession(1)
        feed(writer, [
            .item(session: 1, .init(kind: .folder, name: "top", level: 0)),
            .item(session: 1, .init(kind: .folder, name: "sub", level: 1)),
            .item(session: 1, .init(kind: .symbolicLink, name: "here", level: 2, symbolicLinkTarget: ".")),
            .item(session: 1, .init(kind: .symbolicLink, name: "up", level: 2, symbolicLinkTarget: "../sibling")),
            .item(session: 1, .init(kind: .symbolicLink, name: "out", level: 2, symbolicLinkTarget: "here/../..")),
            .item(session: 1, .init(kind: .symbolicLink, name: "around", level: 2, symbolicLinkTarget: "here/..")),
            .end(session: 1, status: 0),
        ])
        let finished = try await events.finished()
        let sub = try XCTUnwrap(finished.url).appendingPathComponent("sub")
        let manager = FileManager.default
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: sub.appendingPathComponent("here").path), ".")
        XCTAssertEqual(try manager.destinationOfSymbolicLink(atPath: sub.appendingPathComponent("up").path), "../sibling")
        XCTAssertNil(try? manager.destinationOfSymbolicLink(atPath: sub.appendingPathComponent("out").path))
        XCTAssertNil(try? manager.destinationOfSymbolicLink(atPath: sub.appendingPathComponent("around").path))
        XCTAssertNotNil(finished.error)
    }

    /// A file promise moves the folder to whatever name Finder gives it, so
    /// a link must not find its way back in by the name it was staged under.
    func testWriterKeepsLinksInsideAFolderSavedUnderAnotherName() async throws {
        let events = WriterEvents()
        let writer = DownloadWriter(folder: try temporaryFolder()) { events.append($0) }
        writer.addSession(1)
        feed(writer, [
            .item(session: 1, .init(kind: .folder, name: "top", level: 0)),
            .item(session: 1, .init(kind: .folder, name: "sub", level: 1)),
            .item(session: 1, .init(
                kind: .symbolicLink, name: "back", level: 2, symbolicLinkTarget: "../../top/secret")),
            .item(session: 1, .init(kind: .symbolicLink, name: "self", level: 1, symbolicLinkTarget: "../top")),
            .end(session: 1, status: 0),
        ])
        let finished = try await events.finished()
        let staged = try XCTUnwrap(finished.url)

        // Saved as "renamed", next to a "top" that is not part of the download.
        let manager = FileManager.default
        let destination = try temporaryFolder()
        let sibling = destination.appendingPathComponent("top")
        try manager.createDirectory(at: sibling, withIntermediateDirectories: false)
        try Data("private".utf8).write(to: sibling.appendingPathComponent("secret"))
        let saved = destination.appendingPathComponent("renamed")
        try manager.moveItem(at: staged, to: saved)

        // fileExists follows links: neither may lead into the sibling.
        let back = saved.appendingPathComponent("sub/back").path
        let own = saved.appendingPathComponent("self").path
        XCTAssertFalse(manager.fileExists(atPath: back))
        XCTAssertFalse(manager.fileExists(atPath: own))
        XCTAssertNil(try? manager.destinationOfSymbolicLink(atPath: back))
        XCTAssertNil(try? manager.destinationOfSymbolicLink(atPath: own))
        XCTAssertNotNil(finished.error)
    }

    func testOnlyLeadingStepsUpAreTakenInALink() {
        let top = URL(fileURLWithPath: "/tmp/download/top", isDirectory: true)
        let sub = top.appendingPathComponent("sub", isDirectory: true)
        let safe = { (target: String, parent: URL) in
            DownloadWriter.isSafeLinkTarget(target, in: parent, within: top)
        }
        XCTAssertTrue(safe("file", sub))
        XCTAssertTrue(safe("./file", sub))
        XCTAssertTrue(safe("../other/file", sub))
        XCTAssertTrue(safe("..", sub))
        XCTAssertFalse(safe("../..", sub))
        XCTAssertFalse(safe("../../top/file", sub), "Back in by a name the saved folder may not keep")
        XCTAssertFalse(safe("../top", top))
        XCTAssertFalse(safe("file", top.deletingLastPathComponent()), "A link beside the folder")
        XCTAssertFalse(safe("d/..", top))
        XCTAssertFalse(safe("a/../b", sub))
        XCTAssertFalse(safe("/etc/hosts", sub))
        XCTAssertFalse(safe("", sub))
        XCTAssertFalse(safe("d/../\u{0301}x", sub), "A slash hidden inside a character")
    }

    func testWriterReportsMacErrors() async throws {
        let events = WriterEvents()
        let writer = DownloadWriter(folder: try temporaryFolder()) { events.append($0) }
        writer.addSession(1)
        feed(writer, [.end(session: 1, status: 0xffff_ffd5)])
        let finished = try await events.finished()
        XCTAssertNil(finished.url)
        XCTAssertNotNil(finished.error)
    }

    /// Sizes come from the server: absurd ones must saturate, not trap, both
    /// while sessions run together and once they have finished.
    func testWriterSaturatesTotalsClaimedByTheMac() async throws {
        let events = WriterEvents()
        let writer = DownloadWriter(folder: try temporaryFolder()) { events.append($0) }
        let sessions: [UInt32] = [1, 2]
        let summary = P.Summary(totalBytes: .max, fileCount: 1, folderCount: 0)
        for session in sessions { writer.addSession(session) }
        feed(writer, sessions.map { .summary(session: $0, summary) })
        for session in sessions {
            feed(writer, [
                .item(session: session, .init(kind: .file, name: "\(session).txt", level: 0, dataSize: 3)),
                .fileData(session: session, Data("ok\n".utf8)),
                .end(session: session, status: 0),
            ])
        }
        let progress = try await events.progress(written: 6)
        XCTAssertEqual(progress.total, .max)
    }

    // MARK: - Helpers

    private func reply(paths: [String], handle: UInt32 = 1) -> P.DragOutReply {
        P.DragOutReply(handle: handle, paths: paths, dragImagePNG: nil)
    }

    private func feed(_ writer: DownloadWriter, _ messages: [P.ServerMessage]) {
        for message in messages { writer.handle(message) {} }
    }

    private func temporaryFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rootshell-transfer-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }
}

@MainActor
private final class WriterEvents {
    private var events: [DownloadWriter.Event] = []

    func append(_ event: DownloadWriter.Event) { events.append(event) }

    func progress(written expected: Int64) async throws -> (total: Int64, written: Int64) {
        for _ in 0..<200 {
            for event in events {
                if case .progress(let total, let written) = event, written == expected {
                    return (total, written)
                }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        struct Timeout: Error {}
        XCTFail("Writer never reported \(expected) bytes")
        throw Timeout()
    }

    func finished() async throws -> (url: URL?, error: String?) {
        for _ in 0..<200 {
            for event in events {
                if case .finished(_, let url, let error) = event { return (url, error) }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        struct Timeout: Error {}
        XCTFail("Writer never finished")
        throw Timeout()
    }
}
