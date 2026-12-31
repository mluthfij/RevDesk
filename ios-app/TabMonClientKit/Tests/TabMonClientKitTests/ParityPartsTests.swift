import Foundation
import RevDeskCore
import TabMonClientKit
import Testing

struct ParityPartsTests {
    @Test func hostDirectoryStatusesAndAliases() {
        #expect(!HostDirectory.shouldAutoConnect(migrated: false, storedValue: true))
        #expect(!HostDirectory.shouldAutoConnect(migrated: true, storedValue: false))
        #expect(HostDirectory.shouldAutoConnect(migrated: true, storedValue: true))

        #expect(HostDirectory.statusOf(connected: true, discoveredOnLan: false, kind: "LAN") == .connected)
        #expect(HostDirectory.statusOf(connected: false, discoveredOnLan: true, kind: "LAN") == .online)
        #expect(HostDirectory.statusOf(connected: false, discoveredOnLan: false, kind: "WSS") == .saved)
        #expect(HostDirectory.statusOf(connected: false, discoveredOnLan: false, kind: "VPN") == .saved)
        #expect(HostDirectory.statusOf(connected: false, discoveredOnLan: false, kind: "USB") == .saved)
        #expect(HostDirectory.statusOf(connected: false, discoveredOnLan: false, kind: "LAN") == .offline)

        let aliases = HostDirectory.withAlias([:], hostIdHex: "AABB", rawAlias: "  Work\tMac  ")
        #expect(HostDirectory.resolveDisplayName(hostIdHex: "aabb", fallbackName: "Original", aliases: aliases) == "Work Mac")
        let cleared = HostDirectory.withAlias(aliases, hostIdHex: "aabb", rawAlias: "   ")
        #expect(HostDirectory.resolveDisplayName(hostIdHex: "aabb", fallbackName: "Original", aliases: cleared) == "Original")
        #expect(HostDirectory.endpointSummary(host: "127.0.0.1", port: 47_910, kind: "USB") == "USB cable · :47910")
        #expect(HostDirectory.endpointSummary(host: "fd00::1", port: 47_910, kind: "VPN") == "VPN · [fd00::1]:47910")
    }

    @Test func clipboardSyncBaselineAndMessages() {
        var sent: [String] = []
        let sync = ClipboardSync { text in
            sent.append(text)
            return true
        }
        #expect(sync.sendNow("hi") == .notReady)
        sync.setLinkUp(true)
        #expect(sync.sendNow("hi") == .oldHost)
        sync.onStatus(fromTablet: false)
        #expect(sync.sendNow("hi") == .switchedOff)
        sync.onStatus(fromTablet: true)
        #expect(!sync.isNewClip(changeCount: 10)) // first look sets baseline only
        #expect(!sync.isNewClip(changeCount: 10))
        #expect(sync.isNewClip(changeCount: 11))
        #expect(sync.offer("hello") == .sent)
        #expect(sync.offer("hello") == .same)
        #expect(sync.sendNow("") == .empty)
        #expect(sync.sendNow(String(repeating: "a", count: ClipboardDataPayload.maxContentBytes + 1)) == .tooLong)
        #expect(sent == ["hello"])
    }

    @Test func macKeyRowStickyModifiers() {
        let row = MacKeyRow()
        #expect(row.tap(.command) == .once)
        let presses = row.tap(keyCode: MacKeyRow.keyC)
        #expect(presses.count == 4)
        #expect(presses[0] == .init(down: true, keyCode: 55, modifiers: .command))
        #expect(presses[1] == .init(down: true, keyCode: MacKeyRow.keyC, modifiers: .command))
        #expect(presses[2] == .init(down: false, keyCode: MacKeyRow.keyC, modifiers: .command))
        #expect(presses[3] == .init(down: false, keyCode: 55, modifiers: []))
        #expect(row.state(.command) == .off)

        #expect(row.tap(.shift) == .once)
        #expect(row.tap(.shift) == .locked)
        _ = row.tap(keyCode: MacKeyRow.keyA)
        #expect(row.state(.shift) == .locked)
        row.clear()
        #expect(!row.anyArmed)

        #expect(MacKeyRow.key(for: "A")?.code == MacKeyRow.keyA)
        #expect(MacKeyRow.key(for: "A")?.needsShift == true)
        #expect(MacKeyRow.key(for: "a")?.needsShift == false)
    }

    @Test func terminalLayoutWindowsAndSplits() {
        let layout = TerminalLayout()
        let p1 = layout.addWindow()
        #expect(layout.windowCount == 1)
        #expect(layout.paneCount == 1)
        let p2 = layout.split(paneId: p1, sideBySide: true)!
        #expect(layout.activePane == p2)
        #expect(layout.panes(in: 0) == [p1, p2])
        #expect(layout.neighbour(delta: 1) == p1)
        let p3 = layout.addWindow()
        #expect(layout.windowCount == 2)
        layout.cycleWindow(delta: -1)
        #expect(layout.activeWindowIndex == 0)
        layout.remove(paneId: p2)
        #expect(layout.paneCount == 2)
        #expect(layout.activePane == p1)
        layout.remove(paneId: p3)
        #expect(layout.windowCount == 1)
        #expect(TerminalLayout.tabTitle("user@mac:~/Projects/revdesk") == "~/Projects/revdesk")
        #expect(TerminalLayout.tabTitle("") == "Shell")
    }

    @Test func keyboardPanAndTerminalScreenText() {
        #expect(KeyboardPan.target(tapY: 500, keyboardTop: 400, margin: 20, currentPan: 0, limit: 300) == -120)
        #expect(KeyboardPan.target(tapY: 300, keyboardTop: 400, margin: 20, currentPan: 0, limit: 300) == 0)
        #expect(KeyboardPan.clamp(-500, limit: 200) == -200)

        let em = TerminalEmulator(columns: 20, rows: 4)
        em.feed(Data("hello\r\nworld".utf8))
        #expect(em.screenText() == "hello\nworld")
    }
}
