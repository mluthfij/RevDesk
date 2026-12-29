import Foundation
import XCTest
@testable import RevDeskCore
@testable import RevDeskHostLib

/// Drives RemoteAccessService the way a tablet does: frames in, frames out, a real login shell in a pty.
final class RemoteAccessServiceTests: XCTestCase {
    private var root: URL!
    private var service: RemoteAccessService!
    private let lock = NSLock()
    private var frames: [ControlFrame] = []
    private static let theme = TerminalTheme(colors: ["background": "#15191F", "foreground": "#DCDCDC"])

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("revdesk-service-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Docs"), withIntermediateDirectories: true)
        service = RemoteAccessService(root: root, theme: { Self.theme })
    }

    override func tearDownWithError() throws {
        service.stop()
        try? FileManager.default.removeItem(at: root)
    }

    private func start(deviceId: String? = "tablet-1", allowed: Bool = true) {
        service.sessionStarted(deviceId: deviceId, allowed: allowed) { [weak self] frame in
            guard let self else { return }
            self.lock.lock()
            self.frames.append(frame)
            self.lock.unlock()
        }
    }

    /// Takes the first received frame that matches, waiting up to `timeout`.
    private func take(_ timeout: TimeInterval = 5, _ match: (ControlFrame) -> Bool) -> ControlFrame? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            if let i = frames.firstIndex(where: match) {
                let frame = frames.remove(at: i)
                lock.unlock()
                return frame
            }
            lock.unlock()
            Thread.sleep(forTimeInterval: 0.01)
        }
        return nil
    }

    private func request(_ id: UInt32, _ json: [String: Any]) -> RemoteFileResponse? {
        service.handle(ControlFrame(type: .fileRequest, payload: RemoteFileRequest(requestId: id, json: json).encode()))
        guard let frame = take(5, { $0.type == .fileResponse && (try? RemoteFileResponse.decode($0.payload))?.requestId == id })
        else { return nil }
        return try? RemoteFileResponse.decode(frame.payload)
    }

    func testRefusedUnlessPairedAndSwitchedOn() throws {
        start(deviceId: nil, allowed: true)
        let status = try RemoteStatusPayload.decode(XCTUnwrap(take { $0.type == .remoteStatus }).payload)
        XCTAssertFalse(status.allowed)
        XCTAssertEqual(status.reason, "This feature is available to paired tablets only.")
        XCTAssertEqual(request(1, ["op": "list", "path": ""])?.ok, false)

        XCTAssertEqual(status.theme, Self.theme, "the Mac's terminal colours go out with every status")

        start(deviceId: "tablet-1", allowed: false)
        XCTAssertFalse(try RemoteStatusPayload.decode(XCTUnwrap(take { $0.type == .remoteStatus }).payload).allowed)
        service.handle(ControlFrame(type: .terminalControl,
                                    payload: TerminalControlPayload(terminalId: 0, op: .open, a: 80, b: 24).encode()))
        let refused = try TerminalControlPayload.decode(XCTUnwrap(take { $0.type == .terminalControl }).payload)
        XCTAssertEqual(refused.op, .refused)
    }

    func testUploadThenDownloadTheSameBytes() throws {
        start()
        XCTAssertTrue(try RemoteStatusPayload.decode(XCTUnwrap(take { $0.type == .remoteStatus }).payload).allowed)
        var bytes = [UInt8](repeating: 0, count: 200_000)
        for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7) }
        let body = Data(bytes)

        let started = try XCTUnwrap(request(2, ["op": "upload", "path": "Docs", "name": "data.bin", "size": body.count]))
        XCTAssertTrue(started.ok)
        let transfer = try XCTUnwrap((started.json["transfer"] as? NSNumber)?.uint32Value)
        var offset = 0
        while offset < body.count {
            let end = min(offset + FileChunkPayload.maxData, body.count)
            service.handle(ControlFrame(type: .fileChunk, payload: FileChunkPayload(
                transferId: transfer, offset: UInt64(offset), last: end == body.count,
                data: body.subdata(in: offset..<end)).encode()))
            offset = end
        }
        let done = try XCTUnwrap(take { $0.type == .fileResponse && (try? RemoteFileResponse.decode($0.payload))?.requestId == 2 })
        let uploaded = try RemoteFileResponse.decode(done.payload)
        XCTAssertEqual(uploaded.json["event"] as? String, "uploaded")
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Docs/data.bin")), body)
        // No half-written temp file is left behind.
        let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Docs").path)
        XCTAssertEqual(names, ["data.bin"])

        // A second upload with the same name does not overwrite.
        let again = try XCTUnwrap(request(3, ["op": "upload", "path": "Docs", "name": "data.bin", "size": 0]))
        XCTAssertEqual(again.json["name"] as? String, "data 2.bin")

        let download = try XCTUnwrap(request(4, ["op": "download", "path": "Docs/data.bin"]))
        XCTAssertTrue(download.ok)
        XCTAssertEqual((download.json["size"] as? NSNumber)?.intValue, body.count)
        let id = try XCTUnwrap((download.json["transfer"] as? NSNumber)?.uint32Value)
        var received = Data()
        var last = false
        while !last {
            let frame = try XCTUnwrap(take { $0.type == .fileChunk })
            let chunk = try FileChunkPayload.decode(frame.payload)
            XCTAssertEqual(chunk.transferId, id)
            XCTAssertEqual(chunk.offset, UInt64(received.count))
            received.append(chunk.data)
            last = chunk.isLast
            // Ack every chunk, as the tablet does once it is on disk.
            service.handle(ControlFrame(type: .fileAck,
                                        payload: FileAckPayload(transferId: id, stored: UInt64(received.count)).encode()))
        }
        XCTAssertEqual(received, body)
    }

    func testListAndRefuseEscapes() throws {
        start()
        _ = take { $0.type == .remoteStatus }
        XCTAssertEqual(request(5, ["op": "mkdir", "path": "", "name": "New Folder"])?.json["path"] as? String, "New Folder")
        let list = try XCTUnwrap(request(6, ["op": "list", "path": ""]))
        let names = (list.json["entries"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        XCTAssertEqual(names, ["Docs", "New Folder"])
        XCTAssertEqual(request(7, ["op": "list", "path": "../"])?.ok, false)
        XCTAssertEqual(request(8, ["op": "download", "path": "/etc/hosts"])?.ok, false)
    }

    func testLoginShellInAPty() throws {
        start()
        _ = take { $0.type == .remoteStatus }
        service.handle(ControlFrame(type: .terminalControl,
                                    payload: TerminalControlPayload(terminalId: 0, op: .open, a: 100, b: 30).encode()))
        let opened = try TerminalControlPayload.decode(XCTUnwrap(take { $0.type == .terminalControl }).payload)
        XCTAssertEqual(opened.op, .opened)
        let id = opened.terminalId
        XCTAssertNotEqual(id, 0)

        func type(_ text: String) {
            service.handle(ControlFrame(type: .terminalData,
                                        payload: TerminalDataPayload(terminalId: id, data: Data(text.utf8)).encode()))
        }
        var output = ""
        func waitFor(_ needle: String) -> Bool {
            let deadline = Date().addingTimeInterval(10)
            while Date() < deadline {
                if let frame = take(0.2, { $0.type == .terminalData }),
                   let data = try? TerminalDataPayload.decode(frame.payload) {
                    output += String(decoding: data.data, as: UTF8.self)
                    if output.contains(needle) { return true }
                }
            }
            return false
        }
        // The shell starts in the home folder (the root here is a temp folder, HOME is the real one),
        // with the terminal size and a clean environment.
        type("stty size; echo \"T=$TERM P=$TERM_PROGRAM S=${REVDESK_SECRET:-none}\"; echo $((40+2))xyz\r")
        XCTAssertTrue(waitFor("42xyz"), output)
        XCTAssertTrue(output.contains("30 100"), output)
        XCTAssertTrue(output.contains("T=xterm-256color P=RevDesk S=none"), output)

        service.handle(ControlFrame(type: .terminalControl,
                                    payload: TerminalControlPayload(terminalId: id, op: .resize, a: 120, b: 40).encode()))
        output = ""
        type("stty size\r")
        XCTAssertTrue(waitFor("40 120"), output)

        type("exit 3\r")
        let exited = try TerminalControlPayload.decode(XCTUnwrap(take(10) {
            $0.type == .terminalControl && (try? TerminalControlPayload.decode($0.payload))?.op == .exited
        }).payload)
        XCTAssertEqual(exited.terminalId, id)
        XCTAssertEqual(exited.a, 3)
    }

    func testANewShellClosesTheOnesTheTabletLeftBehind() throws {
        start()
        _ = take { $0.type == .remoteStatus }
        func open() throws -> UInt16 {
            service.handle(ControlFrame(type: .terminalControl,
                                        payload: TerminalControlPayload(terminalId: 0, op: .open, a: 80, b: 24).encode()))
            let opened = try TerminalControlPayload.decode(XCTUnwrap(take { $0.type == .terminalControl }).payload)
            XCTAssertEqual(opened.op, .opened)
            return opened.terminalId
        }
        let first = try open()
        for _ in 0..<5 { _ = try open() }  // more than the old limit of four
        // The first shell is gone: asking for it again starts a fresh one instead of re-attaching.
        service.handle(ControlFrame(type: .terminalControl,
                                    payload: TerminalControlPayload(terminalId: first, op: .open, a: 80, b: 24).encode()))
        let again = try TerminalControlPayload.decode(XCTUnwrap(take { $0.type == .terminalControl }).payload)
        XCTAssertEqual(again.op, .opened)
        XCTAssertNotEqual(again.terminalId, first)
        XCTAssertNotEqual(again.a, 1)
    }

    private func control(_ payload: TerminalControlPayload) {
        service.handle(ControlFrame(type: .terminalControl, payload: payload.encode()))
    }

    private func nextControl() throws -> TerminalControlPayload {
        try TerminalControlPayload.decode(XCTUnwrap(take { $0.type == .terminalControl }).payload)
    }

    /// Opens a shell the way a tablet with windows and split panes does (the others stay).
    private func openKeepingOthers(_ id: UInt16 = 0) throws -> TerminalControlPayload {
        control(TerminalControlPayload(terminalId: id, op: .open, a: 80, b: 24, flags: TerminalControlPayload.keepOthers))
        return try nextControl()
    }

    func testATabletWithSplitPanesHoldsSeveralShells() throws {
        start()
        let status = try RemoteStatusPayload.decode(XCTUnwrap(take { $0.type == .remoteStatus }).payload)
        XCTAssertEqual(status.maxTerminals, RemoteAccessService.maxTerminals)
        let first = try openKeepingOthers()
        let second = try openKeepingOthers()
        let third = try openKeepingOthers()
        XCTAssertEqual([first.op, second.op, third.op], [.opened, .opened, .opened])
        XCTAssertEqual(Set([first.terminalId, second.terminalId, third.terminalId]).count, 3)

        // All three are still running: each re-attaches.
        for shell in [first, second, third] {
            let again = try openKeepingOthers(shell.terminalId)
            XCTAssertEqual(again.terminalId, shell.terminalId)
            XCTAssertEqual(again.a, 1, "re-attached to #\(shell.terminalId)")
        }

        // The tablet holds only the second now: the Mac ends the other two, quietly.
        control(.keep([second.terminalId]))
        Thread.sleep(forTimeInterval: 0.3)
        let kept = try openKeepingOthers(second.terminalId)
        XCTAssertEqual(kept.a, 1, "the shell the tablet holds stays")
        let gone = try openKeepingOthers(first.terminalId)
        XCTAssertEqual(gone.op, .opened)
        XCTAssertNotEqual(gone.terminalId, first.terminalId, "an ended shell comes back as a new one")
        XCTAssertNotEqual(gone.a, 1)
        lock.lock()
        let exitedSent = frames.contains { ($0.type == .terminalControl) && (try? TerminalControlPayload.decode($0.payload))?.op == .exited }
        lock.unlock()
        XCTAssertFalse(exitedSent, "shells ended by keep are not reported back")
    }

    func testSplitShellsStopAtTheLimit() throws {
        start()
        _ = take { $0.type == .remoteStatus }
        for _ in 0..<RemoteAccessService.maxTerminals {
            XCTAssertEqual(try openKeepingOthers().op, .opened)
        }
        XCTAssertEqual(try openKeepingOthers().op, .refused)
        // Closing one makes room again.
        control(.keep([]))
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(try openKeepingOthers().op, .opened)
    }

    func testShellSurvivesADroppedConnectionAndReplays() throws {
        start()
        _ = take { $0.type == .remoteStatus }
        service.handle(ControlFrame(type: .terminalControl,
                                    payload: TerminalControlPayload(terminalId: 0, op: .open, a: 80, b: 24).encode()))
        let id = try TerminalControlPayload.decode(XCTUnwrap(take { $0.type == .terminalControl }).payload).terminalId
        service.handle(ControlFrame(type: .terminalData,
                                    payload: TerminalDataPayload(terminalId: id, data: Data("echo before-drop\r".utf8)).encode()))
        Thread.sleep(forTimeInterval: 1)
        service.sessionEnded()
        lock.lock(); frames.removeAll(); lock.unlock()

        start()
        _ = take { $0.type == .remoteStatus }
        service.handle(ControlFrame(type: .terminalControl,
                                    payload: TerminalControlPayload(terminalId: id, op: .open, a: 80, b: 24).encode()))
        let reopened = try TerminalControlPayload.decode(XCTUnwrap(take { $0.type == .terminalControl }).payload)
        XCTAssertEqual(reopened.op, .opened)
        XCTAssertEqual(reopened.terminalId, id)
        XCTAssertEqual(reopened.a, 1, "reattached")
        var replay = ""
        while let frame = take(1, { $0.type == .terminalData }) {
            replay += String(decoding: try TerminalDataPayload.decode(frame.payload).data, as: UTF8.self)
        }
        XCTAssertTrue(replay.contains("before-drop"), replay)
    }
}
