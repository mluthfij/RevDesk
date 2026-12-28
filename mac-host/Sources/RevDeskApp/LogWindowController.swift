import AppKit

/// Minimal floating read-only log viewer opened on demand from the menu bar popover.
final class LogWindowController: NSWindowController {
    private let textView = NSTextView()
    private let scrollView = NSScrollView()
    private let onClear: () -> Void

    init(initialLines: [String], onClear: @escaping () -> Void) {
        self.onClear = onClear
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 360),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Log RevDesk"
        window.center()
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildContent(initialLines: initialLines)
    }

    required init?(coder: NSCoder) { nil }

    func appendLine(_ line: String) {
        guard let storage = textView.textStorage else { return }
        let atBottom = scrollView.contentView.bounds.maxY >= (textView.bounds.height - 24)
        let prefix = storage.length > 0 ? "\n" : ""
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.labelColor,
        ]
        storage.append(NSAttributedString(string: prefix + line, attributes: attrs))
        if atBottom {
            textView.scrollToEndOfDocument(nil)
        }
    }

    private func buildContent(initialLines: [String]) {
        guard let content = window?.contentView else { return }

        textView.isEditable = false
        textView.isSelectable = true
        textView.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.textColor = .labelColor
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 10, height: 10)
        textView.string = initialLines.joined(separator: "\n")

        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.documentView = textView
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let copyButton = NSButton(title: "Salin Semua", target: self, action: #selector(copyAll))
        let clearButton = NSButton(title: "Bersihkan", target: self, action: #selector(clearAll))
        for b in [copyButton, clearButton] {
            b.bezelStyle = .rounded
            b.controlSize = .small
        }

        let bar = NSStackView(views: [clearButton, NSView(), copyButton])
        bar.orientation = .horizontal
        bar.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        bar.translatesAutoresizingMaskIntoConstraints = false

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(scrollView)
        content.addSubview(divider)
        content.addSubview(bar)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: content.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: divider.topAnchor),

            divider.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bar.topAnchor),

            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])

        textView.scrollToEndOfDocument(nil)
    }

    @objc private func copyAll() {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(textView.string, forType: .string)
    }

    @objc private func clearAll() {
        textView.string = ""
        onClear()
    }
}
