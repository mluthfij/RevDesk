import Foundation

// Remote files and terminal: the tablet's "File & Terminal" page drives the Mac's home folder and a
// real shell over the same authenticated control channel as the video. Keep in sync with
// android-app/.../RemoteProtocol.java. All integers are big-endian.
//
// File operations travel as small JSON objects (`fileRequest` / `fileResponse`, keyed by a request
// id the tablet picks); file contents travel in binary `fileChunk`s that the receiver acknowledges
// with `fileAck`, so neither side ever queues more than `FileTransferWindow.maxInFlight` chunks.

/// Host → tablet (`remoteStatus`): `[allowed u8][JSON]`. JSON: `{"user", "computer", "reason", "terminals", "theme"}`.
/// `terminals` comes from hosts that let a tablet hold several shells (windows, split panes); a tablet
/// that sees none keeps to one shell. `theme` comes when the Mac's terminal colours are known.
public struct RemoteStatusPayload: Equatable, Sendable {
    public var allowed: Bool
    public var user: String
    public var computer: String
    /// Why it is not allowed (shown on the tablet); empty when allowed.
    public var reason: String
    /// Shells one tablet may hold at once; 0 for a host that keeps one.
    public var maxTerminals: Int
    /// The colours of the Mac's terminal, for the tablet's; nil keeps the tablet's own.
    public var theme: TerminalTheme?

    public init(allowed: Bool, user: String = "", computer: String = "", reason: String = "", maxTerminals: Int = 0,
                theme: TerminalTheme? = nil) {
        self.allowed = allowed
        self.user = user
        self.computer = computer
        self.reason = reason
        self.maxTerminals = maxTerminals
        self.theme = theme
    }

    public func encode() -> Data {
        var data = Data([allowed ? 1 : 0])
        var json: [String: Any] = ["user": user, "computer": computer, "reason": reason]
        if maxTerminals > 0 { json["terminals"] = maxTerminals }
        if let theme, !theme.colors.isEmpty { json["theme"] = theme.colors }
        data.append(RemoteJSON.encode(json))
        return data
    }

    public static func decode(_ data: Data) throws -> RemoteStatusPayload {
        var r = ByteReader(data)
        let allowed = try r.u8() == 1
        let json = RemoteJSON.decode(r.rest())
        return RemoteStatusPayload(allowed: allowed, user: json["user"] as? String ?? "",
                                   computer: json["computer"] as? String ?? "", reason: json["reason"] as? String ?? "",
                                   maxTerminals: (json["terminals"] as? NSNumber)?.intValue ?? 0,
                                   theme: (json["theme"] as? [String: String]).map(TerminalTheme.init(colors:)))
    }
}

/// Terminal colours as `#RRGGBB`, under the names the tablet's terminal (Termux's) gives them:
/// `foreground`, `background`, `cursor` and `color0` … `color15` for the ANSI colours. A missing
/// one stays as the tablet has it.
public struct TerminalTheme: Equatable, Sendable {
    public var colors: [String: String]

    public init(colors: [String: String]) {
        self.colors = colors
    }
}

/// Tablet → host (`fileRequest`): `[requestId u32][JSON {"op": …}]`.
public struct RemoteFileRequest {
    public var requestId: UInt32
    public var json: [String: Any]

    public init(requestId: UInt32, json: [String: Any]) {
        self.requestId = requestId
        self.json = json
    }

    public var op: String { json["op"] as? String ?? "" }

    public func encode() -> Data {
        var w = ByteWriter(capacity: 64)
        w.u32(requestId)
        w.bytes(RemoteJSON.encode(json))
        return w.data
    }

    public static func decode(_ data: Data) throws -> RemoteFileRequest {
        var r = ByteReader(data)
        let id = try r.u32()
        guard let json = try? JSONSerialization.jsonObject(with: r.rest()) as? [String: Any] else {
            throw ProtocolError.invalidValue("fileRequest JSON")
        }
        return RemoteFileRequest(requestId: id, json: json)
    }
}

/// Host → tablet (`fileResponse`): `[requestId u32][ok u8][JSON]`. A failed one carries `{"error"}`.
public struct RemoteFileResponse {
    public var requestId: UInt32
    public var ok: Bool
    public var json: [String: Any]

    public init(requestId: UInt32, ok: Bool, json: [String: Any]) {
        self.requestId = requestId
        self.ok = ok
        self.json = json
    }

    public static func failure(_ requestId: UInt32, _ message: String) -> RemoteFileResponse {
        RemoteFileResponse(requestId: requestId, ok: false, json: ["error": message])
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: 64)
        w.u32(requestId)
        w.u8(ok ? 1 : 0)
        w.bytes(RemoteJSON.encode(json))
        return w.data
    }

    public static func decode(_ data: Data) throws -> RemoteFileResponse {
        var r = ByteReader(data)
        let id = try r.u32()
        let ok = try r.u8() == 1
        return RemoteFileResponse(requestId: id, ok: ok, json: RemoteJSON.decode(r.rest()))
    }
}

/// `fileChunk`: `[transferId u32][offset u64][flags u8][bytes]`.
public struct FileChunkPayload: Equatable, Sendable {
    public static let headerSize = 13
    public static let flagLast: UInt8 = 1 << 0
    /// Bytes per chunk: one chunk plus its header stays under the 64 KiB control-message bound.
    public static let maxData = 48 * 1_024
    public var transferId: UInt32
    public var offset: UInt64
    public var flags: UInt8
    public var data: Data

    public init(transferId: UInt32, offset: UInt64, last: Bool, data: Data) {
        self.transferId = transferId
        self.offset = offset
        self.flags = last ? Self.flagLast : 0
        self.data = data
    }

    public var isLast: Bool { flags & Self.flagLast != 0 }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.headerSize + data.count)
        w.u32(transferId)
        w.u64(offset)
        w.u8(flags)
        w.bytes(data)
        return w.data
    }

    public static func decode(_ data: Data) throws -> FileChunkPayload {
        var r = ByteReader(data)
        let id = try r.u32(), offset = try r.u64(), flags = try r.u8()
        let body = r.rest()
        guard body.count <= maxData else { throw ProtocolError.payloadTooLarge(body.count) }
        return FileChunkPayload(transferId: id, offset: offset, last: flags & flagLast != 0, data: body)
    }
}

/// `fileAck`: `[transferId u32][stored u64]`: every byte below `stored` is safely written.
public struct FileAckPayload: Equatable, Sendable {
    public static let size = 12
    public var transferId: UInt32
    public var stored: UInt64

    public init(transferId: UInt32, stored: UInt64) {
        self.transferId = transferId
        self.stored = stored
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size)
        w.u32(transferId)
        w.u64(stored)
        return w.data
    }

    public static func decode(_ data: Data) throws -> FileAckPayload {
        var r = ByteReader(data)
        return FileAckPayload(transferId: try r.u32(), stored: try r.u64())
    }
}

/// How far a sender may run ahead of the receiver's `fileAck`.
public enum FileTransferWindow {
    public static let maxInFlight = 8

    /// May another chunk go, with `sent` bytes sent and `acked` acknowledged?
    public static func hasRoom(sent: UInt64, acked: UInt64) -> Bool {
        sent - min(acked, sent) < UInt64(maxInFlight * FileChunkPayload.maxData)
    }
}

/// `terminalData`: `[terminalId u16][bytes]`.
public struct TerminalDataPayload: Equatable, Sendable {
    public static let maxData = 32 * 1_024
    public var terminalId: UInt16
    public var data: Data

    public init(terminalId: UInt16, data: Data) {
        self.terminalId = terminalId
        self.data = data
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: 2 + data.count)
        w.u16(terminalId)
        w.bytes(data)
        return w.data
    }

    public static func decode(_ data: Data) throws -> TerminalDataPayload {
        var r = ByteReader(data)
        let id = try r.u16()
        let body = r.rest()
        guard body.count <= maxData else { throw ProtocolError.payloadTooLarge(body.count) }
        return TerminalDataPayload(terminalId: id, data: body)
    }
}

/// `terminalControl`: `[terminalId u16][op u8][a u16][b u16]`, then for `open` an optional `[flags u8]`
/// and for `keep` its `a` shell ids `[u16]…`. Hosts that predate these read the first 7 bytes only.
public struct TerminalControlPayload: Equatable, Sendable {
    public enum Op: UInt8, Sendable {
        /// Tablet: open a terminal of `a` columns × `b` rows. `terminalId` 0 starts a new shell; another
        /// id re-attaches to a shell that kept running while the tablet was away.
        case open = 1
        /// Tablet: the terminal is now `a` columns × `b` rows.
        case resize = 2
        /// Tablet: end the shell.
        case close = 3
        /// Host: the terminal is ready under `terminalId` (`a` = 1 when it re-attached to a running shell).
        case opened = 4
        /// Host: the shell ended with exit status `a`.
        case exited = 5
        /// Host: no terminal (not allowed, the shell could not start, or the tablet holds too many).
        case refused = 6
        /// Tablet: `ids` are all the shells it holds; the host ends the others (left behind by a dropped
        /// connection, a close that never arrived, or an earlier run of the app).
        case keep = 7
    }

    /// `open` flag: the tablet holds several shells (windows, split panes), so a new one leaves the
    /// others running. Without it the host keeps one shell per tablet.
    public static let keepOthers: UInt8 = 1
    /// Most ids one `keep` may list.
    public static let maxKeep = 256

    public static let size = 7
    public var terminalId: UInt16
    public var op: Op
    public var a: UInt16
    public var b: UInt16
    /// `open` only.
    public var flags: UInt8
    /// `keep` only (`a` is their count on the wire).
    public var ids: [UInt16]

    public init(terminalId: UInt16, op: Op, a: UInt16 = 0, b: UInt16 = 0, flags: UInt8 = 0, ids: [UInt16] = []) {
        self.terminalId = terminalId
        self.op = op
        self.a = a
        self.b = b
        self.flags = flags
        self.ids = ids
    }

    public static func keep(_ ids: [UInt16]) -> TerminalControlPayload {
        TerminalControlPayload(terminalId: 0, op: .keep, a: UInt16(clamping: ids.count), ids: ids)
    }

    public func encode() -> Data {
        var w = ByteWriter(capacity: Self.size + 1 + ids.count * 2)
        w.u16(terminalId)
        w.u8(op.rawValue)
        w.u16(op == .keep ? UInt16(clamping: ids.count) : a)
        w.u16(b)
        if op == .open, flags != 0 { w.u8(flags) }
        if op == .keep { for id in ids { w.u16(id) } }
        return w.data
    }

    public static func decode(_ data: Data) throws -> TerminalControlPayload {
        var r = ByteReader(data)
        let id = try r.u16()
        let raw = try r.u8()
        guard let op = Op(rawValue: raw) else { throw ProtocolError.invalidValue("terminalControl op=\(raw)") }
        let a = try r.u16()
        let b = try r.u16()
        var flags: UInt8 = 0
        var ids: [UInt16] = []
        switch op {
        case .open:
            if r.remaining > 0 { flags = try r.u8() }
        case .keep:
            guard Int(a) <= maxKeep else { throw ProtocolError.invalidValue("terminalControl keep=\(a)") }
            for _ in 0..<a { ids.append(try r.u16()) }
        default:
            break
        }
        return TerminalControlPayload(terminalId: id, op: op, a: a, b: b, flags: flags, ids: ids)
    }
}

public enum RemoteJSON {
    public static func encode(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
    }

    public static func decode(_ data: Data) -> [String: Any] {
        guard !data.isEmpty, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }
}
