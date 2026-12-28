import Foundation
import RevDeskCore

/// The Mac side of the tablet's "File & Terminal" page: file operations in the home folder,
/// downloads and uploads with acknowledged windows, and login shells in pseudo-terminals.
///
/// It serves a session only while `allowed` (the Mac's "Izinkan file & terminal" switch is on and
/// the tablet is a remembered device). Terminals outlive a dropped connection for a while, so a
/// tablet that reconnects (Wi-Fi, Cloudflare) finds its shell again; they end when the switch goes
/// off, another tablet connects, or after `detachedLifetime`.
///
/// All state lives on `queue`; the public methods may be called from any thread.
final class RemoteAccessService {
    private let queue = DispatchQueue(label: "revdesk.remote", qos: .userInitiated)
    private let files: RemoteFiles
    /// Delivers a frame to the current tablet; nil while none is connected.
    private var sender: ((ControlFrame) -> Void)?
    private var deviceId: String?
    private var allowed = false

    private var nextTransferId: UInt32 = 1
    private var downloads: [UInt32: Download] = [:]
    private var uploads: [UInt32: Upload] = [:]

    private var terminals: [UInt16: RemoteTerminal] = [:]
    /// Hung up on, kept until the shell has exited so it is reaped (no zombie) and SIGKILLed if needed.
    private var closing: [UInt16: RemoteTerminal] = [:]
    private var terminalOwner: String?
    private var nextTerminalId: UInt16 = 1
    private var detachedSince: Date?
    private static let detachedLifetime: TimeInterval = 10 * 60
    /// Shells one tablet may hold at once: its windows and split panes together.
    static let maxTerminals = 16

    private final class Download {
        let id: UInt32
        let name: String
        let handle: FileHandle
        let size: UInt64
        var sent: UInt64 = 0
        var acked: UInt64 = 0
        var finished = false
        init(id: UInt32, name: String, handle: FileHandle, size: UInt64) {
            self.id = id
            self.name = name
            self.handle = handle
            self.size = size
        }
    }

    private final class Upload {
        let id: UInt32
        let requestId: UInt32
        let temp: URL
        let target: URL
        let handle: FileHandle
        let size: UInt64
        var received: UInt64 = 0
        init(id: UInt32, requestId: UInt32, temp: URL, target: URL, handle: FileHandle, size: UInt64) {
            self.id = id
            self.requestId = requestId
            self.temp = temp
            self.target = target
            self.handle = handle
            self.size = size
        }
    }

    /// The Mac's terminal colours, read each time the status goes out (iTerm2's by default).
    private let theme: () -> TerminalTheme?

    init(root: URL, theme: @escaping () -> TerminalTheme? = ITermTheme.current) {
        files = RemoteFiles(root: root)
        self.theme = theme
    }

    // MARK: - Session

    /// A tablet that can show the page connected. `allowed` decides whether it is served.
    func sessionStarted(deviceId: String?, allowed: Bool, send: @escaping (ControlFrame) -> Void) {
        queue.async { [self] in
            cancelTransfers()
            sender = send
            self.deviceId = deviceId
            if let owner = terminalOwner, owner != deviceId { closeTerminals(reason: "tablet lain tersambung") }
            setAllowedLocked(allowed)
        }
    }

    func sessionEnded() {
        queue.async { [self] in
            cancelTransfers()
            sender = nil
            deviceId = nil
            guard !terminals.isEmpty else { return }
            detachedSince = Date()
            let since = detachedSince
            queue.asyncAfter(deadline: .now() + Self.detachedLifetime) { [weak self] in
                guard let self, self.sender == nil, self.detachedSince == since else { return }
                self.closeTerminals(reason: "tablet tidak kembali dalam 10 menit")
            }
        }
    }

    /// The Mac's switch changed (or the session's eligibility did).
    func setAllowed(_ allowed: Bool) {
        queue.async { [self] in setAllowedLocked(allowed) }
    }

    func stop() {
        queue.sync {
            cancelTransfers()
            closeTerminals(reason: "host berhenti")
            sender = nil
        }
    }

    private func setAllowedLocked(_ value: Bool) {
        let was = allowed
        allowed = value && deviceId != nil
        if was && !allowed {
            cancelTransfers()
            closeTerminals(reason: "akses dimatikan di Mac")
        }
        sendStatus()
    }

    private func sendStatus() {
        let reason: String
        if allowed {
            reason = ""
        } else if deviceId == nil {
            reason = "Hanya untuk tablet yang tersimpan di Mac (pairing)."
        } else {
            reason = "Nyalakan \"Izinkan file & terminal dari tablet\" di menu RevDesk di Mac."
        }
        let status = RemoteStatusPayload(allowed: allowed, user: NSUserName(),
                                         computer: Host.current().localizedName ?? "Mac", reason: reason,
                                         maxTerminals: Self.maxTerminals, theme: theme())
        send(ControlFrame(type: .remoteStatus, payload: status.encode()))
    }

    private func send(_ frame: ControlFrame) { sender?(frame) }

    // MARK: - Incoming

    func handle(_ frame: ControlFrame) {
        queue.async { [self] in
            do {
                switch frame.type {
                case .fileRequest: try handleRequest(RemoteFileRequest.decode(frame.payload))
                case .fileAck: try handleAck(FileAckPayload.decode(frame.payload))
                case .fileChunk: try handleChunk(FileChunkPayload.decode(frame.payload))
                case .terminalControl: try handleTerminalControl(TerminalControlPayload.decode(frame.payload))
                case .terminalData: try handleTerminalData(TerminalDataPayload.decode(frame.payload))
                default: break
                }
            } catch {
                Log.warn("Pesan file/terminal dari tablet tidak sah: \(error)")
            }
        }
    }

    private func respond(_ response: RemoteFileResponse) {
        send(ControlFrame(type: .fileResponse, payload: response.encode()))
    }

    private func handleRequest(_ request: RemoteFileRequest) {
        let id = request.requestId
        guard allowed else { return respond(.failure(id, "Akses file belum diizinkan di Mac.")) }
        let json = request.json
        let path = json["path"] as? String ?? ""
        do {
            switch request.op {
            case "list":
                respond(RemoteFileResponse(requestId: id, ok: true,
                                           json: try files.list(path, showHidden: json["hidden"] as? Bool ?? false,
                                                                 from: (json["from"] as? NSNumber)?.intValue ?? 0)))
            case "mkdir":
                let made = try files.makeFolder(in: path, name: json["name"] as? String ?? "")
                Log.info("File: tablet membuat folder ~/\(made)")
                respond(RemoteFileResponse(requestId: id, ok: true, json: ["path": made]))
            case "rename":
                let renamed = try files.rename(path, to: json["name"] as? String ?? "")
                Log.info("File: tablet mengganti nama ~/\(path) → ~/\(renamed)")
                respond(RemoteFileResponse(requestId: id, ok: true, json: ["path": renamed]))
            case "trash":
                let paths = json["paths"] as? [String] ?? []
                let moved = try files.moveToTrash(paths)
                Log.info("File: tablet memindahkan \(moved) item ke Trash")
                respond(RemoteFileResponse(requestId: id, ok: true, json: ["trashed": moved]))
            case "open":
                let url = try files.resolve(path)
                guard FileManager.default.fileExists(atPath: url.path) else { throw RemoteFileError("Tidak ditemukan.") }
                try openOnMac(url)
                Log.info("File: tablet membuka ~/\(path) di Mac")
                respond(RemoteFileResponse(requestId: id, ok: true, json: [:]))
            case "download":
                try startDownload(id, path: path)
            case "upload":
                try startUpload(id, folder: path, name: json["name"] as? String ?? "",
                                size: (json["size"] as? NSNumber)?.uint64Value ?? 0)
            case "cancel":
                let transfer = (json["transfer"] as? NSNumber)?.uint32Value ?? 0
                cancelTransfer(transfer)
                respond(RemoteFileResponse(requestId: id, ok: true, json: [:]))
            default:
                respond(.failure(id, "Operasi tidak dikenal: \(request.op)"))
            }
        } catch let error as RemoteFileError {
            respond(.failure(id, error.message))
        } catch {
            respond(.failure(id, error.localizedDescription))
        }
    }

    private func openOnMac(_ url: URL) throws {
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = [url.path]
        try open.run()
    }

    // MARK: - Downloads (Mac → tablet)

    private func startDownload(_ requestId: UInt32, path: String) throws {
        let (url, size) = try files.fileForDownload(path)
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            throw RemoteFileError("File tidak bisa dibaca (izin macOS?): \(url.lastPathComponent)")
        }
        let id = nextTransferId
        nextTransferId &+= 1
        let download = Download(id: id, name: url.lastPathComponent, handle: handle, size: size)
        downloads[id] = download
        Log.info("File: tablet mengunduh ~/\(path) (\(size) byte)")
        respond(RemoteFileResponse(requestId: requestId, ok: true,
                                   json: ["transfer": id, "size": size, "name": url.lastPathComponent]))
        pump(download)
    }

    private func pump(_ download: Download) {
        while !download.finished, FileTransferWindow.hasRoom(sent: download.sent, acked: download.acked) {
            let left = download.size - download.sent
            let count = Int(min(UInt64(FileChunkPayload.maxData), left))
            let data: Data
            do {
                data = try download.handle.read(upToCount: count) ?? Data()
            } catch {
                return failDownload(download)
            }
            if data.count < count { return failDownload(download) }  // the file shrank meanwhile
            let last = download.sent + UInt64(data.count) >= download.size
            send(ControlFrame(type: .fileChunk, payload: FileChunkPayload(
                transferId: download.id, offset: download.sent, last: last, data: data).encode()))
            download.sent += UInt64(data.count)
            if last { download.finished = true }
        }
    }

    private func failDownload(_ download: Download) {
        try? download.handle.close()
        downloads[download.id] = nil
        // An empty last chunk at a short offset tells the tablet the file stopped early.
        send(ControlFrame(type: .fileChunk, payload: FileChunkPayload(
            transferId: download.id, offset: UInt64.max, last: true, data: Data()).encode()))
        Log.warn("File: unduhan \(download.name) terhenti (file berubah atau tidak bisa dibaca).")
    }

    private func handleAck(_ ack: FileAckPayload) {
        guard let download = downloads[ack.transferId] else { return }
        download.acked = max(download.acked, ack.stored)
        if download.finished && download.acked >= download.size {
            try? download.handle.close()
            downloads[ack.transferId] = nil
            return
        }
        pump(download)
    }

    // MARK: - Uploads (tablet → Mac)

    private func startUpload(_ requestId: UInt32, folder: String, name: String, size: UInt64) throws {
        let target = try files.uploadTarget(in: folder, name: name)
        let id = nextTransferId
        nextTransferId &+= 1
        let temp = target.deletingLastPathComponent().appendingPathComponent(".revdesk-upload-\(id)-\(target.lastPathComponent)")
        guard FileManager.default.createFile(atPath: temp.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: temp)
        else {
            throw RemoteFileError("Tidak bisa menulis di folder ini (izin macOS?).")
        }
        uploads[id] = Upload(id: id, requestId: requestId, temp: temp, target: target, handle: handle, size: size)
        Log.info("File: tablet mengunggah \(target.lastPathComponent) ke ~/\(folder) (\(size) byte)")
        respond(RemoteFileResponse(requestId: requestId, ok: true,
                                   json: ["transfer": id, "name": target.lastPathComponent]))
    }

    private func handleChunk(_ chunk: FileChunkPayload) {
        guard let upload = uploads[chunk.transferId] else { return }
        guard chunk.offset == upload.received, upload.received + UInt64(chunk.data.count) <= upload.size else {
            return failUpload(upload, "Data unggahan tidak urut; coba lagi.")
        }
        do {
            try upload.handle.write(contentsOf: chunk.data)
        } catch {
            return failUpload(upload, "Disk Mac penuh atau tidak bisa ditulis.")
        }
        upload.received += UInt64(chunk.data.count)
        send(ControlFrame(type: .fileAck, payload: FileAckPayload(transferId: upload.id, stored: upload.received).encode()))
        guard chunk.isLast else { return }
        try? upload.handle.close()
        uploads[upload.id] = nil
        guard upload.received == upload.size else {
            try? FileManager.default.removeItem(at: upload.temp)
            return respond(.failure(upload.requestId, "Unggahan tidak lengkap."))
        }
        do {
            // The name may have been taken while the upload ran: pick a free one now.
            var target = upload.target
            if FileManager.default.fileExists(atPath: target.path) {
                target = try files.uploadTarget(in: files.relativePath(of: target.deletingLastPathComponent()),
                                                name: target.lastPathComponent)
            }
            try FileManager.default.moveItem(at: upload.temp, to: target)
            respond(RemoteFileResponse(requestId: upload.requestId, ok: true,
                                       json: ["event": "uploaded", "path": files.relativePath(of: target), "name": target.lastPathComponent]))
        } catch {
            try? FileManager.default.removeItem(at: upload.temp)
            respond(.failure(upload.requestId, "File tidak bisa disimpan: \(error.localizedDescription)"))
        }
    }

    private func failUpload(_ upload: Upload, _ message: String) {
        try? upload.handle.close()
        try? FileManager.default.removeItem(at: upload.temp)
        uploads[upload.id] = nil
        respond(.failure(upload.requestId, message))
    }

    private func cancelTransfer(_ id: UInt32) {
        if let download = downloads.removeValue(forKey: id) { try? download.handle.close() }
        if let upload = uploads.removeValue(forKey: id) {
            try? upload.handle.close()
            try? FileManager.default.removeItem(at: upload.temp)
        }
    }

    private func cancelTransfers() {
        for id in Array(downloads.keys) + Array(uploads.keys) { cancelTransfer(id) }
    }

    // MARK: - Terminals

    private func handleTerminalControl(_ control: TerminalControlPayload) {
        switch control.op {
        case .open:
            guard allowed else {
                return send(terminalFrame(control.terminalId, .refused))
            }
            if control.terminalId != 0, let existing = terminals[control.terminalId] {
                // The tablet came back: same shell, its recent output again, then live output.
                detachedSince = nil
                terminalOwner = deviceId
                existing.resize(cols: control.a, rows: control.b)
                send(terminalFrame(existing.id, .opened, a: 1))
                sendOutput(existing.replayData, terminal: existing.id)
                return
            }
            if control.flags & TerminalControlPayload.keepOthers == 0 {
                // A tablet with one shell asks for a new one only when it holds none: any shell still
                // here is out of its reach, so it is closed instead of piling up.
                if !terminals.isEmpty { closeTerminals(reason: "tablet membuka shell baru") }
            } else if terminals.count >= Self.maxTerminals {
                // A tablet with windows and split panes says which shells it holds (keep), so this
                // many are all in use.
                Log.warn("Tablet meminta terminal ke-\(terminals.count + 1): batasnya \(Self.maxTerminals).")
                return send(terminalFrame(0, .refused))
            }
            let id = nextTerminalId
            nextTerminalId = nextTerminalId == UInt16.max ? 1 : nextTerminalId + 1
            guard let terminal = RemoteTerminal(id: id, cols: control.a, rows: control.b, queue: queue) else {
                Log.error("Terminal untuk tablet tidak bisa dimulai.")
                return send(terminalFrame(0, .refused))
            }
            terminal.onOutput = { [weak self] data in self?.sendOutput(data, terminal: id) }
            terminal.onExit = { [weak self] code in
                guard let self else { return }
                self.terminals[id] = nil
                self.send(self.terminalFrame(id, .exited, a: UInt16(clamping: code)))
                Log.info("Terminal tablet #\(id) selesai (kode \(code)).")
            }
            terminals[id] = terminal
            terminalOwner = deviceId
            detachedSince = nil
            Log.info("Tablet membuka terminal #\(id) (\(control.a)x\(control.b)).")
            send(terminalFrame(id, .opened))
        case .resize:
            terminals[control.terminalId]?.resize(cols: control.a, rows: control.b)
        case .close:
            terminals[control.terminalId]?.close()
        case .keep:
            let held = Set(control.ids)
            let stale = terminals.keys.filter { !held.contains($0) }.sorted()
            guard !stale.isEmpty else { return }
            Log.info("Terminal tablet ditutup: \(stale.map { "#\($0)" }.joined(separator: ", ")) tidak dipakai lagi di tablet.")
            stale.forEach(hangUp)
        case .opened, .exited, .refused:
            break
        }
    }

    private func handleTerminalData(_ payload: TerminalDataPayload) {
        guard allowed else { return }
        terminals[payload.terminalId]?.write(payload.data)
    }

    private func sendOutput(_ data: Data, terminal id: UInt16) {
        guard sender != nil, !data.isEmpty else { return }
        var start = data.startIndex
        while start < data.endIndex {
            let end = min(start + TerminalDataPayload.maxData, data.endIndex)
            send(ControlFrame(type: .terminalData, payload: TerminalDataPayload(terminalId: id, data: Data(data[start..<end])).encode()))
            start = end
        }
    }

    private func terminalFrame(_ id: UInt16, _ op: TerminalControlPayload.Op, a: UInt16 = 0) -> ControlFrame {
        ControlFrame(type: .terminalControl, payload: TerminalControlPayload(terminalId: id, op: op, a: a).encode())
    }

    private func closeTerminals(reason: String) {
        guard !terminals.isEmpty else { return }
        Log.info("Terminal tablet ditutup: \(reason).")
        Array(terminals.keys).forEach(hangUp)
        terminalOwner = nil
        detachedSince = nil
    }

    /// Ends a shell the tablet no longer holds, without telling it (it is not showing that shell).
    private func hangUp(_ id: UInt16) {
        guard let terminal = terminals.removeValue(forKey: id) else { return }
        // Gone from the list at once, so nothing re-attaches to a shell on its way out.
        terminal.onOutput = nil
        terminal.onExit = { [weak self] _ in self?.closing[id] = nil }
        closing[id] = terminal
        terminal.close()
    }
}
