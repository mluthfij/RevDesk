import Foundation
import Observation
import TabMonClientKit
import UIKit

/// One entry of a host folder listing.
struct RemoteEntry: Identifiable, Equatable {
    var id: String { name }
    var name: String
    var isDirectory: Bool
    var size: Int64
    var modified: Date?
}

/// The host's Home files and shells over the control channel (`fileRequest`, `terminalControl`, …).
/// Full parity with Android: paginated directory listing, copy path, open/share finished download,
/// transfer cancel, multi-window tabs, recursive split panes, keep/reattach, and font size sync.
@MainActor
@Observable
final class RemoteAccessModel {
    // MARK: Status

    var allowed = false
    var reason = ""
    var user = ""
    var computer = ""
    var maxTerminals = 0
    var theme: [String: String] = [:]
    var isShowing = false

    // MARK: Files

    var path = ""
    var entries: [RemoteEntry] = []
    var loading = false
    var loadingProgress: String?
    var showHidden = false
    var error: String?
    var infoToast: String?
    var transfers: [Transfer] = []
    var finishedDownload: Transfer?

    struct Transfer: Identifiable, Equatable {
        enum Direction { case download, upload }
        let id: UUID = UUID()
        var transferId: UInt32 = 0
        var name: String
        var direction: Direction
        var size: UInt64
        var done: UInt64 = 0
        var finished = false
        var cancelled = false
        var failed: String?
        /// Downloads land in the app's Documents directory (visible in the Files app).
        var localURL: URL?
    }

    // MARK: Terminals (multi-window + split panes)

    let layout = TerminalLayout()
    var terminalsById: [UUID: RemoteTerminal] = [:]
    var layoutRevision = 0
    var terminalFontSize: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 14 : 12
    var keyboardRequestToken = 0

    var activeTerminal: RemoteTerminal? {
        layout.activePane.flatMap { terminalsById[$0] }
    }

    var splitCapable: Bool { maxTerminals > 1 }
    var canOpenTerminal: Bool { allowed && terminalsById.count < max(1, maxTerminals) }

    @ObservationIgnored weak var client: ControlClient?
    @ObservationIgnored private var nextRequestId: UInt32 = 1
    @ObservationIgnored private var loadGeneration = 0
    @ObservationIgnored private var pending: [UInt32: (Bool, [String: Any]) -> Void] = [:]
    @ObservationIgnored private var downloads: [UInt32: Download] = [:]
    @ObservationIgnored private var uploads: [UInt32: Upload] = [:]
    @ObservationIgnored private var openQueue: [RemoteTerminal] = []
    @ObservationIgnored private var inFlightOpen: RemoteTerminal?

    private final class Download {
        let transfer: UUID
        let handle: FileHandle
        let url: URL
        let size: UInt64
        var stored: UInt64 = 0
        init(transfer: UUID, handle: FileHandle, url: URL, size: UInt64) {
            self.transfer = transfer
            self.handle = handle
            self.url = url
            self.size = size
        }
    }

    private final class Upload {
        let transfer: UUID
        let handle: FileHandle
        let tempURL: URL
        let size: UInt64
        var sent: UInt64 = 0
        var acked: UInt64 = 0
        var id: UInt32 = 0
        var requestId: UInt32 = 0
        var emptySent = false
        init(transfer: UUID, handle: FileHandle, tempURL: URL, size: UInt64) {
            self.transfer = transfer
            self.handle = handle
            self.tempURL = tempURL
            self.size = size
        }
    }

    /// A new connection is up: drop any stale in-flight open requests.
    func onConnected() {
        inFlightOpen = nil
        openQueue.removeAll()
    }

    /// Temporary disconnect / session reset: keep terminals so they can reattach.
    func reset() {
        allowed = false
        isShowing = false
        loadGeneration &+= 1
        pending.removeAll()
        downloads.values.forEach { try? $0.handle.close() }
        downloads.removeAll()
        uploads.values.forEach {
            try? $0.handle.close()
            try? FileManager.default.removeItem(at: $0.tempURL)
        }
        uploads.removeAll()
        openQueue.removeAll()
        inFlightOpen = nil
        for t in terminalsById.values { t.detach() }
        entries = []
        loading = false
        loadingProgress = nil
    }

    /// Explicit disconnect: drop every terminal window and pane.
    func clearAllTerminals() {
        terminalsById.removeAll()
        layout.clear()
        openQueue.removeAll()
        inFlightOpen = nil
        layoutRevision &+= 1
    }

    func handle(_ type: ControlMessageType, _ payload: Data) {
        switch type {
        case .remoteStatus:
            guard let status = try? RemoteStatusPayload.decode(payload) else { return }
            let wasAllowed = allowed
            allowed = status.allowed
            reason = status.reason
            user = status.user
            computer = status.computer
            maxTerminals = status.maxTerminals
            theme = status.theme?.colors ?? [:]
            if allowed && !wasAllowed {
                if !splitCapable && terminalsById.count > 1 { keepOnlyActivePane() }
                reattachTerminals()
                if isShowing { list(path) }
            }
            if !allowed { isShowing = false }
        case .fileResponse:
            guard let response = try? RemoteFileResponse.decode(payload) else { return }
            if let callback = pending[response.requestId] {
                callback(response.ok, response.json)
            }
        case .fileChunk:
            guard let chunk = try? FileChunkPayload.decode(payload) else { return }
            receiveChunk(chunk)
        case .fileAck:
            guard let ack = try? FileAckPayload.decode(payload) else { return }
            if let upload = uploads[ack.transferId] {
                upload.acked = max(upload.acked, ack.stored)
                update(upload.transfer) { $0.done = upload.acked }
                pumpUpload(upload)
            }
        case .terminalData:
            guard let data = try? TerminalDataPayload.decode(payload) else { return }
            terminalsById.values.first { $0.shellId == data.terminalId }?.receive(data.data)
        case .terminalControl:
            guard let control = try? TerminalControlPayload.decode(payload) else { return }
            handleTerminalControl(control)
        default:
            break
        }
    }

    // MARK: File requests

    @discardableResult
    private func request(_ json: [String: Any], keep: Bool = false, _ callback: @escaping (Bool, [String: Any]) -> Void) -> UInt32 {
        let id = nextRequestId
        nextRequestId &+= 1
        pending[id] = { [weak self] ok, json in
            if !keep { self?.pending[id] = nil }
            callback(ok, json)
        }
        client?.sendRemote(.fileRequest, RemoteFileRequest(requestId: id, json: json).encode())
        return id
    }

    /// Paginated directory listing (`from` / `next` loop matching Android's `loadPage`).
    func list(_ folder: String) {
        guard allowed else { return }
        loadGeneration &+= 1
        let gen = loadGeneration
        loading = true
        loadingProgress = nil
        error = nil
        loadPage(folder: folder, from: 0, generation: gen, collected: [])
    }

    private func loadPage(folder: String, from: Int, generation: Int, collected: [RemoteEntry]) {
        request(["op": "list", "path": folder, "hidden": showHidden, "from": from]) { [weak self] ok, json in
            guard let self, generation == self.loadGeneration else { return }
            guard ok else {
                loading = false
                loadingProgress = nil
                error = json["error"] as? String ?? "Folder could not be opened."
                return
            }
            var all = collected
            let array = json["entries"] as? [[String: Any]] ?? []
            for e in array {
                all.append(RemoteEntry(
                    name: e["name"] as? String ?? "?",
                    isDirectory: e["dir"] as? Bool ?? false,
                    size: (e["size"] as? NSNumber)?.int64Value ?? 0,
                    modified: (e["mtime"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1_000) }
                ))
            }
            let next = (json["next"] as? NSNumber)?.intValue ?? -1
            if next > 0 {
                let total = (json["total"] as? NSNumber)?.intValue ?? all.count
                loadingProgress = "Loading… \(all.count) of \(total)"
                loadPage(folder: folder, from: next, generation: generation, collected: all)
                return
            }
            loading = false
            loadingProgress = nil
            path = json["path"] as? String ?? folder
            entries = all
        }
    }

    func open(_ entry: RemoteEntry) {
        if entry.isDirectory { list(join(path, entry.name)) }
    }

    func goUp() {
        guard !path.isEmpty else { return }
        let parts = path.split(separator: "/")
        list(parts.dropLast().joined(separator: "/"))
    }

    func makeFolder(_ name: String) {
        request(["op": "mkdir", "path": path, "name": name]) { [weak self] ok, json in self?.after(ok, json) }
    }

    func rename(_ entry: RemoteEntry, to name: String) {
        request(["op": "rename", "path": join(path, entry.name), "name": name]) { [weak self] ok, json in self?.after(ok, json) }
    }

    func trash(_ entries: [RemoteEntry]) {
        request(["op": "trash", "paths": entries.map { join(path, $0.name) }]) { [weak self] ok, json in self?.after(ok, json) }
    }

    func openOnMac(_ entry: RemoteEntry) {
        request(["op": "open", "path": join(path, entry.name)]) { [weak self] ok, json in
            if ok {
                self?.infoToast = entry.isDirectory ? "Shown in Finder on host." : "Opened on host."
            } else {
                self?.error = json["error"] as? String ?? "Could not open on host."
            }
        }
    }

    func copyPath(_ entry: RemoteEntry) {
        UIPasteboard.general.string = "~/\(join(path, entry.name))"
        infoToast = "Path copied."
    }

    private func after(_ ok: Bool, _ json: [String: Any]) {
        if !ok { error = json["error"] as? String ?? "Operation failed." }
        list(path)
    }

    private func join(_ folder: String, _ name: String) -> String { folder.isEmpty ? name : "\(folder)/\(name)" }

    // MARK: Cancel transfer

    func cancelTransfer(_ transfer: Transfer) {
        if transfer.transferId != 0 {
            client?.sendRemote(.fileRequest, RemoteFileRequest(requestId: 0, json: ["op": "cancel", "transfer": transfer.transferId]).encode())
        }
        if transfer.direction == .download, let dl = downloads.removeValue(forKey: transfer.transferId) {
            try? dl.handle.close()
            try? FileManager.default.removeItem(at: dl.url)
        } else if transfer.direction == .upload, let ul = uploads.removeValue(forKey: transfer.transferId) {
            pending.removeValue(forKey: ul.requestId)
            try? ul.handle.close()
            try? FileManager.default.removeItem(at: ul.tempURL)
        }
        update(transfer.id) {
            $0.cancelled = true
            $0.failed = "Cancelled"
        }
    }

    // MARK: Downloads (Host → iPhone/iPad)

    func download(_ entry: RemoteEntry) {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        request(["op": "download", "path": join(path, entry.name)]) { [weak self] ok, json in
            guard let self else { return }
            guard ok, let id = (json["transfer"] as? NSNumber)?.uint32Value else {
                error = json["error"] as? String ?? "Download failed."
                return
            }
            let size = (json["size"] as? NSNumber)?.uint64Value ?? 0
            let name = json["name"] as? String ?? entry.name
            let url = Self.freeURL(in: docs, name: name)
            FileManager.default.createFile(atPath: url.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: url) else {
                error = "Could not save file on this device."
                client?.sendRemote(.fileRequest, RemoteFileRequest(requestId: 0, json: ["op": "cancel", "transfer": id]).encode())
                return
            }
            let transfer = Transfer(transferId: id, name: name, direction: .download, size: size, localURL: url)
            transfers.insert(transfer, at: 0)
            downloads[id] = Download(transfer: transfer.id, handle: handle, url: url, size: size)
            if size == 0 { finishDownload(id) }
        }
    }

    private func receiveChunk(_ chunk: FileChunkPayload) {
        guard let download = downloads[chunk.transferId] else { return }
        guard chunk.offset == download.stored else {
            failDownload(chunk.transferId, "Download stopped on host.")
            return
        }
        do {
            try download.handle.write(contentsOf: chunk.data)
        } catch {
            failDownload(chunk.transferId, "Device storage is full.")
            return
        }
        download.stored += UInt64(chunk.data.count)
        client?.sendRemote(.fileAck, FileAckPayload(transferId: chunk.transferId, stored: download.stored).encode())
        update(download.transfer) { $0.done = download.stored }
        if chunk.isLast { finishDownload(chunk.transferId) }
    }

    private func finishDownload(_ id: UInt32) {
        guard let download = downloads.removeValue(forKey: id) else { return }
        try? download.handle.close()
        update(download.transfer) { $0.finished = true }
        if let done = transfers.first(where: { $0.id == download.transfer }) {
            finishedDownload = done
        }
    }

    private func failDownload(_ id: UInt32, _ message: String) {
        guard let download = downloads.removeValue(forKey: id) else { return }
        try? download.handle.close()
        try? FileManager.default.removeItem(at: download.url)
        update(download.transfer) { $0.failed = message }
    }

    // MARK: Uploads (iPhone/iPad → Host)

    func upload(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
        do {
            try FileManager.default.copyItem(at: url, to: temp)
        } catch {
            self.error = "File could not be read: \(error.localizedDescription)"
            return
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? NSNumber)?.uint64Value ?? 0
        guard let handle = try? FileHandle(forReadingFrom: temp) else {
            try? FileManager.default.removeItem(at: temp)
            return
        }
        let transfer = Transfer(name: url.lastPathComponent, direction: .upload, size: size)
        transfers.insert(transfer, at: 0)
        let upload = Upload(transfer: transfer.id, handle: handle, tempURL: temp, size: size)
        let folder = path
        let reqId = nextRequestId
        upload.requestId = reqId
        request(["op": "upload", "path": folder, "name": url.lastPathComponent, "size": size], keep: true) { [weak self] ok, json in
            guard let self else { return }
            if !ok {
                pending.removeValue(forKey: reqId)
                try? handle.close()
                try? FileManager.default.removeItem(at: temp)
                if upload.id != 0 { uploads.removeValue(forKey: upload.id) }
                update(transfer.id) { $0.failed = json["error"] as? String ?? "Upload failed." }
                return
            }
            if json["event"] as? String == "uploaded" {
                pending.removeValue(forKey: reqId)
                try? handle.close()
                try? FileManager.default.removeItem(at: temp)
                if upload.id != 0 { uploads.removeValue(forKey: upload.id) }
                update(transfer.id) {
                    $0.finished = true
                    $0.done = size
                }
                if path == folder { list(path) }
                return
            }
            guard let id = (json["transfer"] as? NSNumber)?.uint32Value else { return }
            upload.id = id
            uploads[id] = upload
            update(transfer.id) { $0.transferId = id }
            pumpUpload(upload)
        }
    }

    private func pumpUpload(_ upload: Upload) {
        if upload.size == 0 {
            if !upload.emptySent {
                upload.emptySent = true
                client?.sendRemote(.fileChunk, FileChunkPayload(transferId: upload.id, offset: 0, last: true, data: Data()).encode())
            }
            return
        }
        while upload.sent < upload.size, FileTransferWindow.hasRoom(sent: upload.sent, acked: upload.acked) {
            let count = Int(min(UInt64(FileChunkPayload.maxData), upload.size - upload.sent))
            let data = (try? upload.handle.read(upToCount: count)) ?? Data()
            guard !data.isEmpty else { break }
            let last = upload.sent + UInt64(data.count) >= upload.size
            client?.sendRemote(.fileChunk, FileChunkPayload(transferId: upload.id, offset: upload.sent, last: last, data: data).encode())
            upload.sent += UInt64(data.count)
        }
    }

    private func update(_ id: UUID, _ change: (inout Transfer) -> Void) {
        guard let i = transfers.firstIndex(where: { $0.id == id }) else { return }
        change(&transfers[i])
    }

    static func freeURL(in folder: URL, name: String) -> URL {
        var url = folder.appendingPathComponent(name)
        var n = 2
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return url
    }

    // MARK: Terminal windows and split panes

    func adjustFontSize(by delta: CGFloat) {
        terminalFontSize = max(8, min(28, terminalFontSize + delta))
    }

    func requestShowKeyboard() {
        keyboardRequestToken &+= 1
    }

    func ensureInitialTerminal() {
        guard layout.windowCount == 0, canOpenTerminal else { return }
        newWindow()
    }

    func newWindow() {
        guard checkRoomForShell() else { return }
        let terminal = makeTerminal()
        layout.addWindow(paneId: terminal.id)
        layoutRevision &+= 1
        enqueueOpen(terminal)
    }

    func splitActive(sideBySide: Bool) {
        guard let activeId = layout.activePane else {
            newWindow()
            return
        }
        guard checkRoomForShell() else { return }
        let terminal = makeTerminal()
        _ = layout.split(paneId: activeId, sideBySide: sideBySide, newPaneId: terminal.id)
        layoutRevision &+= 1
        enqueueOpen(terminal)
    }

    func closeActivePane() {
        guard let activeId = layout.activePane else { return }
        closePane(id: activeId)
    }

    func closePane(id: UUID) {
        if let t = terminalsById.removeValue(forKey: id) {
            if let shellId = t.shellId {
                client?.sendRemote(.terminalControl, TerminalControlPayload(terminalId: shellId, op: .close).encode())
            }
            openQueue.removeAll { $0.id == id }
            if inFlightOpen?.id == id { inFlightOpen = nil }
        }
        layout.remove(paneId: id)
        if layout.windowCount == 0 && allowed {
            let fresh = makeTerminal()
            layout.addWindow(paneId: fresh.id)
            enqueueOpen(fresh)
        }
        layoutRevision &+= 1
        pumpOpens()
    }

    func closeWindow(at index: Int) {
        let ids = layout.panes(in: index)
        for id in ids { closePane(id: id) }
    }

    func restartActive() {
        guard let t = activeTerminal else {
            newWindow()
            return
        }
        if let shellId = t.shellId {
            client?.sendRemote(.terminalControl, TerminalControlPayload(terminalId: shellId, op: .close).encode())
            t.shellId = nil
        }
        t.exited = nil
        t.emulator.reset()
        t.changed()
        enqueueOpen(t)
    }

    func activatePane(_ id: UUID) {
        layout.activate(paneId: id)
        layoutRevision &+= 1
    }

    func activateWindow(at index: Int) {
        layout.activateWindow(index: index)
        layoutRevision &+= 1
    }

    func cycleWindow(_ delta: Int) {
        layout.cycleWindow(delta: delta)
        layoutRevision &+= 1
    }

    func cyclePane(_ delta: Int) {
        if let next = layout.neighbour(delta: delta) { activatePane(next) }
    }

    func windowTitle(at index: Int) -> String {
        guard layout.windows.indices.contains(index) else { return "Shell" }
        let paneId = layout.windows[index].activePane
        let raw = terminalsById[paneId]?.title
        var label = TerminalLayout.tabTitle(raw)
        if label.count > 24 { label = "…" + String(label.suffix(23)) }
        let count = layout.panes(in: index).count
        return "\(index + 1)  \(label)" + (count > 1 ? " ·\(count)" : "")
    }

    func handleShortcut(keyCode: UIKeyboardHIDUsage, shift: Bool) -> Bool {
        switch keyCode {
        case .keyboardD:
            splitActive(sideBySide: !shift)
            return true
        case .keyboardT:
            newWindow()
            return true
        case .keyboardW:
            closeActivePane()
            return true
        case .keyboardOpenBracket:
            shift ? cycleWindow(-1) : cyclePane(-1)
            return true
        case .keyboardCloseBracket:
            shift ? cycleWindow(1) : cyclePane(1)
            return true
        case .keyboard1, .keyboard2, .keyboard3, .keyboard4, .keyboard5,
             .keyboard6, .keyboard7, .keyboard8, .keyboard9:
            let idx = keyCode.rawValue - UIKeyboardHIDUsage.keyboard1.rawValue
            if idx < layout.windowCount { activateWindow(at: idx) }
            return true
        default:
            return false
        }
    }

    private func checkRoomForShell() -> Bool {
        if !allowed {
            infoToast = "File & Terminal is not allowed on the host."
            return false
        }
        if layout.windowCount >= 1 && !splitCapable {
            infoToast = "Update RevDesk on the host to use split panes and multiple windows."
            return false
        }
        if terminalsById.count >= max(1, maxTerminals) {
            infoToast = "Maximum \(max(1, maxTerminals)) shells already open."
            return false
        }
        return true
    }

    private func makeTerminal(columns: Int = 80, rows: Int = 24) -> RemoteTerminal {
        let terminal = RemoteTerminal(columns: columns, rows: rows)
        terminal.send = { [weak self, weak terminal] bytes in
            guard let self, let terminal, let id = terminal.shellId else { return }
            var offset = 0
            while offset < bytes.count {
                let piece = bytes.subdata(in: offset..<min(bytes.count, offset + TerminalDataPayload.maxData))
                client?.sendRemote(.terminalData, TerminalDataPayload(terminalId: id, data: piece).encode())
                offset += piece.count
            }
        }
        terminal.resize = { [weak self, weak terminal] cols, rows in
            guard let self, let terminal, let id = terminal.shellId else { return }
            client?.sendRemote(.terminalControl, TerminalControlPayload(
                terminalId: id, op: .resize, a: UInt16(cols), b: UInt16(rows)
            ).encode())
        }
        terminalsById[terminal.id] = terminal
        return terminal
    }

    private func keepOnlyActivePane() {
        guard let keepId = layout.activePane, let keep = terminalsById[keepId] else { return }
        for (id, t) in terminalsById where id != keepId {
            if let shellId = t.shellId {
                client?.sendRemote(.terminalControl, TerminalControlPayload(terminalId: shellId, op: .close).encode())
            }
            layout.remove(paneId: id)
        }
        terminalsById = [keepId: keep]
        layoutRevision &+= 1
    }

    private func enqueueOpen(_ terminal: RemoteTerminal) {
        guard allowed else { return }
        if !openQueue.contains(where: { $0.id == terminal.id }) && inFlightOpen?.id != terminal.id {
            openQueue.append(terminal)
        }
        pumpOpens()
    }

    private func pumpOpens() {
        guard allowed, inFlightOpen == nil, !openQueue.isEmpty else { return }
        let next = openQueue.removeFirst()
        inFlightOpen = next
        next.awaitingOpen = true
        let flags = splitCapable ? TerminalControlPayload.keepOthers : 0
        client?.sendRemote(.terminalControl, TerminalControlPayload(
            terminalId: next.shellId ?? 0,
            op: .open,
            a: UInt16(next.emulator.columns),
            b: UInt16(next.emulator.rows),
            flags: flags
        ).encode())
    }

    private func reattachTerminals() {
        openQueue.removeAll()
        let activeWin = layout.activeWindowIndex
        var ordered: [RemoteTerminal] = []
        for id in layout.panes(in: activeWin) {
            if let t = terminalsById[id] { ordered.append(t) }
        }
        for w in 0..<layout.windowCount where w != activeWin {
            for id in layout.panes(in: w) {
                if let t = terminalsById[id] { ordered.append(t) }
            }
        }
        let held = ordered.compactMap(\.shellId)
        if splitCapable && !held.isEmpty {
            client?.sendRemote(.terminalControl, TerminalControlPayload.keep(held).encode())
        }
        for t in ordered where t.shellId != nil || t.exited == nil {
            openQueue.append(t)
        }
        pumpOpens()
    }

    private func handleTerminalControl(_ control: TerminalControlPayload) {
        switch control.op {
        case .opened:
            let target = inFlightOpen ?? terminalsById.values.first { $0.awaitingOpen }
            inFlightOpen = nil
            if let t = target {
                t.awaitingOpen = false
                t.shellId = control.terminalId
                t.exited = nil
                if control.a != 1 { t.emulator.reset() }
                t.resize?(t.emulator.columns, t.emulator.rows)
                t.changed()
            }
            pumpOpens()
        case .exited:
            if let t = terminalsById.values.first(where: { $0.shellId == control.terminalId }) {
                t.exited = Int(control.a)
                t.shellId = nil
                t.changed()
            }
        case .refused:
            let target = inFlightOpen ?? terminalsById.values.first { $0.awaitingOpen }
            inFlightOpen = nil
            if let t = target {
                t.awaitingOpen = false
                t.exited = -1
                t.changed()
                error = "Host refused to open a terminal."
            }
            pumpOpens()
        default:
            break
        }
    }
}
