import SwiftUI
import TabMonClientKit

private enum RevDeskTheme {
    static let background = Color(red: 0x14 / 255, green: 0x14 / 255, blue: 0x14 / 255)
    static let sidebar = Color(red: 0x1A / 255, green: 0x1A / 255, blue: 0x1A / 255)
    static let card = Color(red: 0x1C / 255, green: 0x1C / 255, blue: 0x1C / 255)
    static let border = Color(red: 0x2D / 255, green: 0x2D / 255, blue: 0x2D / 255)
    static let primaryText = Color(red: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF2 / 255)
    static let secondaryText = Color(red: 0xA3 / 255, green: 0xA3 / 255, blue: 0xA3 / 255)
    static let accent = Color(red: 0xD9 / 255, green: 0x77 / 255, blue: 0x57 / 255)
    static let onlineBg = Color(red: 0x14 / 255, green: 0x26 / 255, blue: 0x19 / 255)
    static let onlineBorder = Color(red: 0x22 / 255, green: 0x4A / 255, blue: 0x2C / 255)
    static let onlineText = Color(red: 0x6E / 255, green: 0xE7 / 255, blue: 0x87 / 255)
    static let dangerText = Color(red: 0xF8 / 255, green: 0x71 / 255, blue: 0x71 / 255)
    static let primaryButtonBg = Color(red: 0xF0 / 255, green: 0xF0 / 255, blue: 0xF0 / 255)
}

/// Home Hub matching Android v0.1.7: sidebar on wide iPad screens, compact tabs on iPhone.
struct ConnectView: View {
    @Bindable var model: SessionModel
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var selectedTab: HomeTab = .hosts
    @State private var address = ""
    @State private var portText = String(ProtocolConstants.defaultPort)
    @State private var mode = ConnectMode.lan
    @State private var secret = ""
    @State private var scanning = false
    @State private var pin = ""
    @State private var renamingPaired: SavedMac?
    @State private var removingPaired: SavedMac?
    @State private var renamingManual: SavedManualHost?
    @State private var saveLabel = ""
    @State private var showingSavePrompt = false
    @State private var aliasDraft = ""
    @FocusState private var addressFocused: Bool

    enum HomeTab { case hosts, settings }

    var body: some View {
        Group {
            if sizeClass == .regular {
                HStack(spacing: 0) {
                    sidebar
                        .frame(width: 248)
                        .background(RevDeskTheme.sidebar)
                    Divider().overlay(RevDeskTheme.border)
                    mainArea
                }
            } else {
                NavigationStack {
                    mainArea
                        .toolbar {
                            ToolbarItem(placement: .principal) {
                                Text("RevDesk").font(.headline).foregroundStyle(RevDeskTheme.primaryText)
                            }
                            ToolbarItem(placement: .primaryAction) {
                                Button {
                                    selectedTab = selectedTab == .hosts ? .settings : .hosts
                                } label: {
                                    Image(systemName: selectedTab == .hosts ? "gearshape" : "desktopcomputer")
                                        .foregroundStyle(RevDeskTheme.primaryText)
                                }
                            }
                        }
                        .toolbarBackground(RevDeskTheme.sidebar, for: .navigationBar)
                        .toolbarBackground(.visible, for: .navigationBar)
                }
            }
        }
        .background(RevDeskTheme.background)
        .sheet(isPresented: $scanning) {
            NavigationStack {
                QRScannerView { text in
                    guard model.connect(qr: text) else { return false }
                    scanning = false
                    return true
                }
                .ignoresSafeArea()
                .toolbar { Button("Close") { scanning = false } }
            }
        }
        .alert("Enter PIN", isPresented: Binding(get: { model.pinPrompt != nil }, set: { if !$0 { model.pinPrompt = nil } })) {
            SecureField("PIN or passphrase", text: $pin)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Connect") {
                model.answerPinPrompt(pin)
                pin = ""
            }
            Button("Cancel", role: .cancel) { pin = "" }
        } message: {
            Text("Check the PIN shown in RevDesk on the host. Once paired, this device connects without asking again.")
        }
        .alert("Edit name", isPresented: Binding(get: { renamingPaired != nil }, set: { if !$0 { renamingPaired = nil } })) {
            TextField("Custom display name", text: $aliasDraft)
            Button("Save") {
                if let mac = renamingPaired { model.renamePaired(mac, alias: aliasDraft) }
                renamingPaired = nil
            }
            Button("Cancel", role: .cancel) { renamingPaired = nil }
        } message: {
            Text("Leave blank to use the computer's own name.")
        }
        .alert("Remove host?", isPresented: Binding(get: { removingPaired != nil }, set: { if !$0 { removingPaired = nil } })) {
            Button("Remove", role: .destructive) {
                if let mac = removingPaired { model.forget(mac) }
                removingPaired = nil
            }
            Button("Cancel", role: .cancel) { removingPaired = nil }
        } message: {
            if let mac = removingPaired {
                Text("Removing \(model.displayName(of: mac)) requires entering the PIN again next time.")
            }
        }
        .alert("Edit saved host", isPresented: Binding(get: { renamingManual != nil }, set: { if !$0 { renamingManual = nil } })) {
            TextField("Display name", text: $aliasDraft)
            Button("Save") {
                if let host = renamingManual { model.renameManualHost(host, label: aliasDraft) }
                renamingManual = nil
            }
            Button("Cancel", role: .cancel) { renamingManual = nil }
        }
        .alert("Save host", isPresented: $showingSavePrompt) {
            TextField("Label (e.g. Work MacBook)", text: $saveLabel)
            Button("Save") {
                let port = UInt16(portText) ?? ProtocolConstants.defaultPort
                model.saveManualHost(label: saveLabel, address: address, port: port, mode: mode)
                saveLabel = ""
            }
            Button("Cancel", role: .cancel) { saveLabel = "" }
        }
        .overlay(alignment: .bottom) {
            if let toast = model.toast {
                Text(toast)
                    .font(.callout)
                    .foregroundStyle(RevDeskTheme.primaryText)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(RevDeskTheme.card, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(RevDeskTheme.border))
                    .padding()
                    .task(id: toast) {
                        try? await Task.sleep(for: .seconds(3.5))
                        if model.toast == toast { model.toast = nil }
                    }
            }
        }
        .onAppear {
            address = model.settings.lastHost
            portText = String(model.settings.lastPort)
            mode = model.settings.lastMode
            model.startDiscovery()
        }
    }

    // MARK: iPad Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "desktopcomputer")
                    .font(.title3)
                    .foregroundStyle(RevDeskTheme.accent)
                Text("RevDesk")
                    .font(.title3.bold())
                    .foregroundStyle(RevDeskTheme.primaryText)
            }
            .padding(.horizontal, 16)
            .padding(.top, 20)
            .padding(.bottom, 10)

            sidebarNavButton("Pair & Connect", icon: "link", active: selectedTab == .hosts) { selectedTab = .hosts }
            sidebarNavButton("Settings", icon: "gearshape", active: selectedTab == .settings) { selectedTab = .settings }

            Divider().overlay(RevDeskTheme.border).padding(.vertical, 8)

            HStack {
                Text("HOSTS")
                    .font(.caption2.bold())
                    .tracking(1)
                    .foregroundStyle(RevDeskTheme.secondaryText)
                Spacer()
                Button {
                    selectedTab = .hosts
                    addressFocused = true
                } label: {
                    Image(systemName: "plus")
                        .font(.caption.bold())
                        .foregroundStyle(RevDeskTheme.secondaryText)
                }
                .accessibilityLabel("Add host")
            }
            .padding(.horizontal, 16)

            ScrollView {
                LazyVStack(spacing: 4) {
                    if model.saved.isEmpty && model.discovered.isEmpty {
                        Text("No hosts yet")
                            .font(.caption)
                            .foregroundStyle(RevDeskTheme.secondaryText)
                            .padding(.horizontal, 16)
                            .padding(.top, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(model.saved) { mac in
                        let st = model.status(of: mac)
                        Button {
                            model.connect(to: mac)
                        } label: {
                            HStack(spacing: 10) {
                                Circle()
                                    .fill(st.isPositive ? RevDeskTheme.onlineText : Color.gray.opacity(0.6))
                                    .frame(width: 8, height: 8)
                                Text(model.displayName(of: mac))
                                    .font(.subheadline)
                                    .foregroundStyle(st.isPositive ? RevDeskTheme.primaryText : RevDeskTheme.secondaryText)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .contextMenu {
                            Button("Connect", systemImage: "play.fill") { model.connect(to: mac) }
                            Button("Edit name", systemImage: "pencil") {
                                aliasDraft = model.displayName(of: mac)
                                renamingPaired = mac
                            }
                            Button("Remove host", systemImage: "trash", role: .destructive) { removingPaired = mac }
                        }
                    }
                    ForEach(model.discovered.filter { !model.matchesAnyPaired($0) }) { found in
                        Button {
                            model.connect(to: found)
                        } label: {
                            HStack(spacing: 10) {
                                Circle().fill(RevDeskTheme.onlineText).frame(width: 8, height: 8)
                                Text(found.name)
                                    .font(.subheadline)
                                    .foregroundStyle(RevDeskTheme.primaryText)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                        }
                    }
                }
                .padding(.horizontal, 6)
            }
            Spacer()
        }
    }

    private func sidebarNavButton(_ title: String, icon: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 20)
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
            }
            .foregroundStyle(active ? RevDeskTheme.primaryText : RevDeskTheme.secondaryText)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(active ? RevDeskTheme.card : .clear, in: RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal, 10)
        }
    }

    // MARK: Main Area

    @ViewBuilder
    private var mainArea: some View {
        if selectedTab == .settings {
            SettingsView(model: model, isEmbedded: true)
        } else {
            hostsView
        }
    }

    private var hostsView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Banners
                if let message = model.message {
                    bannerCard(message, icon: "exclamationmark.triangle.fill", color: RevDeskTheme.dangerText)
                }
                if let info = model.infoMessage {
                    bannerCard(info, icon: "info.circle.fill", color: RevDeskTheme.accent)
                }
                if case .connecting(let text) = model.phase {
                    HStack(spacing: 12) {
                        ProgressView().tint(RevDeskTheme.primaryText)
                        Text(text).font(.subheadline).foregroundStyle(RevDeskTheme.primaryText)
                        Spacer()
                        Button("Cancel") { model.disconnect() }
                            .foregroundStyle(RevDeskTheme.dangerText)
                    }
                    .padding(14)
                    .background(RevDeskTheme.card, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(RevDeskTheme.border))
                }

                // Quick Actions
                HStack(spacing: 10) {
                    Button {
                        scanning = true
                    } label: {
                        Label("Scan QR", systemImage: "qrcode.viewfinder")
                            .font(.subheadline.bold())
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(Color(white: 0.08))
                            .background(RevDeskTheme.primaryButtonBg, in: RoundedRectangle(cornerRadius: 10))
                    }
                    Button {
                        mode = .usb
                        address = "127.0.0.1"
                        portText = String(ProtocolConstants.defaultPort)
                        addressFocused = true
                    } label: {
                        Label("USB cable", systemImage: "cable.connector")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(RevDeskTheme.primaryText)
                            .background(RevDeskTheme.card, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(RevDeskTheme.border))
                    }
                }

                // Paired Hosts
                if !model.saved.isEmpty {
                    sectionHeader("Paired Hosts")
                    ForEach(model.saved) { mac in
                        pairedCard(mac)
                    }
                }

                // Discovered Hosts
                sectionHeader("Nearby on Wi-Fi")
                if model.discovered.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView().tint(RevDeskTheme.secondaryText)
                        Text(model.discoveryError ?? "Searching for computers running RevDesk on this network…")
                            .font(.footnote)
                            .foregroundStyle(RevDeskTheme.secondaryText)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RevDeskTheme.card, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(RevDeskTheme.border))
                } else {
                    ForEach(model.discovered) { mac in
                        discoveredCard(mac)
                    }
                }

                // Saved Manual Hosts
                if !model.manualHosts.isEmpty {
                    sectionHeader("Saved Hosts")
                    ForEach(model.manualHosts) { host in
                        manualHostCard(host)
                    }
                }

                // Add / Connect Manually
                sectionHeader("Connect by Address")
                manualConnectCard
            }
            .padding(16)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
        }
        .background(RevDeskTheme.background)
    }

    private func pairedCard(_ mac: SavedMac) -> some View {
        let st = model.status(of: mac)
        let primary = mac.primaryRoute
        let summary = HostDirectory.endpointSummary(host: primary?.host ?? "", port: primary?.port ?? 0, kind: mac.lastKind)
        let dateStr = mac.pairedAt.formatted(date: .numeric, time: .omitted)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(white: 0.14))
                    .frame(width: 36, height: 36)
                    .overlay(Image(systemName: "desktopcomputer").foregroundStyle(RevDeskTheme.primaryText))

                VStack(alignment: .leading, spacing: 4) {
                    Text(model.displayName(of: mac))
                        .font(.subheadline.bold())
                        .foregroundStyle(RevDeskTheme.primaryText)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        statusPill(st)
                        Text(verbatim: "Paired \(dateStr)" + (summary.isEmpty ? "" : " · \(summary)"))
                            .font(.caption)
                            .foregroundStyle(RevDeskTheme.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Button {
                    aliasDraft = model.displayName(of: mac)
                    renamingPaired = mac
                } label: {
                    Image(systemName: "pencil")
                        .foregroundStyle(RevDeskTheme.secondaryText)
                        .frame(width: 34, height: 34)
                }
                .accessibilityLabel("Edit name")
            }

            HStack {
                Spacer()
                Button("Remove") {
                    removingPaired = mac
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(RevDeskTheme.dangerText)
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(Color(red: 0x24 / 255, green: 0x24 / 255, blue: 0x24 / 255), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color(white: 0.24)))

                Button(model.isActiveSession(for: mac) ? "Open" : "Connect") {
                    model.connect(to: mac)
                }
                .font(.caption.bold())
                .foregroundStyle(st.isPositive ? Color(white: 0.08) : RevDeskTheme.primaryText)
                .padding(.horizontal, 16)
                .frame(height: 36)
                .background(st.isPositive ? RevDeskTheme.primaryButtonBg : Color(white: 0.2), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(14)
        .background(RevDeskTheme.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(RevDeskTheme.border))
        .onTapGesture { model.connect(to: mac) }
    }

    private func discoveredCard(_ mac: DiscoveredMac) -> some View {
        let paired = mac.hostId.map { PairedMacsStore.shared.hasKey(forHostIdHex: $0) } ?? false
        return Button {
            model.connect(to: mac)
        } label: {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(white: 0.14))
                    .frame(width: 36, height: 36)
                    .overlay(Image(systemName: "laptopcomputer").foregroundStyle(RevDeskTheme.primaryText))
                VStack(alignment: .leading, spacing: 4) {
                    Text(mac.name)
                        .font(.subheadline.bold())
                        .foregroundStyle(RevDeskTheme.primaryText)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                    HStack(spacing: 6) {
                        statusPill(.online, textOverride: paired ? "Paired" : nil)
                        Text(verbatim: mac.host.map { "\($0):\(String(mac.port ?? 0))" } ?? "Resolving address…")
                            .font(.caption)
                            .foregroundStyle(RevDeskTheme.secondaryText)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(RevDeskTheme.secondaryText)
            }
            .padding(14)
            .background(RevDeskTheme.card, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(RevDeskTheme.border))
        }
    }

    private func manualHostCard(_ host: SavedManualHost) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(host.label).font(.subheadline.bold()).foregroundStyle(RevDeskTheme.primaryText)
                Text(host.endpointSummary).font(.caption).foregroundStyle(RevDeskTheme.secondaryText).lineLimit(1)
            }
            Spacer()
            Button {
                aliasDraft = host.label
                renamingManual = host
            } label: {
                Image(systemName: "pencil").foregroundStyle(RevDeskTheme.secondaryText).frame(width: 32, height: 32)
            }
            Button {
                model.removeManualHost(host)
            } label: {
                Image(systemName: "trash").foregroundStyle(RevDeskTheme.dangerText).frame(width: 32, height: 32)
            }
            Button("Connect") {
                model.connect(to: host)
            }
            .font(.caption.bold())
            .foregroundStyle(RevDeskTheme.primaryText)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(Color(white: 0.2), in: RoundedRectangle(cornerRadius: 8))
        }
        .padding(12)
        .background(RevDeskTheme.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(RevDeskTheme.border))
    }

    private var manualConnectCard: some View {
        let normalized = AddressClassifier.normalizeHost(address)
        let showPublicIpWarning = mode != .wss && !normalized.isEmpty && !AddressClassifier.isPrivateOrOverlay(normalized)

        return VStack(alignment: .leading, spacing: 12) {
            Picker("Route", selection: $mode) {
                ForEach(ConnectMode.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .onChange(of: mode) { _, newMode in
                if newMode == .usb {
                    address = "127.0.0.1"
                    portText = String(ProtocolConstants.defaultPort)
                } else if newMode == .wss {
                    portText = "443"
                } else if portText == "443" {
                    portText = String(ProtocolConstants.defaultPort)
                }
            }

            HStack(spacing: 8) {
                TextField(mode == .wss ? "wss://….trycloudflare.com" : "IP, e.g. 192.168.1.20", text: $address)
                    .focused($addressFocused)
                    .font(.subheadline)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(mode == .wss ? .URL : .numbersAndPunctuation)
                    .padding(11)
                    .background(Color(white: 0.10), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(RevDeskTheme.border))
                    .foregroundStyle(RevDeskTheme.primaryText)

                TextField("Port", text: $portText)
                    .disabled(mode == .wss)
                    .keyboardType(.numberPad)
                    .frame(width: 82)
                    .padding(11)
                    .background(Color(white: 0.10), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(RevDeskTheme.border))
                    .foregroundStyle(mode == .wss ? RevDeskTheme.secondaryText : RevDeskTheme.primaryText)
            }

            SecureField(mode == .wss ? "Tunnel passphrase (12+ chars)" : (mode == .remote ? "PIN or passphrase" : "6-digit PIN"), text: $secret)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(mode == .lan || mode == .usb ? .numberPad : .default)
                .padding(11)
                .background(Color(white: 0.10), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(RevDeskTheme.border))
                .foregroundStyle(RevDeskTheme.primaryText)

            if mode == .usb {
                Text("USB loopback uses 127.0.0.1 over TCP. On iPhone/iPad this requires a local port forward to the host.")
                    .font(.caption).foregroundStyle(RevDeskTheme.secondaryText)
            } else if mode == .wss {
                Text("WSS uses TCP over Cloudflare Tunnel (defaults to 30 fps, 1.0 Mbps, audio off).")
                    .font(.caption).foregroundStyle(RevDeskTheme.secondaryText)
            }
            if showPublicIpWarning {
                Label("This looks like a public IP. LAN and VPN traffic is unencrypted; prefer ZeroTier/Tailscale or a WSS tunnel.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(RevDeskTheme.accent)
            }

            HStack(spacing: 10) {
                Button("Save host") {
                    saveLabel = address
                    showingSavePrompt = true
                }
                .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(RevDeskTheme.primaryText)
                .frame(height: 44)
                .padding(.horizontal, 16)
                .background(Color(white: 0.2), in: RoundedRectangle(cornerRadius: 8))

                Button("Connect") {
                    let port = UInt16(portText) ?? ProtocolConstants.defaultPort
                    model.connectManually(address: address, port: port, mode: mode, secret: secret)
                    secret = ""
                }
                .disabled(address.trimmingCharacters(in: .whitespaces).isEmpty || secret.isEmpty)
                .font(.subheadline.bold())
                .foregroundStyle(Color(white: 0.08))
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    (address.trimmingCharacters(in: .whitespaces).isEmpty || secret.isEmpty)
                        ? RevDeskTheme.primaryButtonBg.opacity(0.35)
                        : RevDeskTheme.primaryButtonBg,
                    in: RoundedRectangle(cornerRadius: 8)
                )
            }
        }
        .padding(14)
        .background(RevDeskTheme.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(RevDeskTheme.border))
    }

    private func statusPill(_ status: HostDirectory.Status, textOverride: String? = nil) -> some View {
        let positive = status.isPositive
        return HStack(spacing: 5) {
            Circle()
                .fill(positive ? RevDeskTheme.onlineText : Color(white: 0.55))
                .frame(width: 6, height: 6)
            Text(textOverride ?? status.label)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(positive ? RevDeskTheme.onlineText : Color(white: 0.72))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(positive ? RevDeskTheme.onlineBg : Color(white: 0.14), in: Capsule())
        .overlay(Capsule().stroke(positive ? RevDeskTheme.onlineBorder : RevDeskTheme.border))
    }

    private func sectionHeader(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.caption2.bold())
            .tracking(1)
            .foregroundStyle(RevDeskTheme.secondaryText)
            .padding(.top, 2)
    }

    private func bannerCard(_ text: String, icon: String, color: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text).font(.footnote).foregroundStyle(RevDeskTheme.primaryText)
            Spacer()
        }
        .padding(12)
        .background(RevDeskTheme.card, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(color.opacity(0.5)))
    }
}

struct SettingsView: View {
    @Bindable var model: SessionModel
    var isEmbedded = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            Section {
                Picker("Resolution", selection: Binding(
                    get: { model.settings.resolutionPreset },
                    set: { model.setResolutionPreset($0) }
                )) {
                    ForEach(DisplayPreset.allCases, id: \.self) { preset in
                        Text(preset.label).tag(preset)
                    }
                }
                Picker("Frame rate", selection: Binding(
                    get: { model.settings.fps },
                    set: { model.setFps($0) }
                )) {
                    ForEach(AppSettings.fpsOptions, id: \.self) { fps in
                        Text("\(fps) fps").tag(fps)
                    }
                }
                Picker("Bitrate", selection: Binding(
                    get: { model.settings.bitrateKbps },
                    set: { model.setBitrate($0) }
                )) {
                    ForEach(AppSettings.bitrateOptionsKbps, id: \.self) { kbps in
                        Text(AppSettings.formatBitrate(kbps)).tag(kbps)
                    }
                }
                Toggle("Always use TCP", isOn: $model.settings.preferTcp)
            } header: {
                Text("Video")
            } footer: {
                Text("Resolution changes apply on the next connection. Auto keeps your iPad/iPhone aspect ratio within 2560×1600.")
            }

            Section {
                Toggle("Touch the screen to control the host", isOn: $model.settings.touchControl)
                Toggle("Trackpad mode", isOn: $model.settings.trackpadMode)
                Toggle("Show on-screen keyboard button", isOn: Binding(
                    get: { model.settings.keyboardEnabled },
                    set: { model.setKeyboardEnabled($0) }
                ))
                Toggle("Enable pinch to zoom (local)", isOn: Binding(
                    get: { model.settings.zoom },
                    set: { model.setZoomEnabled($0) }
                ))
                Toggle("Swap Ctrl and Cmd on hardware keyboard", isOn: $model.settings.swapCtrlCmd)
            } header: {
                Text("Controls")
            } footer: {
                Text("Trackpad mode: one finger moves the pointer from anywhere. External Bluetooth/Magic keyboards and mice work natively through iOS/iPadOS.")
            }

            Section {
                Toggle("Play host audio on this device", isOn: $model.settings.audio)
                Toggle("Microphone for host (RevDesk Mic)", isOn: $model.settings.microphone)
                Toggle("Camera for host (RevDesk Camera)", isOn: $model.settings.camera)
                Toggle("Clipboard to host", isOn: $model.settings.clipboard)
                Toggle("File & Terminal", isOn: $model.settings.remoteAccess)
            } header: {
                Text("Services")
            } footer: {
                Text("Mic, Camera, and File & Terminal are only active when allowed on the host. Changes apply on the next connection.")
            }

            Section {
                Toggle("Auto-connect to last paired host", isOn: Binding(
                    get: { model.autoConnect },
                    set: { model.setAutoConnect($0) }
                ))
            } header: {
                Text("Startup")
            } footer: {
                Text("Off by default so you choose which host to connect to first.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(RevDeskTheme.background)
        .navigationTitle("Settings")
        .toolbar {
            if !isEmbedded {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
