import AppKit
import Foundation
import RevDeskCore

/// The Mac's side of "Clipboard tablet ke Mac": tells the connected tablet whether the Mac takes its
/// clipboard, and puts the text the tablet copied on the Mac's clipboard, ready for ⌘V.
///
/// Main queue only (NSPasteboard and the session state live there).
public final class TabletClipboard {
    /// What the last copy from the tablet put on the Mac's clipboard. The text itself is never kept.
    public struct Received: Equatable, Sendable {
        public var characters: Int
        public var date: Date

        public init(characters: Int, date: Date) {
            self.characters = characters
            self.date = date
        }
    }

    private let pasteboard: NSPasteboard
    private(set) var enabled: Bool
    /// Sends to the connected tablet; nil when none is connected or its app has no clipboard support.
    private var send: ((ControlFrame) -> Void)?

    /// `pasteboard` is the Mac's clipboard; tests pass a private one.
    public init(enabled: Bool, pasteboard: NSPasteboard = .general) {
        self.enabled = enabled
        self.pasteboard = pasteboard
    }

    /// A tablet that declared `ClientCapabilitiesExt.clipboard` connected: it learns at once whether
    /// the Mac takes its clipboard, and again whenever the switch changes.
    func sessionStarted(send: @escaping (ControlFrame) -> Void) {
        self.send = send
        sendStatus()
    }

    func sessionEnded() {
        send = nil
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        sendStatus()
    }

    /// One `clipboardData` payload from the tablet. Returns what landed on the Mac's clipboard, or nil
    /// when nothing did: the switch is off, no tablet session, an empty text, or a kind this host does
    /// not know (a later tablet may send images).
    func handle(_ payload: Data, now: Date = Date()) -> Received? {
        guard send != nil else { return nil }
        guard enabled else {
            Log.info("Clipboard dari tablet diabaikan: \"Clipboard tablet ke Mac\" dimatikan di menu RevDesk.")
            return nil
        }
        let data: ClipboardDataPayload
        do {
            data = try ClipboardDataPayload.decode(payload)
        } catch {
            Log.warn("Clipboard dari tablet rusak: \(error)")
            return nil
        }
        guard let text = data.text else {
            Log.warn("Clipboard dari tablet berjenis \(data.kind) yang belum dikenal Mac ini; dilewati.")
            return nil
        }
        guard !text.isEmpty else { return nil }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        return Received(characters: text.count, date: now)
    }

    private func sendStatus() {
        send?(ControlFrame(type: .clipboardStatus, payload: ClipboardStatusPayload(fromTablet: enabled).encode()))
    }
}
