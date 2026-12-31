import Foundation
import Observation
import TabMonClientKit

/// One shell on the host and the screen it draws on iPhone/iPad.
@MainActor
@Observable
final class RemoteTerminal: Identifiable {
    let id = UUID()
    @ObservationIgnored let emulator: TerminalEmulator
    /// The host's id for the shell, once opened.
    var shellId: UInt16?
    var awaitingOpen = false
    /// Exit status once finished (-1: host refused to open one).
    var exited: Int?
    var title = "zsh"
    var ctrlLatched = false
    var altLatched = false

    @ObservationIgnored var send: ((Data) -> Void)?
    @ObservationIgnored var resize: ((Int, Int) -> Void)?
    @ObservationIgnored var onChange: (() -> Void)?

    init(columns: Int, rows: Int) {
        emulator = TerminalEmulator(columns: columns, rows: rows)
        emulator.onResponse = { [weak self] reply in
            MainActor.assumeIsolated { self?.send?(reply) }
        }
    }

    func receive(_ data: Data) {
        emulator.feed(data)
        if !emulator.title.isEmpty && emulator.title != title { title = emulator.title }
        changed()
    }

    func changed() { onChange?() }

    /// Connection dropped: the shell keeps running on the host until reattach.
    func detach() { awaitingOpen = false }

    func toggleCtrl() {
        ctrlLatched.toggle()
        changed()
    }

    func toggleAlt() {
        altLatched.toggle()
        changed()
    }

    func clearLatches() {
        if ctrlLatched || altLatched {
            ctrlLatched = false
            altLatched = false
            changed()
        }
    }

    func type(_ text: String) {
        guard shellId != nil else { return }
        if text.count == 1, let scalar = text.unicodeScalars.first {
            if ctrlLatched, let code = TerminalUIView.controlCode(for: scalar) {
                clearLatches()
                send?(Data([code]))
                return
            }
            if altLatched {
                clearLatches()
                send?(Data(("\u{1B}" + text).utf8))
                return
            }
        }
        send?(Data(text.utf8))
    }

    func type(_ key: TerminalEmulator.Key) {
        guard shellId != nil else { return }
        clearLatches()
        send?(emulator.bytes(for: key))
    }

    func sendRaw(_ data: Data) {
        guard shellId != nil else { return }
        clearLatches()
        send?(data)
    }

    func paste(_ text: String) {
        guard shellId != nil else { return }
        clearLatches()
        send?(emulator.paste(text))
    }

    func screenText(scrollOffset: Int = 0) -> String {
        emulator.screenText(scrollOffset: scrollOffset)
    }

    func setSize(columns: Int, rows: Int) {
        guard columns != emulator.columns || rows != emulator.rows else { return }
        emulator.resize(columns: columns, rows: rows)
        resize?(emulator.columns, emulator.rows)
        changed()
    }
}
