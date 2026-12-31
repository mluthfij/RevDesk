import SwiftUI
import TabMonClientKit
import UniformTypeIdentifiers

/// "File & Terminal": paginated host Home folder + multi-window / split-pane terminal workspace.
struct RemoteView: View {
    @Bindable var remote: RemoteAccessModel
    let close: () -> Void
    @State private var tab = 0

    var body: some View {
        NavigationStack {
            Group {
                if tab == 0 { FilesPane(remote: remote) } else { TerminalsPane(remote: remote) }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Host Screen", systemImage: "display", action: close)
                }
                ToolbarItem(placement: .principal) {
                    Picker("Page", selection: $tab) {
                        Text("Files").tag(0)
                        Text("Terminal").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .overlay(alignment: .bottom) {
                if let toast = remote.infoToast {
                    Text(toast)
                        .font(.callout)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .padding()
                        .task(id: toast) {
                            try? await Task.sleep(for: .seconds(3))
                            if remote.infoToast == toast { remote.infoToast = nil }
                        }
                }
            }
        }
        .onAppear {
            if remote.entries.isEmpty { remote.list(remote.path) }
        }
    }
}

private struct FilesPane: View {
    @Bindable var remote: RemoteAccessModel
    @State private var importing = false
    @State private var newFolder = false
    @State private var folderName = ""
    @State private var renaming: RemoteEntry?
    @State private var newName = ""
    @State private var shareURL: URL?

    var body: some View {
        List {
            if let error = remote.error {
                Text(error).foregroundStyle(.red)
            }
            if let progress = remote.loadingProgress {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(progress).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section(remote.path.isEmpty ? "~" : "~/\(remote.path)") {
                if !remote.path.isEmpty {
                    Button { remote.goUp() } label: { Label("..", systemImage: "arrow.turn.left.up") }
                }
                ForEach(remote.entries) { entry in
                    Button {
                        entry.isDirectory ? remote.open(entry) : remote.download(entry)
                    } label: {
                        HStack {
                            Image(systemName: entry.isDirectory ? "folder.fill" : "doc")
                                .foregroundStyle(entry.isDirectory ? .blue : .secondary)
                            VStack(alignment: .leading) {
                                Text(entry.name).foregroundStyle(.primary)
                                if !entry.isDirectory {
                                    Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .contextMenu {
                        if entry.isDirectory {
                            Button("Open Folder", systemImage: "folder") { remote.open(entry) }
                        } else {
                            Button("Download to Device", systemImage: "arrow.down.circle") { remote.download(entry) }
                        }
                        Button(entry.isDirectory ? "Show in Finder (Mac)" : "Open on Host", systemImage: "macwindow") {
                            remote.openOnMac(entry)
                        }
                        Button("Copy Path", systemImage: "doc.on.doc") { remote.copyPath(entry) }
                        Button("Rename", systemImage: "pencil") {
                            newName = entry.name
                            renaming = entry
                        }
                        Button("Move to Trash", systemImage: "trash", role: .destructive) { remote.trash([entry]) }
                    }
                }
            }
            if !remote.transfers.isEmpty {
                Section("Transfers (saved in Files → RevDesk)") {
                    ForEach(remote.transfers) { t in
                        transferRow(t)
                    }
                }
            }
        }
        .overlay { if remote.loading && remote.loadingProgress == nil { ProgressView() } }
        .refreshable { remote.list(remote.path) }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Toggle(isOn: $remote.showHidden) { Image(systemName: "eye") }
                    .onChange(of: remote.showHidden) { remote.list(remote.path) }
                    .accessibilityLabel("Show hidden files")
                Button("New Folder", systemImage: "folder.badge.plus") {
                    folderName = ""
                    newFolder = true
                }
                Button("Upload", systemImage: "square.and.arrow.up") { importing = true }
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { urls.forEach(remote.upload) }
        }
        .alert("New Folder", isPresented: $newFolder) {
            TextField("Name", text: $folderName)
            Button("Create") { remote.makeFolder(folderName) }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
            Button("Save") { if let entry = renaming { remote.rename(entry, to: newName) } }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Saved on device", isPresented: Binding(get: { remote.finishedDownload != nil }, set: { if !$0 { remote.finishedDownload = nil } })) {
            Button("Open / Share") {
                if let url = remote.finishedDownload?.localURL { shareURL = url }
                remote.finishedDownload = nil
            }
            Button("Close", role: .cancel) { remote.finishedDownload = nil }
        } message: {
            if let dl = remote.finishedDownload {
                Text("\(dl.name) (\(ByteCountFormatter.string(fromByteCount: Int64(dl.done), countStyle: .file)))")
            }
        }
        .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
            if let shareURL { ActivitySheet(url: shareURL) }
        }
    }

    @ViewBuilder
    private func transferRow(_ t: RemoteAccessModel.Transfer) -> some View {
        HStack(spacing: 8) {
            Image(systemName: t.direction == .download ? "arrow.down" : "arrow.up")
            Text(t.name).lineLimit(1)
            Spacer()
            if let failed = t.failed {
                Text(failed).font(.caption).foregroundStyle(t.cancelled ? Color.secondary : Color.red)
            } else if t.finished {
                if let url = t.localURL {
                    Button("Open") { shareURL = url }
                        .font(.caption.bold())
                        .buttonStyle(.bordered)
                }
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                ProgressView(value: t.size == 0 ? 0 : Double(t.done) / Double(t.size)).frame(width: 80)
                Button {
                    remote.cancelTransfer(t)
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Cancel transfer")
            }
        }
    }
}

private struct ActivitySheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

private struct TerminalsPane: View {
    @Bindable var remote: RemoteAccessModel
    @State private var closingWindowIndex: Int?

    var body: some View {
        let _ = remote.layoutRevision
        VStack(spacing: 0) {
            // Window tabs + split pane controls (matching TerminalWorkspace.java)
            HStack(spacing: 4) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 4) {
                            ForEach(0..<remote.layout.windowCount, id: \.self) { index in
                                let active = index == remote.layout.activeWindowIndex
                                Text(remote.windowTitle(at: index))
                                    .font(.caption.weight(active ? .bold : .regular))
                                    .foregroundStyle(active ? Color.orange : Color.secondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(active ? Color(white: 0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                                    .id(index)
                                    .onTapGesture { remote.activateWindow(at: index) }
                                    .onLongPressGesture { closingWindowIndex = index }
                            }
                            Button {
                                remote.newWindow()
                            } label: {
                                Image(systemName: "plus")
                                    .font(.caption.bold())
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                            }
                            .disabled(!remote.canOpenTerminal)
                            .accessibilityLabel("New terminal window")
                        }
                    }
                    .onChange(of: remote.layout.activeWindowIndex) { _, idx in
                        withAnimation { proxy.scrollTo(idx, anchor: .center) }
                    }
                }

                Divider().frame(height: 20)
                Button { remote.splitActive(sideBySide: true) } label: { Image(systemName: "rectangle.split.2x1") }
                    .disabled(!remote.canOpenTerminal || !remote.splitCapable)
                    .accessibilityLabel("Split Right")
                Button { remote.splitActive(sideBySide: false) } label: { Image(systemName: "rectangle.split.1x2") }
                    .disabled(!remote.canOpenTerminal || !remote.splitCapable)
                    .accessibilityLabel("Split Down")
                Button { remote.closeActivePane() } label: { Image(systemName: "xmark") }
                    .disabled(remote.layout.windowCount == 0)
                    .accessibilityLabel("Close Pane")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(Color(white: 0.08))

            Divider()

            if let window = remote.layout.activeWindow {
                SplitNodeView(node: window.root, remote: remote, multiPane: remote.layout.panes(in: remote.layout.activeWindowIndex).count > 1)
            } else {
                ContentUnavailableView("No terminal open", systemImage: "terminal",
                                       description: Text("Tap + above to open a shell on your host."))
            }

            // Full extra-keys row matching RemotePanel.java
            extraKeysBar
        }
        .alert("Close terminal window?", isPresented: Binding(get: { closingWindowIndex != nil }, set: { if !$0 { closingWindowIndex = nil } })) {
            Button("Close", role: .destructive) {
                if let idx = closingWindowIndex { remote.closeWindow(at: idx) }
                closingWindowIndex = nil
            }
            Button("Cancel", role: .cancel) { closingWindowIndex = nil }
        }
        .onAppear { remote.ensureInitialTerminal() }
    }

    private var extraKeysBar: some View {
        let _ = remote.layoutRevision
        let active = remote.activeTerminal
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                keyBtn("ESC") { active?.type(.escape) }
                keyBtn("TAB") { active?.type("\t") }
                keyBtn("CTRL", highlighted: active?.ctrlLatched == true) { active?.toggleCtrl() }
                keyBtn("ALT", highlighted: active?.altLatched == true) { active?.toggleAlt() }
                keyBtn("←") { active?.type(.left) }
                keyBtn("↓") { active?.type(.down) }
                keyBtn("↑") { active?.type(.up) }
                keyBtn("→") { active?.type(.right) }
                keyBtn("HOME") { active?.type(.home) }
                keyBtn("END") { active?.type(.end) }
                keyBtn("PGUP") { active?.type(.pageUp) }
                keyBtn("PGDN") { active?.type(.pageDown) }
                keyBtn("^C") { active?.sendRaw(Data([0x03])) }
                ForEach(["|", "~", "/", "-", "_", "$", "*", "&", ">"], id: \.self) { sym in
                    keyBtn(sym) { active?.type(sym) }
                }
                keyBtn("Paste") {
                    if let text = UIPasteboard.general.string { active?.paste(text) }
                }
                keyBtn("Copy Screen") {
                    if let text = active?.screenText() {
                        UIPasteboard.general.string = text
                        remote.infoToast = "Terminal screen copied."
                    }
                }
                keyBtn("A−") { remote.adjustFontSize(by: -1) }
                keyBtn("A+") { remote.adjustFontSize(by: 1) }
                keyBtn("⌨") { remote.requestShowKeyboard() }
                keyBtn("New Shell") { remote.restartActive() }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .background(Color(white: 0.11))
    }

    private func keyBtn(_ label: String, highlighted: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.caption.monospaced().weight(.semibold))
                .foregroundStyle(highlighted ? Color.orange : Color.white)
                .padding(.horizontal, 10)
                .frame(minWidth: 40, minHeight: 34)
                .background(highlighted ? Color.orange.opacity(0.2) : Color(white: 0.2), in: RoundedRectangle(cornerRadius: 6))
        }
    }
}

/// Recursive SwiftUI view for `TerminalLayout.Node` binary split trees with draggable divider.
private struct SplitNodeView: View {
    let node: TerminalLayout.Node
    @Bindable var remote: RemoteAccessModel
    let multiPane: Bool

    var body: some View {
        let _ = remote.layoutRevision
        if let paneId = node.paneId, let terminal = remote.terminalsById[paneId] {
            let isActive = remote.layout.activePane == paneId
            ZStack(alignment: .top) {
                TerminalScreen(
                    terminal: terminal,
                    theme: remote.theme,
                    fontSize: remote.terminalFontSize,
                    isActivePane: isActive,
                    keyboardRequestToken: isActive ? remote.keyboardRequestToken : 0,
                    onActivate: { remote.activatePane(paneId) },
                    onPinchFont: { delta in remote.adjustFontSize(by: delta) },
                    onShortcut: { code, shift in remote.handleShortcut(keyCode: code, shift: shift) }
                )
                if let status = terminal.exited {
                    Text(status < 0 ? "Host refused to open terminal." : "Shell finished (status \(status)).")
                        .font(.caption)
                        .padding(8)
                        .background(.thinMaterial, in: Capsule())
                        .padding(8)
                }
            }
            .overlay(
                Rectangle().stroke(multiPane ? (isActive ? Color.orange : Color(white: 0.28)) : Color.clear, lineWidth: 2)
            )
        } else if let first = node.first, let second = node.second {
            GeometryReader { geo in
                let total = node.sideBySide ? geo.size.width : geo.size.height
                let dividerSize: CGFloat = 6
                let firstSize = max(64, min(total - 64 - dividerSize, total * node.ratio))
                let secondSize = max(0, total - firstSize - dividerSize)
                let drag = DragGesture(minimumDistance: 2)
                    .onChanged { value in
                        let delta = node.sideBySide ? value.location.x : value.location.y
                        let clamped = max(0.15, min(0.85, Double(delta / max(1, total))))
                        node.ratio = clamped
                        remote.layoutRevision &+= 1
                    }

                if node.sideBySide {
                    HStack(spacing: 0) {
                        SplitNodeView(node: first, remote: remote, multiPane: multiPane)
                            .frame(width: firstSize)
                        Color(white: 0.22)
                            .frame(width: dividerSize)
                            .contentShape(Rectangle())
                            .gesture(drag)
                        SplitNodeView(node: second, remote: remote, multiPane: multiPane)
                            .frame(width: secondSize)
                    }
                } else {
                    VStack(spacing: 0) {
                        SplitNodeView(node: first, remote: remote, multiPane: multiPane)
                            .frame(height: firstSize)
                        Color(white: 0.22)
                            .frame(height: dividerSize)
                            .contentShape(Rectangle())
                            .gesture(drag)
                        SplitNodeView(node: second, remote: remote, multiPane: multiPane)
                            .frame(height: secondSize)
                    }
                }
            }
        }
    }
}
