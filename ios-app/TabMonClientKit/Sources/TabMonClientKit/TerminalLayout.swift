import Foundation

/// Multi-window + recursive binary split-pane layout for remote terminals, matching Android's
/// `TerminalLayout.java`. Pure Swift so it can be unit-tested on macOS.
public final class TerminalLayout {
    public final class Node: Identifiable {
        public let id: UUID = UUID()
        public let paneId: UUID?
        public var sideBySide = true
        public var ratio = 0.5
        public var first: Node?
        public var second: Node?
        public weak var parent: Node?

        init(paneId: UUID?) {
            self.paneId = paneId
        }

        public var isPane: Bool { paneId != nil }
    }

    public final class Window: Identifiable {
        public let id: UUID = UUID()
        public var root: Node
        public var activePane: UUID

        init(paneId: UUID) {
            self.root = Node(paneId: paneId)
            self.activePane = paneId
        }
    }

    public private(set) var windows: [Window] = []
    public private(set) var activeWindowIndex = 0

    public init() {}

    public var windowCount: Int { windows.count }
    public var activeWindow: Window? { windows.indices.contains(activeWindowIndex) ? windows[activeWindowIndex] : nil }
    public var activePane: UUID? { activeWindow?.activePane }

    public var paneCount: Int {
        windows.reduce(0) { $0 + count($1.root) }
    }

    @discardableResult
    public func addWindow(paneId: UUID = UUID()) -> UUID {
        let w = Window(paneId: paneId)
        windows.append(w)
        activeWindowIndex = windows.count - 1
        return paneId
    }

    @discardableResult
    public func split(paneId: UUID, sideBySide: Bool, newPaneId: UUID = UUID()) -> UUID? {
        guard let windowIdx = windowIndex(of: paneId) else { return nil }
        let w = windows[windowIdx]
        guard let leaf = find(w.root, paneId) else { return nil }
        let splitNode = Node(paneId: nil)
        splitNode.sideBySide = sideBySide
        let added = Node(paneId: newPaneId)
        replace(in: w, old: leaf, with: splitNode)
        splitNode.first = leaf
        splitNode.second = added
        leaf.parent = splitNode
        added.parent = splitNode
        w.activePane = newPaneId
        activeWindowIndex = windowIdx
        return newPaneId
    }

    public func remove(paneId: UUID) {
        guard let index = windowIndex(of: paneId) else { return }
        let w = windows[index]
        guard let leaf = find(w.root, paneId) else { return }
        if leaf === w.root {
            windows.remove(at: index)
            if index < activeWindowIndex || activeWindowIndex >= windows.count {
                activeWindowIndex = max(0, activeWindowIndex - 1)
            }
            return
        }
        guard let splitNode = leaf.parent else { return }
        let wasFirst = splitNode.first === leaf
        let sibling = wasFirst ? splitNode.second : splitNode.first
        guard let sibling else { return }
        replace(in: w, old: splitNode, with: sibling)
        if w.activePane == paneId {
            w.activePane = wasFirst ? firstPane(sibling) : lastPane(sibling)
        }
    }

    public func activate(paneId: UUID) {
        guard let index = windowIndex(of: paneId) else { return }
        activeWindowIndex = index
        windows[index].activePane = paneId
    }

    public func activateWindow(index: Int) {
        guard windows.indices.contains(index) else { return }
        activeWindowIndex = index
    }

    public func cycleWindow(delta: Int) {
        guard !windows.isEmpty else { return }
        activeWindowIndex = ((activeWindowIndex + delta) % windows.count + windows.count) % windows.count
    }

    public func neighbour(delta: Int) -> UUID? {
        guard let active = activePane, windows.indices.contains(activeWindowIndex) else { return nil }
        let order = panes(in: activeWindowIndex)
        guard let at = order.firstIndex(of: active), !order.isEmpty else { return nil }
        return order[((at + delta) % order.count + order.count) % order.count]
    }

    public func panes(in windowIndex: Int) -> [UUID] {
        guard windows.indices.contains(windowIndex) else { return [] }
        var out: [UUID] = []
        collect(windows[windowIndex].root, into: &out)
        return out
    }

    public func windowIndex(of paneId: UUID) -> Int? {
        windows.firstIndex { find($0.root, paneId) != nil }
    }

    public func clear() {
        windows.removeAll()
        activeWindowIndex = 0
    }

    /// Shows the folder part of `"user@host:folder"`, or the title itself.
    public static func tabTitle(_ title: String?) -> String {
        let trimmed = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Shell" }
        if let at = trimmed.firstIndex(of: "@"), let colon = trimmed[at...].firstIndex(of: ":") {
            let folder = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !folder.isEmpty { return folder }
        }
        return trimmed
    }

    private func count(_ node: Node) -> Int {
        if node.isPane { return 1 }
        return (node.first.map(count) ?? 0) + (node.second.map(count) ?? 0)
    }

    private func collect(_ node: Node, into out: inout [UUID]) {
        if let id = node.paneId {
            out.append(id)
        } else {
            if let f = node.first { collect(f, into: &out) }
            if let s = node.second { collect(s, into: &out) }
        }
    }

    private func find(_ node: Node, _ id: UUID) -> Node? {
        if node.paneId == id { return node }
        if let f = node.first, let hit = find(f, id) { return hit }
        if let s = node.second, let hit = find(s, id) { return hit }
        return nil
    }

    private func firstPane(_ node: Node) -> UUID {
        if let id = node.paneId { return id }
        return firstPane(node.first!)
    }

    private func lastPane(_ node: Node) -> UUID {
        if let id = node.paneId { return id }
        return lastPane(node.second!)
    }

    private func replace(in window: Window, old: Node, with replacement: Node) {
        let parent = old.parent
        replacement.parent = parent
        guard let parent else {
            window.root = replacement
            return
        }
        if parent.first === old {
            parent.first = replacement
        } else {
            parent.second = replacement
        }
    }
}
