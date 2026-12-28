import XCTest
@testable import RevDeskCore

final class RemoteProtocolTests: XCTestCase {
    func testStatusRoundTrip() throws {
        let status = RemoteStatusPayload(allowed: true, user: "fm", computer: "Upi", reason: "")
        XCTAssertEqual(try RemoteStatusPayload.decode(status.encode()), status)
        let refused = RemoteStatusPayload(allowed: false, reason: "Nyalakan switch")
        XCTAssertEqual(try RemoteStatusPayload.decode(refused.encode()).reason, "Nyalakan switch")
        XCTAssertEqual(try RemoteStatusPayload.decode(refused.encode()).maxTerminals, 0, "absent: one shell")
        let split = RemoteStatusPayload(allowed: true, user: "fm", computer: "Upi", maxTerminals: 16)
        XCTAssertEqual(try RemoteStatusPayload.decode(split.encode()), split)
        XCTAssertTrue(String(decoding: split.encode().dropFirst(), as: UTF8.self).contains("\"terminals\":16"))
        XCTAssertNil(try RemoteStatusPayload.decode(split.encode()).theme, "absent: the tablet keeps its colours")
        let themed = RemoteStatusPayload(allowed: true, maxTerminals: 16,
                                         theme: TerminalTheme(colors: ["background": "#15191F", "color2": "#00C200"]))
        XCTAssertEqual(try RemoteStatusPayload.decode(themed.encode()), themed)
        XCTAssertTrue(String(decoding: themed.encode().dropFirst(), as: UTF8.self)
            .contains("\"theme\":{\"background\":\"#15191F\",\"color2\":\"#00C200\"}"))
    }

    func testFileRequestAndResponse() throws {
        let request = RemoteFileRequest(requestId: 7, json: ["op": "list", "path": "Documents"])
        let wire = request.encode()
        XCTAssertEqual(Array(wire.prefix(4)), [0, 0, 0, 7])
        let decoded = try RemoteFileRequest.decode(wire)
        XCTAssertEqual(decoded.requestId, 7)
        XCTAssertEqual(decoded.op, "list")
        XCTAssertEqual(decoded.json["path"] as? String, "Documents")
        XCTAssertThrowsError(try RemoteFileRequest.decode(Data([0, 0, 0, 1]) + Data("not json".utf8)))

        let failure = RemoteFileResponse.failure(9, "Tidak ditemukan")
        let back = try RemoteFileResponse.decode(failure.encode())
        XCTAssertEqual(back.requestId, 9)
        XCTAssertFalse(back.ok)
        XCTAssertEqual(back.json["error"] as? String, "Tidak ditemukan")
    }

    func testChunkAckAndWindow() throws {
        let chunk = FileChunkPayload(transferId: 3, offset: 49_152, last: true, data: Data([1, 2, 3]))
        let wire = chunk.encode()
        XCTAssertEqual(wire.count, FileChunkPayload.headerSize + 3)
        XCTAssertEqual(try FileChunkPayload.decode(wire), chunk)
        XCTAssertTrue(try FileChunkPayload.decode(wire).isLast)
        XCTAssertThrowsError(try FileChunkPayload.decode(FileChunkPayload(
            transferId: 1, offset: 0, last: false, data: Data(count: FileChunkPayload.maxData + 1)).encode()))
        XCTAssertLessThanOrEqual(FileChunkPayload.headerSize + FileChunkPayload.maxData, ProtocolConstants.maxTcpPayload)

        let ack = FileAckPayload(transferId: 3, stored: 1 << 33)
        XCTAssertEqual(try FileAckPayload.decode(ack.encode()), ack)

        let window = UInt64(FileTransferWindow.maxInFlight * FileChunkPayload.maxData)
        XCTAssertTrue(FileTransferWindow.hasRoom(sent: 0, acked: 0))
        XCTAssertFalse(FileTransferWindow.hasRoom(sent: window, acked: 0))
        XCTAssertTrue(FileTransferWindow.hasRoom(sent: window, acked: 1))
    }

    func testTerminalPayloads() throws {
        let data = TerminalDataPayload(terminalId: 2, data: Data("ls\r".utf8))
        XCTAssertEqual(try TerminalDataPayload.decode(data.encode()), data)
        let open = TerminalControlPayload(terminalId: 0, op: .open, a: 100, b: 30)
        XCTAssertEqual(open.encode(), Data([0, 0, 1, 0, 100, 0, 30]))
        XCTAssertEqual(try TerminalControlPayload.decode(open.encode()), open)
        XCTAssertThrowsError(try TerminalControlPayload.decode(Data([0, 1, 99, 0, 0, 0, 0])))

        // A tablet with split panes flags its opens; the flag is one trailing byte, which older hosts skip.
        let keepOthers = TerminalControlPayload(terminalId: 0, op: .open, a: 100, b: 30, flags: TerminalControlPayload.keepOthers)
        XCTAssertEqual(keepOthers.encode(), Data([0, 0, 1, 0, 100, 0, 30, 1]))
        XCTAssertEqual(try TerminalControlPayload.decode(keepOthers.encode()), keepOthers)
        XCTAssertEqual(try TerminalControlPayload.decode(open.encode()).flags, 0)

        let keep = TerminalControlPayload.keep([3, 0x0102])
        XCTAssertEqual(keep.encode(), Data([0, 0, 7, 0, 2, 0, 0, 0, 3, 1, 2]))
        XCTAssertEqual(try TerminalControlPayload.decode(keep.encode()), keep)
        XCTAssertEqual(try TerminalControlPayload.decode(TerminalControlPayload.keep([]).encode()).ids, [])
        XCTAssertThrowsError(try TerminalControlPayload.decode(Data([0, 0, 7, 0, 2, 0, 0, 0, 3])), "ids cut short")
        XCTAssertThrowsError(try TerminalControlPayload.decode(Data([0, 0, 7, 0xFF, 0xFF, 0, 0])), "too many ids")
    }
}

final class RemoteFilesTests: XCTestCase {
    private var root: URL!
    private var outside: URL!
    private var trashed: [String] = []
    private var files: RemoteFiles!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("revdesk-remote-\(UUID().uuidString)")
        root = base.appendingPathComponent("home")
        outside = base.appendingPathComponent("secret")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Documents/Deep"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: root.appendingPathComponent("Documents/a.txt"))
        try Data("x".utf8).write(to: root.appendingPathComponent(".hidden"))
        try Data("s".utf8).write(to: outside.appendingPathComponent("key"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("escape"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("docs"),
                                                   withDestinationURL: root.appendingPathComponent("Documents"))
        trashed = []
        files = RemoteFiles(root: root) { [unowned self] url in
            self.trashed.append(url.lastPathComponent)
            try FileManager.default.removeItem(at: url)
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root.deletingLastPathComponent())
    }

    func testListSortsFoldersFirstAndHidesDotFiles() throws {
        let listing = try files.list("", showHidden: false)
        let names = (listing["entries"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
        // The link out of the root is left out; the one inside counts as a folder.
        XCTAssertEqual(names, ["docs", "Documents"])
        let all = try files.list("", showHidden: true)
        XCTAssertTrue(((all["entries"] as? [[String: Any]]) ?? []).contains { $0["name"] as? String == ".hidden" })
        let docs = try files.list("Documents", showHidden: false)
        XCTAssertEqual(docs["path"] as? String, "Documents")
        let entries = docs["entries"] as? [[String: Any]] ?? []
        XCTAssertEqual(entries.map { $0["name"] as? String }, ["Deep", "a.txt"])
        XCTAssertEqual(entries[1]["size"] as? Int64, 2)
        XCTAssertEqual(entries[0]["dir"] as? Bool, true)
    }

    func testBigFolderComesInPagesThatFitAFrame() throws {
        let big = root.appendingPathComponent("Big")
        try FileManager.default.createDirectory(at: big, withIntermediateDirectories: false)
        for i in 0..<3_000 {
            FileManager.default.createFile(atPath: big.appendingPathComponent(String(format: "file-%04d-with-a-longer-name.txt", i)).path,
                                           contents: nil)
        }
        var names: [String] = []
        var from = 0
        var pages = 0
        while true {
            let page = try files.list("Big", showHidden: false, from: from)
            let wire = RemoteFileResponse(requestId: 1, ok: true, json: page).encode()
            XCTAssertLessThan(wire.count, ProtocolConstants.maxTcpPayload)
            XCTAssertEqual(page["total"] as? Int, 3_000)
            names += (page["entries"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
            pages += 1
            guard let next = page["next"] as? Int else { break }
            from = next
        }
        XCTAssertGreaterThan(pages, 1)
        XCTAssertEqual(names.count, 3_000)
        XCTAssertEqual(names.first, "file-0000-with-a-longer-name.txt")
        XCTAssertEqual(names.last, "file-2999-with-a-longer-name.txt")
    }

    func testRefusesEverythingOutsideTheRoot() {
        for bad in ["..", "../secret", "Documents/../../secret", "escape", "escape/key", "./Documents", "a\0b"] {
            XCTAssertThrowsError(try files.resolve(bad), bad)
        }
        XCTAssertThrowsError(try files.list("escape", showHidden: false))
        XCTAssertThrowsError(try files.fileForDownload("escape/key"))
        XCTAssertThrowsError(try files.rename("escape", to: "x"))
        XCTAssertThrowsError(try files.moveToTrash(["escape/key"]))
        XCTAssertThrowsError(try files.moveToTrash([""]))
        XCTAssertNoThrow(try files.resolve("docs/a.txt"))
    }

    func testMakeFolderRenameAndTrash() throws {
        XCTAssertEqual(try files.makeFolder(in: "Documents", name: " Proyek "), "Documents/Proyek")
        XCTAssertThrowsError(try files.makeFolder(in: "Documents", name: "Proyek"))
        XCTAssertThrowsError(try files.makeFolder(in: "Documents", name: "a/b"))
        XCTAssertThrowsError(try files.makeFolder(in: "Documents", name: ".."))
        XCTAssertEqual(try files.rename("Documents/a.txt", to: "b.txt"), "Documents/b.txt")
        XCTAssertEqual(try files.rename("Documents/b.txt", to: "B.txt"), "Documents/B.txt")
        XCTAssertThrowsError(try files.rename("Documents/B.txt", to: "Proyek"))
        XCTAssertEqual(try files.moveToTrash(["Documents/B.txt", "Documents/Proyek"]), 2)
        XCTAssertEqual(trashed, ["B.txt", "Proyek"])
    }

    func testDownloadAndUploadTargets() throws {
        let file = try files.fileForDownload("Documents/a.txt")
        XCTAssertEqual(file.size, 2)
        XCTAssertThrowsError(try files.fileForDownload("Documents"))
        XCTAssertEqual(try files.uploadTarget(in: "Documents", name: "new.txt").lastPathComponent, "new.txt")
        XCTAssertEqual(try files.uploadTarget(in: "Documents", name: "a.txt").lastPathComponent, "a 2.txt")
        try Data().write(to: root.appendingPathComponent("Documents/a 2.txt"))
        XCTAssertEqual(try files.uploadTarget(in: "Documents", name: "a.txt").lastPathComponent, "a 3.txt")
        XCTAssertEqual(try files.uploadTarget(in: "", name: "Documents").lastPathComponent, "Documents 2")
        XCTAssertThrowsError(try files.uploadTarget(in: "escape", name: "x"))
        XCTAssertThrowsError(try files.uploadTarget(in: "Documents/a.txt", name: "x"))
    }
}
