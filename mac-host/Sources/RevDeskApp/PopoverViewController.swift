import AppKit
import CoreImage
import Foundation
import RevDeskCore
import RevDeskHostLib

/// Native AppKit popover shown from the menu bar item. Uses system materials, SF Symbols,
/// and semantic colors so it adapts automatically to macOS light and dark appearances.
final class PopoverViewController: NSViewController {
    private let controller: HostController
    private let onShowLogs: () -> Void
    private let onQuit: () -> Void

    var onPreferredSizeChange: ((NSSize) -> Void)?
    private let width: CGFloat = 324
    private let rootStack = FlippedStackView()
    private let scrollView = NSScrollView()
    var maximumContentHeight: () -> CGFloat = { (NSScreen.main?.visibleFrame.height ?? 800) - 24 }

    // Header
    private let statusDot = NSImageView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let powerSwitch = NSSwitch()

    // Error banner
    private let errorCard = NSBox()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")

    // Active connection card
    private let connectionCard = NSBox()
    private let pinValueLabel = NSTextField(labelWithString: "")
    private let copyPinButton = NSButton()
    private let refreshPinButton = NSButton()
    private let qrToggleButton = NSButton()
    private let qrCard = NSBox()
    private let qrSegment = NSSegmentedControl()
    private let qrImageView = NSImageView()
    private let qrCaptionLabel = NSTextField(labelWithString: "")
    private let addressValueLabel = NSTextField(labelWithString: "")
    private let copyAddrButton = NSButton()
    private let vpnRow = NSStackView()
    private let vpnValueLabel = NSTextField(labelWithString: "")
    private let copyVpnButton = NSButton()
    private let wssRow = NSStackView()
    private let wssValueLabel = NSTextField(labelWithString: "")
    private let copyWssButton = NSButton()
    private let usbRow = NSStackView()
    private let usbValueLabel = NSTextField(labelWithString: "")
    private let displayValueLabel = NSTextField(labelWithString: "")
    private let openDisplayButton = NSButton()
    private let streamRow = NSStackView()
    private let streamValueLabel = NSTextField(labelWithString: "")
    private let touchStatusLabel = NSTextField(labelWithString: "")
    private let lockRow = NSStackView()
    private let lockStatusLabel = NSTextField(labelWithString: "")
    private let unlockButton = NSButton()

    // Services
    private let screenChip = ChipButton()
    private let localNetChip = ChipButton()
    private let displayServiceStatus = NSTextField(labelWithString: "")
    private let accessChip = ChipButton()
    private let audioScreenChip = ChipButton()
    private let audioActiveChip = ChipButton()
    private let systemAudioSwitch = NSSwitch()
    private let remoteAccessSwitch = NSSwitch()
    private let clipboardSwitch = NSSwitch()
    private let clipboardChip = ChipButton()
    private let micSwitch = NSSwitch()
    private let micDriverChip = ChipButton()
    private let tabletMicChip = ChipButton()
    private let cameraSwitch = NSSwitch()
    private let tabletCameraChip = ChipButton()
    private let cameraFacingChip = ChipButton()
    private let webcamChip = ChipButton()
    private let micInputChip = ChipButton()

    // Settings
    private let touchSwitch = NSSwitch()
    private let resolutionPopup = NSPopUpButton()
    private let hidpiSwitch = NSSwitch()
    private let sharpQualitySwitch = NSSwitch()
    private let mirrorSwitch = NSSwitch()
    private let remoteSwitch = NSSwitch()
    private let tunnelSwitch = NSSwitch()
    private let usbSwitch = NSSwitch()
    private let autoApproveSwitch = NSSwitch()
    private let devicesList = NSStackView()
    private let devicesCount = NSTextField(labelWithString: "")
    private var renderedDevicesKey = ""
    private let autoStartSwitch = NSSwitch()
    private let awdlRow = NSBox()

    // Footer
    private var latestSnapshot: HostController.Snapshot?
    private var qrVisible = false
    private var qrChoices: [(title: String, payload: QrPayload, caption: String)] = []
    private var selectedQrIndex = 0
    private var lastQrText: String?
    private let ciContext = CIContext(options: nil)
    private var pinCopyTimer: Timer?
    private var addrCopyTimer: Timer?

    init(controller: HostController, onShowLogs: @escaping () -> Void, onQuit: @escaping () -> Void) {
        self.controller = controller
        self.onShowLogs = onShowLogs
        self.onQuit = onQuit
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active

        rootStack.orientation = .vertical
        rootStack.alignment = .width
        rootStack.spacing = 12
        rootStack.detachesHiddenViews = true
        rootStack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 12, right: 14)
        rootStack.setContentHuggingPriority(.required, for: .vertical)
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        effect.addSubview(scrollView)
        scrollView.documentView = rootStack

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: effect.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            rootStack.widthAnchor.constraint(equalToConstant: width),
        ])

        rootStack.addArrangedSubview(buildHeader())
        rootStack.addArrangedSubview(buildErrorCard())
        rootStack.addArrangedSubview(buildConnectionCard())
        rootStack.addArrangedSubview(buildServicesSection())
        rootStack.addArrangedSubview(buildDevicesSection())
        rootStack.addArrangedSubview(buildSettingsSection())
        rootStack.addArrangedSubview(buildAwdlTip())
        rootStack.addArrangedSubview(makeSeparator())
        rootStack.addArrangedSubview(buildFooter())
        // `.width` alignment alone is only a preference: a section whose content hugs (or overflows)
        // would come out narrower or wider than the popover. Pin every section to the full width.
        let insets = rootStack.edgeInsets.left + rootStack.edgeInsets.right
        for section in rootStack.arrangedSubviews {
            section.widthAnchor.constraint(equalTo: rootStack.widthAnchor, constant: -insets).isActive = true
        }

        self.view = effect
        apply(controller.snapshot())
    }

    func measureContentSize() -> NSSize {
        guard isViewLoaded else { return NSSize(width: width, height: 240) }
        rootStack.needsLayout = true
        view.layoutSubtreeIfNeeded()
        let fitted = rootStack.fittingSize
        rootStack.setFrameSize(NSSize(width: width, height: ceil(fitted.height)))
        return NSSize(width: width, height: min(ceil(fitted.height), max(200, maximumContentHeight())))
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    func apply(_ snapshot: HostController.Snapshot) {
        latestSnapshot = snapshot
        let running = snapshot.host.running
        let connected = snapshot.host.clientIP != nil

        powerSwitch.state = running ? .on : .off

        // Status line
        let dotColor: NSColor
        let statusText: String
        if snapshot.lastError != nil && !running {
            dotColor = .systemRed
            statusText = "Needs attention"
        } else if !running {
            dotColor = .tertiaryLabelColor
            statusText = "Stopped"
        } else if connected {
            let mode = snapshot.host.transport == .tcp ? "TCP" : "UDP"
            dotColor = .systemGreen
            statusText = "Connected · \(mode)"
        } else if !snapshot.host.displayOnline {
            dotColor = .systemOrange
            statusText = "Waiting for Extend in macOS"
        } else {
            dotColor = .systemOrange
            statusText = "Waiting for tablet"
        }
        statusDot.contentTintColor = dotColor
        statusLabel.stringValue = statusText

        // Error banner
        if let err = snapshot.lastError, !err.isEmpty {
            errorCard.isHidden = false
            errorLabel.stringValue = err
        } else {
            errorCard.isHidden = true
        }

        // Active connection card
        connectionCard.isHidden = !running
        if PairingCrypto.isValidPin(snapshot.pin) {
            pinValueLabel.font = .monospacedDigitSystemFont(ofSize: 26, weight: .semibold)
            pinValueLabel.stringValue = formatPin(snapshot.pin)
        } else if snapshot.isCustomSecret {
            pinValueLabel.font = .systemFont(ofSize: 13, weight: .semibold)
            pinValueLabel.stringValue = "Custom passphrase active"
        } else {
            pinValueLabel.font = .monospacedSystemFont(ofSize: 14, weight: .semibold)
            pinValueLabel.stringValue = snapshot.pin
        }
        if let first = snapshot.addresses.first {
            addressValueLabel.stringValue = "\(first.address):\(snapshot.port)"
        } else {
            addressValueLabel.stringValue = "No active Wi-Fi"
        }
        if let vpn = snapshot.vpnAddresses.first {
            vpnRow.isHidden = false
            let host = vpn.isIPv6 ? "[\(vpn.address)]" : vpn.address
            vpnValueLabel.stringValue = "\(host):\(snapshot.port) (\(vpn.name))"
        } else {
            vpnRow.isHidden = true
        }
        switch snapshot.host.tunnelState {
        case .stopped:
            wssRow.isHidden = true
        case .starting:
            wssRow.isHidden = false
            wssValueLabel.stringValue = "Memulai cloudflared…"
            wssValueLabel.textColor = .secondaryLabelColor
            copyWssButton.isHidden = true
        case .ready(let url):
            wssRow.isHidden = false
            wssValueLabel.stringValue = url
            wssValueLabel.textColor = .systemGreen
            copyWssButton.isHidden = !url.hasPrefix("wss://")
        case .failed(let message):
            wssRow.isHidden = false
            wssValueLabel.stringValue = message
            wssValueLabel.textColor = .systemRed
            copyWssButton.isHidden = true
        }
        switch snapshot.host.usbState {
        case .stopped:
            usbRow.isHidden = true
        case .waitingDevice:
            usbRow.isHidden = false
            usbValueLabel.stringValue = "Waiting for tablet USB cable…"
            usbValueLabel.textColor = .systemOrange
        case .unauthorized:
            usbRow.isHidden = false
            usbValueLabel.stringValue = "Allow USB debugging on the tablet"
            usbValueLabel.textColor = .systemOrange
        case .multipleDevices:
            usbRow.isHidden = false
            usbValueLabel.stringValue = "Multiple adb devices detected"
            usbValueLabel.textColor = .systemOrange
        case .ready(let serial, let model):
            usbRow.isHidden = false
            let label = model?.replacingOccurrences(of: "_", with: "-") ?? serial
            usbValueLabel.stringValue = "Ready · \(label) (127.0.0.1:\(snapshot.port))"
            usbValueLabel.textColor = .systemGreen
        case .failed(let message):
            usbRow.isHidden = false
            usbValueLabel.stringValue = message
            usbValueLabel.textColor = .systemRed
        }
        if snapshot.host.displayOnline {
            displayValueLabel.stringValue = compactDisplay(snapshot.host.displayDescription)
            openDisplayButton.isHidden = true
        } else {
            displayValueLabel.stringValue = "Choose Extend in macOS"
            openDisplayButton.isHidden = false
        }

        if connected, let ip = snapshot.host.clientIP {
            streamRow.isHidden = false
            if snapshot.host.actualFps > 0 {
                streamValueLabel.stringValue = String(
                    format: "%@ · %d fps · %.1f Mbps", ip, snapshot.host.actualFps, Double(snapshot.host.actualKbps) / 1_000.0
                )
            } else {
                streamValueLabel.stringValue = "\(ip) · screen idle"
            }
        } else {
            streamRow.isHidden = true
        }

        if !snapshot.inputEnabled {
            touchStatusLabel.stringValue = "Off (view only)"
            touchStatusLabel.textColor = .secondaryLabelColor
        } else if !snapshot.hasAccessibility {
            touchStatusLabel.stringValue = "Accessibility permission required"
            touchStatusLabel.textColor = .systemOrange
        } else if connected {
            touchStatusLabel.stringValue = "On (click, scroll, three-finger swipe)"
            touchStatusLabel.textColor = .systemGreen
        } else {
            touchStatusLabel.stringValue = "Ready"
            touchStatusLabel.textColor = .secondaryLabelColor
        }

        switch snapshot.host.inputLock {
        case .unavailable:
            lockRow.isHidden = true
        case .unlocked:
            lockRow.isHidden = false
            lockStatusLabel.stringValue = "Unlocked (controlled from tablet)"
            lockStatusLabel.textColor = .secondaryLabelColor
            unlockButton.isHidden = true
        case .locked:
            lockRow.isHidden = false
            lockStatusLabel.stringValue = "Keyboard & trackpad locked · Ctrl+C"
            lockStatusLabel.textColor = .systemOrange
            unlockButton.isHidden = false
        case .lockedKeyboardOpen:
            lockRow.isHidden = false
            lockStatusLabel.stringValue = "Trackpad locked · keyboard available (Secure Input)"
            lockStatusLabel.textColor = .systemOrange
            unlockButton.isHidden = false
        }

        // Services
        updateServices(snapshot)

        // Settings
        touchSwitch.state = snapshot.inputEnabled ? .on : .off
        touchSwitch.isEnabled = !running
        touchSwitch.toolTip = running ? "Stop the host before changing touch control." : nil
        if let index = DisplayPreset.allCases.firstIndex(of: snapshot.resolutionPreset),
           resolutionPopup.indexOfSelectedItem != index {
            resolutionPopup.selectItem(at: index)
        }
        resolutionPopup.isEnabled = !running
        hidpiSwitch.state = snapshot.hiDPI ? .on : .off
        hidpiSwitch.isEnabled = !running
        sharpQualitySwitch.state = snapshot.sharpQuality ? .on : .off
        sharpQualitySwitch.isEnabled = !running
        mirrorSwitch.state = snapshot.mirrorByDefault ? .on : .off
        remoteSwitch.state = snapshot.remoteMode ? .on : .off
        remoteSwitch.isEnabled = !running
        tunnelSwitch.state = snapshot.tunnelEnabled ? .on : .off
        tunnelSwitch.isEnabled = !running
        usbSwitch.state = snapshot.usbEnabled ? .on : .off
        renderDevices(snapshot)
        usbSwitch.isEnabled = true  // live toggle: only adds/removes adb reverse
        autoStartSwitch.state = snapshot.autoStart ? .on : .off

        if !running {
            qrVisible = false
            qrChoices = []
            lastQrText = nil
            qrImageView.image = nil
        }
        updateQrCard(snapshot)

        // AWDL tip
        awdlRow.isHidden = !(running && snapshot.awdlActive)

        // Resize popover synchronously after toggling hidden sections so no empty gap remains.
        let size = measureContentSize()
        if preferredContentSize != size {
            preferredContentSize = size
        }
        onPreferredSizeChange?(size)
    }

    // MARK: - Sections

    private func buildHeader() -> NSView {
        let appIcon = NSImageView(image: symbol("display.2", size: 20, weight: .semibold))
        appIcon.contentTintColor = .labelColor
        appIcon.setContentHuggingPriority(.required, for: .horizontal)

        let title = NSTextField(labelWithString: "RevDesk")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .labelColor

        statusDot.image = symbol("circle.fill", size: 7, weight: .regular)
        statusDot.setContentHuggingPriority(.required, for: .horizontal)

        statusLabel.font = .systemFont(ofSize: 11, weight: .medium)
        statusLabel.textColor = .secondaryLabelColor

        let statusLine = NSStackView(views: [statusDot, statusLabel])
        statusLine.orientation = .horizontal
        statusLine.alignment = .centerY
        statusLine.spacing = 5

        let titles = NSStackView(views: [title, statusLine])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 1

        powerSwitch.controlSize = .small
        powerSwitch.target = self
        powerSwitch.action = #selector(onTogglePower)
        powerSwitch.setAccessibilityLabel("Turn RevDesk on or off")

        let row = NSStackView(views: [appIcon, titles, NSView(), powerSwitch])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        return row
    }

    private func buildErrorCard() -> NSView {
        configureCard(errorCard, fill: NSColor.systemRed.withAlphaComponent(0.10))
        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        errorLabel.maximumNumberOfLines = 4
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        guard let content = errorCard.contentView else { return errorCard }
        content.addSubview(errorLabel)
        NSLayoutConstraint.activate([
            errorLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
            errorLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            errorLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            errorLabel.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
        ])
        return errorCard
    }

    private func buildConnectionCard() -> NSView {
        configureCard(connectionCard, fill: NSColor.quaternaryLabelColor.withAlphaComponent(0.14))

        let pinCaption = makeCaption("PIN PAIRING")
        pinValueLabel.font = .monospacedDigitSystemFont(ofSize: 26, weight: .semibold)
        pinValueLabel.textColor = .labelColor
        pinValueLabel.isSelectable = true

        configureIconButton(copyPinButton, icon: "doc.on.doc", label: "Copy PIN", action: #selector(onCopyPin))
        configureIconButton(refreshPinButton, icon: "arrow.clockwise", label: "Generate New PIN", action: #selector(onRefreshPin))
        configureIconButton(qrToggleButton, icon: "qrcode", label: "Show pairing QR code", action: #selector(onToggleQr))

        let pinValueRow = NSStackView(views: [pinValueLabel, NSView(), qrToggleButton, copyPinButton, refreshPinButton])
        pinValueRow.orientation = .horizontal
        pinValueRow.alignment = .centerY
        pinValueRow.spacing = 6

        configureCard(qrCard, fill: .white)
        qrCard.isHidden = true
        qrSegment.segmentStyle = .rounded
        qrSegment.controlSize = .small
        qrSegment.target = self
        qrSegment.action = #selector(onSelectQrSegment)

        qrImageView.imageScaling = .scaleProportionallyUpOrDown
        qrImageView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            qrImageView.widthAnchor.constraint(equalToConstant: 176),
            qrImageView.heightAnchor.constraint(equalToConstant: 176),
        ])

        qrCaptionLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        qrCaptionLabel.textColor = .darkGray
        qrCaptionLabel.alignment = .center
        qrCaptionLabel.lineBreakMode = .byWordWrapping
        qrCaptionLabel.maximumNumberOfLines = 4
        qrCaptionLabel.preferredMaxLayoutWidth = 230

        let qrWarning = NSTextField(labelWithString: "This QR code contains the active pairing key. Keep it private.")
        qrWarning.font = .systemFont(ofSize: 9.5)
        qrWarning.textColor = .gray
        qrWarning.alignment = .center

        let qrStack = NSStackView(views: [qrSegment, qrImageView, qrCaptionLabel, qrWarning])
        qrStack.orientation = .vertical
        qrStack.alignment = .centerX
        qrStack.spacing = 6
        qrStack.detachesHiddenViews = true
        qrStack.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 8, right: 12)
        qrStack.translatesAutoresizingMaskIntoConstraints = false
        if let qrContent = qrCard.contentView {
            qrContent.addSubview(qrStack)
            NSLayoutConstraint.activate([
                qrStack.topAnchor.constraint(equalTo: qrContent.topAnchor),
                qrStack.leadingAnchor.constraint(equalTo: qrContent.leadingAnchor),
                qrStack.trailingAnchor.constraint(equalTo: qrContent.trailingAnchor),
                qrStack.bottomAnchor.constraint(equalTo: qrContent.bottomAnchor),
            ])
        }

        configureIconButton(copyAddrButton, icon: "doc.on.doc", label: "Copy Mac address", action: #selector(onCopyAddress))
        addressValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        addressValueLabel.textColor = .labelColor
        addressValueLabel.isSelectable = true

        let addrRow = makeInfoRow(label: "LAN", valueView: addressValueLabel, trailing: copyAddrButton)

        configureIconButton(copyVpnButton, icon: "doc.on.doc", label: "Copy VPN address", action: #selector(onCopyVpnAddress))
        vpnValueLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        vpnValueLabel.textColor = .controlAccentColor
        vpnValueLabel.lineBreakMode = .byTruncatingMiddle
        vpnValueLabel.isSelectable = true
        let vRow = makeInfoRow(label: "VPN", valueView: vpnValueLabel, trailing: copyVpnButton)
        vpnRow.orientation = .horizontal
        vpnRow.addArrangedSubview(vRow)
        vRow.setContentHuggingPriority(.defaultLow, for: .horizontal)

        configureIconButton(copyWssButton, icon: "doc.on.doc", label: "Copy WSS URL", action: #selector(onCopyWssUrl))
        wssValueLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        wssValueLabel.lineBreakMode = .byTruncatingMiddle
        wssValueLabel.isSelectable = true
        let wRow = makeInfoRow(label: "WSS", valueView: wssValueLabel, trailing: copyWssButton)
        wssRow.orientation = .horizontal
        wssRow.addArrangedSubview(wRow)
        wRow.setContentHuggingPriority(.defaultLow, for: .horizontal)

        usbValueLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        usbValueLabel.lineBreakMode = .byTruncatingMiddle
        let uRow = makeInfoRow(label: "USB", valueView: usbValueLabel, trailing: nil)
        usbRow.orientation = .horizontal
        usbRow.addArrangedSubview(uRow)
        uRow.setContentHuggingPriority(.defaultLow, for: .horizontal)

        displayValueLabel.font = .systemFont(ofSize: 11.5)
        displayValueLabel.textColor = .secondaryLabelColor
        displayValueLabel.lineBreakMode = .byTruncatingTail
        openDisplayButton.title = "Displays…"
        openDisplayButton.isBordered = false
        openDisplayButton.font = .systemFont(ofSize: 11, weight: .medium)
        openDisplayButton.contentTintColor = .controlAccentColor
        openDisplayButton.target = self
        openDisplayButton.action = #selector(onOpenDisplays)
        let displayRow = makeInfoRow(label: "Display", valueView: displayValueLabel, trailing: openDisplayButton)

        streamValueLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        streamValueLabel.textColor = .labelColor
        let sRow = makeInfoRow(label: "Tablet", valueView: streamValueLabel, trailing: nil)
        streamRow.orientation = .horizontal
        streamRow.addArrangedSubview(sRow)
        sRow.setContentHuggingPriority(.defaultLow, for: .horizontal)

        touchStatusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        let touchRow = makeInfoRow(label: "Touch", valueView: touchStatusLabel, trailing: nil)

        lockStatusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        lockStatusLabel.lineBreakMode = .byTruncatingTail
        unlockButton.title = "Open"
        unlockButton.isBordered = false
        unlockButton.font = .systemFont(ofSize: 11, weight: .semibold)
        unlockButton.contentTintColor = .controlAccentColor
        unlockButton.target = self
        unlockButton.action = #selector(onUnlockLocalInput)
        unlockButton.toolTip = "Unlock the Mac keyboard and trackpad"
        let lRow = makeInfoRow(label: "Lock", valueView: lockStatusLabel, trailing: unlockButton)
        lockRow.orientation = .horizontal
        lockRow.addArrangedSubview(lRow)
        lRow.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let body = NSStackView(views: [pinCaption, pinValueRow, qrCard, makeSeparator(), addrRow, vpnRow, wssRow, usbRow, displayRow, streamRow, touchRow, lockRow])
        body.orientation = .vertical
        body.alignment = .width
        body.spacing = 6
        body.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        body.translatesAutoresizingMaskIntoConstraints = false
        for row in body.arrangedSubviews {
            row.widthAnchor.constraint(equalTo: body.widthAnchor, constant: -24).isActive = true
        }
        for (wrapper, row) in [(vpnRow, vRow), (wssRow, wRow), (usbRow, uRow), (streamRow, sRow), (lockRow, lRow)] {
            row.widthAnchor.constraint(equalTo: wrapper.widthAnchor).isActive = true
        }

        guard let content = connectionCard.contentView else { return connectionCard }
        content.addSubview(body)
        NSLayoutConstraint.activate([
            body.topAnchor.constraint(equalTo: content.topAnchor),
            body.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        return connectionCard
    }

    // MARK: - Services

    private func buildServicesSection() -> NSView {
        for toggle in [touchSwitch, systemAudioSwitch, micSwitch, cameraSwitch, clipboardSwitch, remoteAccessSwitch] {
            toggle.controlSize = .mini
        }
        clipboardSwitch.target = self
        clipboardSwitch.action = #selector(onToggleClipboard)
        clipboardSwitch.setAccessibilityLabel("Tablet clipboard to Mac")
        clipboardChip.setAction(self, #selector(onNoop))
        remoteAccessSwitch.target = self
        remoteAccessSwitch.action = #selector(onToggleRemoteAccess)
        remoteAccessSwitch.setAccessibilityLabel("Allow files and terminal access from tablet")
        touchSwitch.target = self
        touchSwitch.action = #selector(onToggleTouch)
        touchSwitch.setAccessibilityLabel("Touch control")
        systemAudioSwitch.target = self
        systemAudioSwitch.action = #selector(onToggleSystemAudio)
        systemAudioSwitch.setAccessibilityLabel("Mac audio to tablet")
        micSwitch.target = self
        micSwitch.action = #selector(onToggleMic)
        micSwitch.setAccessibilityLabel("Tablet mic to Mac")
        cameraSwitch.target = self
        cameraSwitch.action = #selector(onToggleCamera)
        cameraSwitch.setAccessibilityLabel("Tablet camera to Mac")
        tabletCameraChip.setAction(self, #selector(onShowCameraWindow))
        cameraFacingChip.setAction(self, #selector(onSwitchCameraFacing))
        webcamChip.setAction(self, #selector(onWebcamChip))

        screenChip.setAction(self, #selector(onGrantScreen))
        localNetChip.setAction(self, #selector(onOpenLocalNetwork))
        accessChip.setAction(self, #selector(onGrantAccessibility))
        audioScreenChip.setAction(self, #selector(onGrantScreen))
        audioActiveChip.setAction(self, #selector(onNoop))
        micDriverChip.setAction(self, #selector(onInstallMicDriver))
        tabletMicChip.setAction(self, #selector(onNoop))
        micInputChip.setAction(self, #selector(onOpenSoundInput))

        displayServiceStatus.font = .systemFont(ofSize: 10.5, weight: .medium)
        displayServiceStatus.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [
            makeCaption("SERVICES"),
            makeServiceRow(icon: "display", title: "Second screen", trailing: displayServiceStatus,
                           chips: [screenChip, localNetChip]),
            makeServiceRow(icon: "hand.tap", title: "Touch & keyboard control", trailing: touchSwitch,
                           chips: [accessChip]),
            makeServiceRow(icon: "speaker.wave.2", title: "Mac audio to tablet", trailing: systemAudioSwitch,
                           chips: [audioScreenChip, audioActiveChip]),
            makeServiceRow(icon: "mic", title: "Tablet mic to Mac", trailing: micSwitch,
                           chips: [micDriverChip, tabletMicChip, micInputChip]),
            makeServiceRow(icon: "camera", title: "Tablet camera to Mac", trailing: cameraSwitch,
                           chips: [tabletCameraChip, cameraFacingChip, webcamChip]),
            makeServiceRow(icon: "doc.on.clipboard", title: "Tablet clipboard to Mac", trailing: clipboardSwitch,
                           chips: [clipboardChip]),
            makeServiceRow(icon: "folder", title: "Allow tablet files & terminal", trailing: remoteAccessSwitch,
                           chips: []),
            makeSeparator(),
        ])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 10
        stack.detachesHiddenViews = true
        stack.setContentHuggingPriority(.required, for: .vertical)
        for row in stack.arrangedSubviews {
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        return stack
    }

    private func makeServiceRow(icon: String, title: String, trailing: NSView, chips: [ChipButton]) -> NSView {
        let tile = NSBox()
        tile.boxType = .custom
        tile.cornerRadius = 7
        tile.borderWidth = 1
        tile.borderColor = NSColor.separatorColor
        tile.fillColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.12)
        tile.contentViewMargins = .zero
        let image = NSImageView(image: symbol(icon, size: 13, weight: .medium))
        image.contentTintColor = .labelColor
        image.translatesAutoresizingMaskIntoConstraints = false
        tile.contentView?.addSubview(image)
        tile.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            tile.widthAnchor.constraint(equalToConstant: 28),
            tile.heightAnchor.constraint(equalToConstant: 28),
        ])
        if let content = tile.contentView {
            NSLayoutConstraint.activate([
                image.centerXAnchor.constraint(equalTo: content.centerXAnchor),
                image.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            ])
        }

        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12.5, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [label, NSView(), trailing])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6

        let chipStack = NSStackView(views: chips)
        chipStack.orientation = .vertical
        chipStack.alignment = .leading
        chipStack.spacing = 4
        chipStack.detachesHiddenViews = true

        let texts = NSStackView(views: [header, chipStack])
        texts.orientation = .vertical
        texts.alignment = .width
        texts.spacing = 5
        texts.detachesHiddenViews = true

        let row = NSStackView(views: [tile, texts])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 10
        texts.trailingAnchor.constraint(equalTo: row.trailingAnchor).isActive = true  // toggles line up on the right
        header.widthAnchor.constraint(equalTo: texts.widthAnchor).isActive = true
        chipStack.widthAnchor.constraint(equalTo: texts.widthAnchor).isActive = true  // chips stay on the left
        return row
    }

    private func updateServices(_ snapshot: HostController.Snapshot) {
        let running = snapshot.host.running
        let connected = snapshot.host.clientIP != nil

        screenChip.show(snapshot.hasScreenRecording ? .ok : .missing, "Screen Recording")
        localNetChip.isHidden = !snapshot.host.localNetworkBlocked
        localNetChip.show(.missing, "Local Network (open settings)")
        if !running {
            displayServiceStatus.stringValue = "Host stopped"
            displayServiceStatus.textColor = .secondaryLabelColor
        } else if connected {
            displayServiceStatus.stringValue = "In use by tablet"
            displayServiceStatus.textColor = .systemGreen
        } else {
            displayServiceStatus.stringValue = "Ready"
            displayServiceStatus.textColor = .secondaryLabelColor
        }

        accessChip.show(snapshot.hasAccessibility ? .ok : (snapshot.inputEnabled ? .missing : .neutral), "Accessibility")

        systemAudioSwitch.state = snapshot.systemAudioEnabled ? .on : .off
        remoteAccessSwitch.state = snapshot.remoteAccessEnabled ? .on : .off
        audioScreenChip.show(snapshot.hasScreenRecording ? .ok : .missing, "Screen Recording")
        audioActiveChip.isHidden = !(snapshot.systemAudioEnabled && snapshot.host.systemAudioActive)
        audioActiveChip.show(.info, "Playing on the tablet")

        micSwitch.state = snapshot.micEnabled ? .on : .off
        if snapshot.micInstalling {
            micDriverChip.show(.neutral, "Memasang driver RevDesk Mic…")
        } else {
            switch snapshot.micDriver {
            case .ready: micDriverChip.show(.ok, "Driver RevDesk Mic")
            case .outdated: micDriverChip.show(.missing, "Update RevDesk Mic driver")
            case .notInstalled: micDriverChip.show(snapshot.micEnabled ? .missing : .neutral, "Install RevDesk Mic driver")
            }
        }
        let micOn = snapshot.micEnabled && snapshot.micDriver != .notInstalled
        tabletMicChip.isHidden = !(micOn && connected)
        switch snapshot.host.tabletMic {
        case .some(.active): tabletMicChip.show(.ok, "Tablet mic active")
        case .some(.denied): tabletMicChip.show(.missing, "Allow microphone access on the tablet")
        case .some(.unavailable): tabletMicChip.show(.missing, "Could not open tablet mic")
        case .some(.off): tabletMicChip.show(.neutral, "Waiting for tablet mic…")
        case .none: tabletMicChip.show(.neutral, "Update RevDesk on the tablet")
        }
        micInputChip.isHidden = !micOn
        micInputChip.show(.info, "Select \u{201C}RevDesk Mic\u{201D} in your app")

        cameraSwitch.state = snapshot.cameraEnabled ? .on : .off
        tabletCameraChip.isHidden = !(snapshot.cameraEnabled && connected)
        switch snapshot.host.tabletCamera?.state {
        case .some(.active) where snapshot.revDeskCameraReady: tabletCameraChip.show(.ok, "Tablet camera active · View")
        case .some(.active): tabletCameraChip.show(.ok, "Shown in the \u{201C}Tablet Camera\u{201D} window")
        case .some(.denied): tabletCameraChip.show(.missing, "Allow camera access on the tablet")
        case .some(.unavailable): tabletCameraChip.show(.missing, "Could not open tablet camera")
        case .some(.off): tabletCameraChip.show(.neutral, "Waiting for tablet camera…")
        case .none: tabletCameraChip.show(.neutral, "Update RevDesk on the tablet")
        }
        cameraFacingChip.isHidden = !snapshot.cameraEnabled
        webcamChip.isHidden = !snapshot.cameraEnabled
        switch snapshot.cameraExtension {
        case .notBundled where snapshot.dalInstalling: webcamChip.show(.neutral, "Installing RevDesk Camera…")
        case .notBundled where snapshot.dalPlugin == .notInstalled:
            webcamChip.show(.missing, "Install RevDesk Camera")
        case .notBundled where snapshot.dalPlugin == .blocked:
            webcamChip.show(.missing, "RevDesk Camera: allow once in Recovery (click)")
        case .notBundled:
            if snapshot.host.virtualCamera == .sending {
                webcamChip.show(.ok, "RevDesk Camera active \u{00B7} Zen, CapCut")
            } else {
                webcamChip.show(.info, "RevDesk Camera ready \u{00B7} Zen, CapCut")
            }
        case .notInApplications: webcamChip.show(.missing, "Move RevDesk to Applications")
        case .installing: webcamChip.show(.neutral, "Installing RevDesk Camera…")
        case .needsApproval: webcamChip.show(.missing, "Allow RevDesk Camera in System Settings")
        case .failed(let reason): webcamChip.show(.missing, "RevDesk Camera: \(reason)")
        case .idle, .installed:
            switch snapshot.host.virtualCamera {
            case .sending: webcamChip.show(.ok, "Select \u{201C}RevDesk Camera\u{201D} in Discord/Zoom")
            case .ready: webcamChip.show(.info, "RevDesk Camera ready")
            case .unavailable: webcamChip.show(.neutral, "Waiting for RevDesk Camera…")
            }
        }
        cameraFacingChip.show(.info, snapshot.cameraFacing == .front ? "Front camera · Switch" : "Rear camera · Switch")

        clipboardSwitch.state = snapshot.clipboardFromTabletEnabled ? .on : .off
        let clipboardOn = snapshot.clipboardFromTabletEnabled
        if clipboardOn, connected, snapshot.host.tabletClipboard == false {
            clipboardChip.show(.neutral, "Update RevDesk on the tablet")
        } else if clipboardOn, let last = snapshot.host.lastClipboardFromTablet {
            let time = Self.clipboardTimeFormatter.string(from: last.date)
            clipboardChip.show(.ok, "Last at \(time) \u{00B7} \(last.characters) characters")
        } else if clipboardOn, connected {
            clipboardChip.show(.info, "Copy on the tablet, then press \u{2318}V on the Mac")
        }
        clipboardChip.isHidden = !clipboardOn || (!connected && snapshot.host.lastClipboardFromTablet == nil)
    }

    private static let clipboardTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    // MARK: - Remembered devices

    private func buildDevicesSection() -> NSView {
        autoApproveSwitch.controlSize = .mini
        autoApproveSwitch.target = self
        autoApproveSwitch.action = #selector(onToggleAutoApprove)
        autoApproveSwitch.setAccessibilityLabel("Save new devices automatically")

        let caption = makeCaption("SAVED DEVICES")
        devicesCount.font = .monospacedDigitSystemFont(ofSize: 10, weight: .semibold)
        devicesCount.textColor = .tertiaryLabelColor
        let header = NSStackView(views: [caption, NSView(), devicesCount])
        header.orientation = .horizontal

        let lock = NSImageView(image: symbol("lock", size: 11, weight: .medium) ?? NSImage())
        lock.contentTintColor = .secondaryLabelColor
        let autoLabel = NSTextField(labelWithString: "Save new devices automatically")
        autoLabel.font = .systemFont(ofSize: 12)
        autoLabel.toolTip = "After a tablet connects with the correct PIN, it can reconnect without entering it again."
        autoLabel.lineBreakMode = .byTruncatingTail
        autoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let autoRow = NSStackView(views: [lock, autoLabel, NSView(), autoApproveSwitch])
        autoRow.orientation = .horizontal
        autoRow.alignment = .centerY
        autoRow.spacing = 6

        devicesList.orientation = .vertical
        devicesList.alignment = .width
        devicesList.spacing = 6

        let stack = NSStackView(views: [header, autoRow, devicesList, makeSeparator()])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 7
        return stack
    }

    private func renderDevices(_ snapshot: HostController.Snapshot) {
        autoApproveSwitch.state = snapshot.autoApproveDevices ? .on : .off
        devicesCount.stringValue = "\(snapshot.pairedDevices.count)/\(PairedDeviceStore.maxDevices)"
        let online = snapshot.host.activeDeviceId
        let key = snapshot.pairedDevices.map {
            "\($0.id)|\($0.name)|\($0.lastConnection ?? "")|\(($0.knownConnections ?? []).joined(separator: "/"))"
        }.joined(separator: ",")
            + "#\(online ?? "")|\(snapshot.host.activeConnection ?? "")|\(snapshot.host.transport.map { "\($0)" } ?? "")"
        guard key != renderedDevicesKey else { return }
        renderedDevicesKey = key
        devicesList.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if snapshot.pairedDevices.isEmpty {
            let empty = NSTextField(wrappingLabelWithString: "No saved devices. Tablets are saved after their first PIN connection and can then connect without a PIN.")
            empty.font = .systemFont(ofSize: 10.5)
            empty.textColor = .secondaryLabelColor
            devicesList.addArrangedSubview(empty)
            return
        }
        let sorted = snapshot.pairedDevices.sorted { ($0.lastSeen ?? $0.approvedAt) > ($1.lastSeen ?? $1.approvedAt) }
        for device in sorted {
            let isOnline = device.id == online
            var connection = device.lastConnection
            if isOnline, let kind = snapshot.host.activeConnection, let transport = snapshot.host.transport {
                connection = "\(kind) · \(transport == .udp ? "UDP" : "TCP")"
            }
            devicesList.addArrangedSubview(makeDeviceRow(device, online: isOnline, connection: connection))
        }
    }

    private func makeDeviceRow(_ device: PairedDevice, online: Bool, connection: String?) -> NSView {
        let icon = NSImageView(image: symbol("ipad.landscape", size: 14, weight: .regular) ?? NSImage())
        icon.contentTintColor = .secondaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)

        let name = NSTextField(labelWithString: device.name)
        name.font = .systemFont(ofSize: 12.5, weight: .semibold)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let pill = NSTextField(labelWithString: online ? "● Online" : "● Offline")
        pill.font = .systemFont(ofSize: 10, weight: .medium)
        pill.textColor = online ? .systemGreen : .tertiaryLabelColor

        let rename = NSButton(title: "", target: self, action: #selector(onRenameDevice(_:)))
        configureIconButton(rename, icon: "pencil", label: "Rename \(device.name)", action: #selector(onRenameDevice(_:)))
        rename.identifier = NSUserInterfaceItemIdentifier(device.id)

        let titleRow = NSStackView(views: [name, pill, rename])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 5

        let date = Self.deviceDateFormatter.string(from: device.approvedAt)
        var detailText = "Saved \(date)"
        if let connection, !connection.isEmpty {
            detailText += online ? " · via \(connection)" : " · last used \(connection)"
        }
        if let known = device.knownConnections, known.count > 1 {
            detailText += " · routes: \(known.joined(separator: ", "))"
        }
        let detail = NSTextField(labelWithString: detailText)
        detail.font = .systemFont(ofSize: 10.5)
        detail.textColor = online ? .labelColor : .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.toolTip = detailText

        let texts = NSStackView(views: [titleRow, detail])
        texts.orientation = .vertical
        texts.alignment = .leading
        texts.spacing = 2

        let remove = NSButton(title: "Remove", target: self, action: #selector(onRemoveDevice(_:)))
        remove.bezelStyle = .rounded
        remove.controlSize = .small
        remove.identifier = NSUserInterfaceItemIdentifier(device.id)
        remove.setAccessibilityLabel("Remove \(device.name)")

        let row = NSStackView(views: [icon, texts, NSView(), remove])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private static let deviceDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "dd/MM/yyyy"
        return f
    }()

    @objc private func onToggleAutoApprove() { controller.autoApproveDevices = autoApproveSwitch.state == .on }

    @objc private func onRemoveDevice(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let device = controller.pairedDevices.devices.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Remove \(device.name)?"
        alert.informativeText = "This tablet will need the PIN to connect again. The current session will end."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        controller.removePairedDevice(id: id)
    }

    @objc private func onRenameDevice(_ sender: NSButton) {
        guard let id = sender.identifier?.rawValue,
              let device = controller.pairedDevices.devices.first(where: { $0.id == id }) else { return }
        let alert = NSAlert()
        alert.messageText = "Rename device"
        let field = NSTextField(string: device.name)
        field.frame = NSRect(x: 0, y: 0, width: 220, height: 22)
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        controller.renamePairedDevice(id: id, to: field.stringValue)
    }

    private func buildSettingsSection() -> NSView {
        touchSwitch.controlSize = .mini
        touchSwitch.target = self
        touchSwitch.action = #selector(onToggleTouch)
        touchSwitch.setAccessibilityLabel("Touch control")

        resolutionPopup.removeAllItems()
        resolutionPopup.addItems(withTitles: DisplayPreset.allCases.map(\.label))
        resolutionPopup.controlSize = .small
        resolutionPopup.font = .systemFont(ofSize: 11.5)
        resolutionPopup.target = self
        resolutionPopup.action = #selector(onSelectResolution)
        resolutionPopup.setAccessibilityLabel("Display resolution")

        hidpiSwitch.controlSize = .mini
        hidpiSwitch.target = self
        hidpiSwitch.action = #selector(onToggleHiDPI)
        hidpiSwitch.setAccessibilityLabel("Mode Retina HiDPI")

        sharpQualitySwitch.controlSize = .mini
        sharpQualitySwitch.target = self
        sharpQualitySwitch.action = #selector(onToggleSharpQuality)
        sharpQualitySwitch.setAccessibilityLabel("Sharp text High H.264 profile")

        mirrorSwitch.controlSize = .mini
        mirrorSwitch.target = self
        mirrorSwitch.action = #selector(onToggleMirror)
        mirrorSwitch.setAccessibilityLabel("Automatically mirror the Mac screen when a tablet connects")

        remoteSwitch.controlSize = .mini
        remoteSwitch.target = self
        remoteSwitch.action = #selector(onToggleRemote)
        remoteSwitch.setAccessibilityLabel("Remote mode across networks")

        tunnelSwitch.controlSize = .mini
        tunnelSwitch.target = self
        tunnelSwitch.action = #selector(onToggleTunnel)
        tunnelSwitch.setAccessibilityLabel("Cloudflare Tunnel WSS port 443")

        usbSwitch.controlSize = .mini
        usbSwitch.target = self
        usbSwitch.action = #selector(onToggleUsb)
        usbSwitch.setAccessibilityLabel("USB cable (adb reverse)")

        autoStartSwitch.controlSize = .mini
        autoStartSwitch.target = self
        autoStartSwitch.action = #selector(onToggleAutoStart)
        autoStartSwitch.setAccessibilityLabel("Start automatically when RevDesk opens")

        let stack = NSStackView(views: [
            makeCaption("SETTINGS"),
            makePopupRow(title: "Resolution", popup: resolutionPopup),
            makeSettingRow(title: "Mirror Mac screen when connected", toggle: mirrorSwitch),
            makeSettingRow(title: "Mode Retina (HiDPI)", toggle: hidpiSwitch),
            makeSettingRow(title: "Sharp text (High H.264)", toggle: sharpQualitySwitch),
            makeSettingRow(title: "Remote mode (VPN / across networks)", toggle: remoteSwitch),
            makeSettingRow(title: "Cloudflare Tunnel (WSS :443)", toggle: tunnelSwitch),
            makeSettingRow(title: "USB cable (adb reverse)", toggle: usbSwitch),
            makeSettingRow(title: "Start automatically when opened", toggle: autoStartSwitch),
        ])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 7
        stack.setContentHuggingPriority(.required, for: .vertical)
        return stack
    }

    private func buildAwdlTip() -> NSView {
        configureCard(awdlRow, fill: NSColor.quaternaryLabelColor.withAlphaComponent(0.10))
        let tip = NSTextField(wrappingLabelWithString: "Tip: Turn off AWDL (AirDrop) if you notice periodic lag.")
        tip.font = .systemFont(ofSize: 10.5)
        tip.textColor = .secondaryLabelColor
        let copyCmd = NSButton(title: "Copy command", target: self, action: #selector(onCopyAwdlCmd))
        copyCmd.bezelStyle = .rounded
        copyCmd.controlSize = .mini

        let row = NSStackView(views: [tip, copyCmd])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 8)
        row.translatesAutoresizingMaskIntoConstraints = false

        guard let content = awdlRow.contentView else { return awdlRow }
        content.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: content.topAnchor),
            row.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            row.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        return awdlRow
    }

    private func buildFooter() -> NSView {
        let logButton = NSButton(title: "Log", target: self, action: #selector(onLogs))
        logButton.bezelStyle = .inline
        logButton.controlSize = .small
        logButton.image = symbol("doc.text", size: 11, weight: .regular)
        logButton.imagePosition = .imageLeading

        let customPinButton = NSButton(title: "Pairing Key…", target: self, action: #selector(onCustomPin))
        customPinButton.bezelStyle = .inline
        customPinButton.controlSize = .small

        let quitButton = NSButton(title: "Quit", target: self, action: #selector(onQuitClicked))
        quitButton.bezelStyle = .inline
        quitButton.controlSize = .small
        quitButton.keyEquivalent = "q"
        quitButton.keyEquivalentModifierMask = .command

        let row = NSStackView(views: [logButton, customPinButton, NSView(), quitButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    // MARK: - Helpers

    private func configureCard(_ box: NSBox, fill: NSColor) {
        box.boxType = .custom
        box.borderWidth = 0
        box.cornerRadius = 9
        box.fillColor = fill
        box.contentViewMargins = .zero
    }

    private func makeCaption(_ text: String) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 10, weight: .semibold)
        label.textColor = .tertiaryLabelColor
        label.alignment = .left
        label.setContentHuggingPriority(.init(1), for: .horizontal)
        return label
    }

    private func makeSeparator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    private func makeInfoRow(label: String, valueView: NSView, trailing: NSView?) -> NSStackView {
        let key = NSTextField(labelWithString: label)
        key.font = .systemFont(ofSize: 11.5)
        key.textColor = .secondaryLabelColor
        key.widthAnchor.constraint(equalToConstant: 48).isActive = true

        valueView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        valueView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var views: [NSView] = [key, valueView]
        if let trailing { views.append(trailing) }
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        return row
    }

    private func makeSettingRow(title: String, toggle: NSSwitch) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .labelColor
        let row = NSStackView(views: [label, NSView(), toggle])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func makePopupRow(title: String, popup: NSPopUpButton) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .labelColor
        popup.setContentHuggingPriority(.required, for: .horizontal)
        let row = NSStackView(views: [label, NSView(), popup])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    private func configureIconButton(_ button: NSButton, icon: String, label: String, action: Selector) {
        button.image = symbol(icon, size: 12, weight: .medium)
        button.bezelStyle = .texturedRounded
        button.isBordered = false
        button.contentTintColor = .secondaryLabelColor
        button.target = self
        button.action = action
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    private func symbol(_ name: String, size: CGFloat, weight: NSFont.Weight) -> NSImage {
        let cfg = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
        return img ?? NSImage()
    }

    private func formatPin(_ pin: String) -> String {
        guard pin.count == 6 else { return pin }
        let mid = pin.index(pin.startIndex, offsetBy: 3)
        return "\(pin[..<mid]) \(pin[mid...])"
    }

    private func compactDisplay(_ description: String) -> String {
        // Turn "1280x800 pt, 1280x800 px @ 60 Hz, posisi (...)" into "1280×800 @ 60 Hz"
        if let range = description.range(of: " @ ") {
            let left = description[..<range.lowerBound].components(separatedBy: ",").first ?? ""
            let cleaned = left.replacingOccurrences(of: " pt", with: "").replacingOccurrences(of: "x", with: "×")
            let right = description[range.upperBound...].components(separatedBy: ",").first ?? ""
            return "\(cleaned) @ \(right)"
        }
        return description
    }

    private func flashCopy(_ button: NSButton, timer: inout Timer?) {
        button.image = symbol("checkmark", size: 12, weight: .semibold)
        button.contentTintColor = .systemGreen
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: false) { [weak self, weak button] _ in
            guard let self, let button else { return }
            button.image = self.symbol("doc.on.doc", size: 12, weight: .medium)
            button.contentTintColor = .secondaryLabelColor
        }
    }

    // MARK: - Actions

    @objc private func onTogglePower() { controller.toggle() }

    @objc private func onCopyPin() {
        guard let pin = latestSnapshot?.pin else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(pin, forType: .string)
        flashCopy(copyPinButton, timer: &pinCopyTimer)
    }

    @objc private func onRefreshPin() { controller.regeneratePin() }

    @objc private func onToggleQr() {
        qrVisible.toggle()
        qrToggleButton.contentTintColor = qrVisible ? .controlAccentColor : .secondaryLabelColor
        if let snapshot = latestSnapshot {
            apply(snapshot)
        }
    }

    @objc private func onSelectQrSegment() {
        selectedQrIndex = qrSegment.selectedSegment
        if let snapshot = latestSnapshot {
            updateQrCard(snapshot)
        }
    }

    private func updateQrCard(_ snapshot: HostController.Snapshot) {
        // One QR for every route that is live right now (one shared secret): the tablet tries them
        // in this order, fastest first, so the same code works on the cable, at home and away.
        var routes: [QrPayload.Route] = []
        var labels: [String] = []
        if case .ready(_, let model) = snapshot.host.usbState {
            routes.append(QrPayload.Route(mode: .usb, host: "127.0.0.1", port: snapshot.port))
            labels.append("USB (\(model?.replacingOccurrences(of: "_", with: "-") ?? "cable"))")
        }
        for lan in snapshot.addresses.prefix(2) {
            routes.append(QrPayload.Route(mode: .lan, host: lan.address, port: snapshot.port))
            labels.append("LAN \(lan.address)")
        }
        for vpn in snapshot.vpnAddresses.prefix(2) {
            routes.append(QrPayload.Route(mode: .remote, host: vpn.address, port: snapshot.port))
            labels.append("VPN \(vpn.isIPv6 ? "[\(vpn.address)]" : vpn.address)")
        }
        if case .ready(let wssUrl) = snapshot.host.tunnelState,
           wssUrl.hasPrefix("wss://"),
           let endpoint = TunnelConfig.parseTunnelUrl(wssUrl) {
            routes.append(QrPayload.Route(mode: .wss, host: endpoint.urlString, port: endpoint.port))
            labels.append("WSS \(endpoint.host)")
        }
        var choices: [(title: String, payload: QrPayload, caption: String)] = []
        if let combined = QrPayload(routes: routes, secret: snapshot.pin) {
            // Labels of routes the secret rules dropped (e.g. WSS with a 6-digit PIN) are left out.
            let kept = labels.enumerated().filter { idx, _ in
                idx < routes.count && combined.routes.contains(where: {
                    $0.mode == routes[idx].mode && AddressClassifier.normalizeHost($0.host) == AddressClassifier.normalizeHost(routes[idx].host)
                        || ($0.mode == .wss && routes[idx].mode == .wss)
                })
            }.map { $0.element }
            let modes = ["LAN", "VPN", "WSS"].filter { mode in
                kept.contains { $0.hasPrefix(mode + " ") }
            }
            choices.append(("All", combined, "One QR code for all connections " + modes.joined(separator: " · ")))
        }
        qrChoices = choices
        qrToggleButton.isEnabled = snapshot.host.running && !choices.isEmpty
        if !snapshot.host.running || !qrVisible || choices.isEmpty {
            qrCard.isHidden = true
            return
        }
        qrCard.isHidden = false
        if selectedQrIndex >= choices.count {
            selectedQrIndex = choices.count - 1
        }
        qrSegment.segmentCount = choices.count
        for (idx, item) in choices.enumerated() {
            qrSegment.setLabel(item.title, forSegment: idx)
        }
        qrSegment.selectedSegment = selectedQrIndex
        qrSegment.isHidden = choices.count <= 1

        let active = choices[selectedQrIndex]
        qrCaptionLabel.stringValue = active.caption
        guard let uri = active.payload.encodeURI() else { return }
        if uri != lastQrText {
            lastQrText = uri
            qrImageView.image = renderQrImage(for: uri, size: 352)
        }
    }

    private func renderQrImage(for text: String, size: CGFloat) -> NSImage? {
        guard let data = text.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator")
        else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scale = max(1, floor(size / output.extent.width))
        let transformed = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = ciContext.createCGImage(transformed, from: transformed.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: size / 2, height: size / 2))
    }

    @objc private func onCopyAddress() {
        guard let snapshot = latestSnapshot, let first = snapshot.addresses.first else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(first.address):\(snapshot.port)", forType: .string)
        flashCopy(copyAddrButton, timer: &addrCopyTimer)
    }

    @objc private func onCopyVpnAddress() {
        guard let snapshot = latestSnapshot, let vpn = snapshot.vpnAddresses.first else { return }
        let host = vpn.isIPv6 ? "[\(vpn.address)]" : vpn.address
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("\(host):\(snapshot.port)", forType: .string)
        flashCopy(copyVpnButton, timer: &addrCopyTimer)
    }

    @objc private func onCopyWssUrl() {
        guard let snapshot = latestSnapshot, case .ready(let url) = snapshot.host.tunnelState, url.hasPrefix("wss://") else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        flashCopy(copyWssButton, timer: &addrCopyTimer)
    }

    @objc private func onOpenDisplays() { controller.openDisplaysSettings() }
    @objc private func onUnlockLocalInput() { controller.unlockLocalInput() }
    @objc private func onGrantScreen() { controller.requestScreenRecording() }
    @objc private func onGrantAccessibility() { controller.requestAccessibility() }
    @objc private func onOpenLocalNetwork() { controller.openLocalNetworkSettings() }
    @objc private func onToggleTouch() { controller.inputEnabled = touchSwitch.state == .on }
    @objc private func onToggleSystemAudio() { controller.systemAudioEnabled = systemAudioSwitch.state == .on }
    @objc private func onToggleRemoteAccess() { controller.remoteAccessEnabled = remoteAccessSwitch.state == .on }
    @objc private func onToggleClipboard() { controller.clipboardFromTabletEnabled = clipboardSwitch.state == .on }
    @objc private func onToggleMic() { controller.micEnabled = micSwitch.state == .on }
    @objc private func onToggleCamera() { controller.cameraEnabled = cameraSwitch.state == .on }
    @objc private func onWebcamChip() {
        if controller.cameraInstaller.state == .notBundled {
            switch controller.dalPlugin {
            case .notInstalled: controller.installDalPlugin()
            case .blocked: showRecoverySteps()
            case .ready: break
            }
            return
        }
        switch controller.cameraInstaller.state {
        case .needsApproval: controller.cameraInstaller.openSettings()
        case .failed, .idle: controller.cameraInstaller.activate()
        default: break
        }
    }

    /// macOS loads third-party camera plug-ins only after a one-time override set in Recovery.
    private func showRecoverySteps() {
        let alert = NSAlert()
        alert.messageText = "Allow the camera plug-in (one-time setup)"
        alert.informativeText = """
            Change this setting in macOS Recovery to load RevDesk Camera:

            1. Shut down the Mac. Hold the power button until you see "Loading startup options". Select Options, then Continue.
            2. If prompted, select an administrator account and enter its password.
            3. Open Utilities → Terminal.
            4. Type the command below and press Return. Enter your password if prompted:
               \(DalCameraPlugin.recoveryCommand)
            5. Type reboot and press Return.

            After the Mac restarts, open RevDesk and select RevDesk Camera in your app. The plug-in works with apps that accept it, such as Firefox-based browsers like Zen, CapCut and Microsoft Office. Discord desktop, Chrome, Safari, Zoom, Teams and FaceTime do not support it. The menu bar camera indicator stays off for this plug-in.
            """
        alert.addButton(withTitle: "Copy Command")
        alert.addButton(withTitle: "Close")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(DalCameraPlugin.recoveryCommand, forType: .string)
        }
    }

    @objc private func onShowCameraWindow() { controller.onShowCameraWindow?() }
    @objc private func onSwitchCameraFacing() {
        controller.cameraFacing = controller.cameraFacing == .front ? .back : .front
    }
    @objc private func onInstallMicDriver() { controller.installMicDriver() }
    @objc private func onOpenSoundInput() { controller.openSoundInputSettings() }
    @objc private func onNoop() {}
    @objc private func onSelectResolution() {
        let index = resolutionPopup.indexOfSelectedItem
        guard DisplayPreset.allCases.indices.contains(index) else { return }
        controller.resolutionPreset = DisplayPreset.allCases[index]
    }
    @objc private func onToggleHiDPI() { controller.hiDPI = hidpiSwitch.state == .on }
    @objc private func onToggleSharpQuality() { controller.sharpQuality = sharpQualitySwitch.state == .on }
    @objc private func onToggleMirror() { controller.mirrorByDefault = mirrorSwitch.state == .on }
    @objc private func onToggleRemote() { controller.remoteMode = remoteSwitch.state == .on }
    @objc private func onToggleTunnel() { controller.tunnelEnabled = tunnelSwitch.state == .on }
    @objc private func onToggleUsb() { controller.usbEnabled = usbSwitch.state == .on }
    @objc private func onToggleAutoStart() { controller.autoStart = autoStartSwitch.state == .on }

    @objc private func onCopyAwdlCmd() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("sudo ifconfig awdl0 down", forType: .string)
    }

    @objc private func onLogs() { onShowLogs() }
    @objc private func onQuitClicked() { onQuit() }

    @objc private func onCustomPin() {
        let alert = NSAlert()
        alert.messageText = "Pairing PIN / Key (memory only)"
        alert.informativeText = "Enter a 6-digit PIN for LAN or a 12–128 character passphrase for remote connections. RevDesk keeps it in memory."
        alert.addButton(withTitle: "Apply")
        alert.addButton(withTitle: "PIN Acak")
        alert.addButton(withTitle: "Cancel")

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "6-digit PIN or passphrase"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            if !controller.setCustomPin(field.stringValue) {
                let err = NSAlert()
                err.messageText = controller.tunnelEnabled
                    ? "Cloudflare Tunnel requires a passphrase of 12–128 characters without control characters."
                    : "Enter a 6-digit PIN or a passphrase of 12–128 characters without control characters."
                err.runModal()
            }
        } else if response == .alertSecondButtonReturn {
            controller.clearCustomPin()
        }
    }
}

/// A small rounded pill under a service: a green check when ready, orange when it needs the user
/// (click to fix), grey for waiting, blue for plain information.
final class ChipButton: NSButton {
    enum Kind { case ok, missing, neutral, info }

    private var kind: Kind = .neutral
    private var text = ""

    init() {
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .inline
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        imagePosition = .imageLeading
        imageHugsTitle = true
        setContentHuggingPriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    func setAction(_ target: AnyObject, _ action: Selector) {
        self.target = target
        self.action = action
    }

    func show(_ kind: Kind, _ text: String) {
        guard kind != self.kind || text != self.text else { return }
        self.kind = kind
        self.text = text
        let color: NSColor
        let symbolName: String
        switch kind {
        case .ok: color = .systemGreen; symbolName = "checkmark.circle"
        case .missing: color = .systemOrange; symbolName = "exclamationmark.circle"
        case .neutral: color = .secondaryLabelColor; symbolName = "circle.dashed"
        case .info: color = .systemBlue; symbolName = "info.circle"
        }
        let config = NSImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
        image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(config)
        contentTintColor = color
        attributedTitle = NSAttributedString(string: " " + text, attributes: [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .medium),
            .foregroundColor: color,
        ])
        isEnabled = kind == .missing || kind == .info || action != nil
        toolTip = kind == .missing ? "Click to fix" : nil
        updateLayer()
        invalidateIntrinsicContentSize()
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let color: NSColor
        switch kind {
        case .ok: color = .systemGreen
        case .missing: color = .systemOrange
        case .neutral: color = .secondaryLabelColor
        case .info: color = .systemBlue
        }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = color.withAlphaComponent(0.10).cgColor
            layer?.borderColor = color.withAlphaComponent(0.28).cgColor
        }
    }

    override var intrinsicContentSize: NSSize {
        let base = super.intrinsicContentSize
        return NSSize(width: base.width + 14, height: max(20, base.height + 4))
    }
}

private final class FlippedStackView: NSStackView {
    override var isFlipped: Bool { true }
}
