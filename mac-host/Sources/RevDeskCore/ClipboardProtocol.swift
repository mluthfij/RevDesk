import Foundation

// Clipboard from the tablet to the Mac (android-app/.../Protocol.java, MSG_CLIPBOARD_*).
// Only to and from tablets that declared `ClientCapabilitiesExt.clipboard`: the host says whether it
// takes the tablet's clipboard (`clipboardStatus`), and the tablet sends what it copied only after
// that (`clipboardData`), so neither side ever sees a message type it does not know.

/// Host → tablet (`clipboardStatus`): `[flags u8]`. Tablets ignore bits they do not know, so later
/// hosts can add the other direction.
public struct ClipboardStatusPayload: Equatable, Sendable {
    public static let size = 1
    /// The Mac puts what the tablet sends on its own clipboard (the Mac's switch is on).
    public static let flagFromTablet: UInt8 = 1

    public var fromTablet: Bool

    public init(fromTablet: Bool) { self.fromTablet = fromTablet }

    public func encode() -> Data { Data([fromTablet ? Self.flagFromTablet : 0]) }

    public static func decode(_ data: Data) throws -> ClipboardStatusPayload {
        var r = ByteReader(data)
        return ClipboardStatusPayload(fromTablet: try r.u8() & flagFromTablet != 0)
    }
}

/// Tablet → host (`clipboardData`): `[kind u8][content]`. Kind 1 is UTF-8 text. A host skips kinds it
/// does not know, so a later tablet can send more (an image) without a new message type.
public struct ClipboardDataPayload: Equatable, Sendable {
    public static let kindText: UInt8 = 1
    /// The whole payload stays within one control message.
    public static let maxContentBytes = ProtocolConstants.maxTcpPayload - 1

    public var kind: UInt8
    public var content: Data

    public init(kind: UInt8, content: Data) {
        self.kind = kind
        self.content = content
    }

    public init(text: String) {
        self.init(kind: Self.kindText, content: Data(text.utf8))
    }

    /// The text, for kind 1 with valid UTF-8; nil otherwise.
    public var text: String? {
        guard kind == Self.kindText else { return nil }
        return String(data: content, encoding: .utf8)
    }

    public func encode() -> Data {
        var data = Data([kind])
        data.append(content)
        return data
    }

    public static func decode(_ data: Data) throws -> ClipboardDataPayload {
        var r = ByteReader(data)
        let kind = try r.u8()
        return ClipboardDataPayload(kind: kind, content: r.rest())
    }
}
