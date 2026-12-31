import GameController
import SwiftUI
import TabMonClientKit

/// The host's screen with overlays: status, lock badge, floating keyboard button, HUD, and typing bar.
struct SessionView: View {
    @Bindable var model: SessionModel

    var body: some View {
        ZStack {
            VideoScreen(model: model).ignoresSafeArea()

            if !model.firstFrameShown {
                StatusOverlay(model: model)
            }

            VStack {
                HStack {
                    Spacer()
                    if model.lockState.isLocked {
                        Button {
                            model.setLock(false)
                        } label: {
                            Label(model.lockState == .lockedKeyboardOpen
                                  ? "Mac trackpad locked · keyboard open"
                                  : "Mac locked · tap to unlock",
                                  systemImage: "lock.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .padding(8)
                    }
                    Button {
                        model.hudVisible.toggle()
                    } label: {
                        Image(systemName: "chevron.down.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white.opacity(0.4))
                            .padding(10)
                    }
                    .accessibilityLabel("RevDesk Menu")
                }
                Spacer()
            }

            // Floating keyboard button (matches Android's kbdFab).
            if model.keyboardActive && !model.keyboardBarVisible && model.firstFrameShown {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Button {
                            model.keyboardBarVisible = true
                        } label: {
                            Image(systemName: "keyboard")
                                .font(.title3)
                                .foregroundStyle(.white)
                                .frame(width: 48, height: 48)
                                .background(.black.opacity(0.55), in: Circle())
                                .overlay(Circle().stroke(.white.opacity(0.25)))
                        }
                        .padding(.trailing, 18)
                        .padding(.bottom, 18)
                        .accessibilityLabel("Show keyboard bar")
                    }
                }
            }

            if model.hudVisible {
                HudView(model: model)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            if model.keyboardBarVisible {
                VStack {
                    Spacer()
                    KeyboardBar(model: model)
                }
            }

            if let toast = model.toast {
                VStack {
                    Text(toast)
                        .font(.callout)
                        .padding(12)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                        .padding(.top, 44)
                        .padding(.horizontal)
                    Spacer()
                }
                .task(id: toast) {
                    try? await Task.sleep(for: .seconds(4))
                    if model.toast == toast { model.toast = nil }
                }
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.hudVisible)
        .persistentSystemOverlays(.hidden)
        .statusBarHidden()
        .fullScreenCover(isPresented: Binding(get: { model.remote.isShowing }, set: { if !$0 { model.closeRemote() } })) {
            RemoteView(remote: model.remote) { model.closeRemote() }
        }
    }
}

private struct StatusOverlay: View {
    let model: SessionModel

    var body: some View {
        VStack(spacing: 12) {
            ProgressView().tint(.white)
            switch model.phase {
            case .connecting(let text): Text(text)
            case .streaming:
                Text("Connected (\(model.stats.transport)). Waiting for frames…")
                Text("If macOS asks how to use the RevDesk display, choose Extend.")
                    .font(.caption)
            case .idle: EmptyView()
            }
            Button("Disconnect") { model.disconnect() }
                .buttonStyle(.bordered)
                .tint(.white)
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .padding(24)
        .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 16))
    }
}

/// Opened with a three-finger tap or the corner chevron.
private struct HudView: View {
    @Bindable var model: SessionModel

    var body: some View {
        VStack {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(format: "%@  %d fps req  %.1f Mbps · RTT %d ms · display %.0f fps · %dx%d",
                            model.stats.transport, model.currentFps, model.stats.mbps,
                            model.stats.rttMs, model.stats.fps,
                            Int(model.videoSize.width), Int(model.videoSize.height)))
                    .font(.caption.monospacedDigit())
                Text(statusLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Button("Disconnect", systemImage: "xmark.circle") { model.disconnect() }
                        Button(model.settings.trackpadMode ? "Mode: Trackpad" : "Mode: Touch",
                               systemImage: model.settings.trackpadMode ? "rectangle.and.hand.point.up.left" : "hand.tap") {
                            model.setTrackpadMode(!model.settings.trackpadMode)
                        }
                        if model.touchDrivesMac {
                            Button(model.settings.keyboardEnabled ? "Keyboard: On" : "Keyboard: Off",
                                   systemImage: "keyboard") {
                                model.setKeyboardEnabled(!model.settings.keyboardEnabled)
                            }
                            Button("Type Bar", systemImage: "character.cursor.ibeam") {
                                model.hudVisible = false
                                model.keyboardBarVisible = true
                            }
                        }
                        if model.remote.allowed {
                            Button("File & Terminal", systemImage: "folder") { model.openRemote() }
                        }
                        if model.audioState != .unavailable {
                            Button(model.settings.audio ? "Audio: On" : "Audio: Off",
                                   systemImage: model.settings.audio ? "speaker.wave.2" : "speaker.slash") {
                                model.setAudio(!model.settings.audio)
                            }
                        }
                        if model.lockState != .unavailable {
                            Button(model.lockState.isLocked ? "Unlock Mac" : "Lock Mac",
                                   systemImage: model.lockState.isLocked ? "lock.open" : "lock") {
                                model.setLock(!model.lockState.isLocked)
                            }
                        }
                        if model.clipboardToMac {
                            Button("Clipboard → Host", systemImage: "doc.on.clipboard") { model.sendClipboard() }
                        }
                        Button(model.settings.zoom ? "Zoom: On" : "Zoom: Off", systemImage: "plus.magnifyingglass") {
                            model.setZoomEnabled(!model.settings.zoom)
                        }
                        Button("−") { model.stepZoom(-0.5) }
                            .disabled(!model.settings.zoom || model.zoomScale <= 1.01)
                        Button(String(format: "%.1f×", model.zoomScale)) { model.resetZoom() }
                            .disabled(model.zoomScale <= 1.01)
                        Button("+") { model.stepZoom(0.5) }
                            .disabled(!model.settings.zoom || model.zoomScale >= 4.0)
                        Button("\(model.currentFps) fps") { model.cycleFps() }
                        Button(AppSettings.formatBitrate(model.currentBitrateKbps)) { model.cycleBitrate() }
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding()
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding()
            Spacer()
        }
    }

    private var statusLine: String {
        var parts = ["VideoToolbox H.264 (HW)"]
        switch model.inputState {
        case .active: parts.append("touch: active")
        case .dryRun: parts.append("touch: test mode")
        case .needsPermission: parts.append("touch: needs Accessibility permission on host")
        case .unavailable: parts.append(model.settings.touchControl ? "touch: unavailable" : "touch: off")
        }
        if model.micActive { parts.append("mic: live") }
        if model.cameraActive { parts.append("cam: live") }
        if model.stats.dropped > 0 { parts.append("dropped: \(model.stats.dropped)") }
        if model.stats.gaps > 0 { parts.append("lost: \(model.stats.gaps)") }
        if GCKeyboard.coalesced != nil && model.hostTakesHardwareKeys { parts.append("kbd: direct") }
        return parts.joined(separator: " · ")
    }
}

/// Virtual keyboard compose bar matching Android's `keyboard_bar.xml` + `MacKeyRow`:
/// sticky `⌃ ⌥ ⇧ ⌘` (or Windows `Ctrl Alt Shift Win`), shortcuts, arrows, and "Type directly".
private struct KeyboardBar: View {
    @Bindable var model: SessionModel
    @State private var text = ""
    @State private var directSentinel = "\u{200B}"
    @State private var isEditingDirect = false
    @FocusState private var focused: Bool

    private var win: Bool { model.hostIsWindows }
    private var rawMode: Bool { model.hostTakesHardwareKeys && (model.settings.keyboardDirect || model.macKeys.anyArmed) }

    var body: some View {
        let _ = model.macKeyRowRevision
        VStack(spacing: 6) {
            if model.hostTakesHardwareKeys {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        modButton(win ? "Ctrl" : "⌃", .control)
                        modButton(win ? "Alt" : "⌥", .option)
                        modButton(win ? "Shift" : "⇧", .shift)
                        modButton(win ? "Win" : "⌘", .command)
                        Divider().frame(height: 20)
                        Button("esc") { model.sendMacKey(MacKeyRow.keyEscape) }
                        Button("tab") { model.sendMacKey(MacKeyRow.keyTab) }
                        Divider().frame(height: 20)
                        Button("←") { model.sendMacKey(MacKeyRow.keyLeft) }
                        Button("↑") { model.sendMacKey(MacKeyRow.keyUp) }
                        Button("↓") { model.sendMacKey(MacKeyRow.keyDown) }
                        Button("→") { model.sendMacKey(MacKeyRow.keyRight) }
                        Divider().frame(height: 20)
                        Button(win ? "Ctrl+C" : "⌘C") { model.sendMacKey(MacKeyRow.keyC, extra: win ? .control : .command) }
                        Button(win ? "Ctrl+V" : "⌘V") { model.sendMacKey(MacKeyRow.keyV, extra: win ? .control : .command) }
                        Button(win ? "Ctrl+Z" : "⌘Z") { model.sendMacKey(MacKeyRow.keyZ, extra: win ? .control : .command) }
                        Button(win ? "Ctrl+A" : "⌘A") { model.sendMacKey(MacKeyRow.keyA, extra: win ? .control : .command) }
                        Divider().frame(height: 20)
                        Button("Type directly") {
                            model.settings.keyboardDirect.toggle()
                            text = model.settings.keyboardDirect ? directSentinel : ""
                        }
                        .tint(model.settings.keyboardDirect ? .green : nil)
                        .buttonStyle(.borderedProminent)
                    }
                    .buttonStyle(.bordered)
                    .font(.caption.weight(.medium))
                }
            }

            HStack(spacing: 8) {
                TextField(
                    rawMode
                        ? (win ? "Keystrokes go directly to Windows…" : "Keystrokes go directly to Mac…")
                        : (win ? "Type text for Windows…" : "Type text for Mac…"),
                    text: $text
                )
                .textFieldStyle(.roundedBorder)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($focused)
                .onChange(of: text) { oldValue, newValue in
                    guard rawMode, !isEditingDirect else { return }
                    isEditingDirect = true
                    defer { isEditingDirect = false }
                    if model.settings.keyboardDirect {
                        if newValue.count < oldValue.count {
                            model.sendMacKey(MacKeyRow.keyDelete)
                        } else if newValue.count > oldValue.count {
                            let added = String(newValue.dropFirst(oldValue.count)).replacingOccurrences(of: directSentinel, with: "")
                            if !added.isEmpty { model.sendTypedDirect(added) }
                        }
                        text = directSentinel
                    } else if model.macKeys.anyArmed && !newValue.isEmpty {
                        model.sendTypedDirect(newValue)
                        text = ""
                    }
                }
                .onSubmit {
                    if rawMode {
                        model.sendMacKey(MacKeyRow.keyReturn)
                    } else {
                        model.client.sendText(text, submitEnter: true)
                        text = ""
                    }
                    focused = true
                }

                if !model.settings.keyboardDirect {
                    Button("Send") {
                        model.client.sendText(text, submitEnter: false)
                        text = ""
                    }
                    .disabled(text.isEmpty)
                }
                Button {
                    if model.hostTakesHardwareKeys && (rawMode || text.isEmpty) {
                        model.sendMacKey(MacKeyRow.keyDelete)
                    } else if text.isEmpty {
                        model.client.sendKey(.backspace)
                    } else {
                        text.removeLast()
                    }
                } label: { Image(systemName: "delete.left") }

                Button {
                    if model.hostTakesHardwareKeys && (rawMode || text.isEmpty) {
                        model.sendMacKey(MacKeyRow.keyReturn)
                    } else if text.isEmpty {
                        model.client.sendKey(.returnKey)
                    } else {
                        model.client.sendText(text, submitEnter: true)
                        text = ""
                    }
                } label: { Image(systemName: "return") }

                Button {
                    model.closeKeyboardBar()
                } label: { Image(systemName: "xmark") }
            }
            .buttonStyle(.bordered)
        }
        .padding(10)
        .background(.ultraThinMaterial)
        .onAppear {
            text = model.settings.keyboardDirect ? directSentinel : ""
            focused = true
        }
    }

    private func modButton(_ label: String, _ mod: MacKeyRow.Modifier) -> some View {
        let state = model.macKeys.state(mod)
        return Button {
            model.tapModifier(mod)
        } label: {
            Text(label)
                .underline(state == .locked)
        }
        .buttonStyle(.borderedProminent)
        .tint(state == .locked ? .blue : (state == .once ? .cyan : .gray.opacity(0.45)))
    }
}
