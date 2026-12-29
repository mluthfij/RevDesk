import AppKit
import Foundation

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let controller = HostController()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem!
    private var popoverVC: PopoverViewController!
    private var logWindow: LogWindowController?
    private var cameraWindow: CameraWindowController!
    private var terminating = false
    private var termSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // `kill` or a launcher stopping RevDesk: quit like the menu does, so the virtual display and
        // cloudflared are stopped instead of left behind.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            // From the run loop, not from inside this main-queue block: quitting waits for blocks
            // that the host's shutdown puts on the main queue, which cannot run while this one does.
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
        }
        source.resume()
        termSource = source

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(togglePopover)
            button.toolTip = "RevDesk — Second Monitor SM-T285"
            button.setAccessibilityLabel("RevDesk")
        }

        popoverVC = PopoverViewController(
            controller: controller,
            onShowLogs: { [weak self] in self?.showLogs() },
            onQuit: { NSApp.terminate(nil) }
        )
        popoverVC.maximumContentHeight = { [weak self] in
            let screen = self?.statusItem.button?.window?.screen ?? NSScreen.main
            return (screen?.visibleFrame.height ?? 800) - 30
        }
        popoverVC.onPreferredSizeChange = { [weak self] size in
            guard let self else { return }
            if self.popover.contentSize != size {
                self.popover.contentSize = size
            }
        }
        popover.contentViewController = popoverVC
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        cameraWindow = CameraWindowController { [weak self] in self?.controller.cameraEnabled = false }
        controller.onCameraSample = { [weak self] sample in self?.cameraWindow.enqueue(sample) }
        controller.onShowCameraWindow = { [weak self] in self?.cameraWindow.showPreview() }
        controller.onChange = { [weak self] snapshot in
            self?.updateStatusIcon(snapshot)
            self?.cameraWindow.apply(snapshot)
            if self?.popover.isShown == true {
                self?.popoverVC.apply(snapshot)
            }
        }
        controller.onLogLine = { [weak self] line in
            self?.logWindow?.appendLine(line)
        }
        updateStatusIcon(controller.snapshot())
        // Open once at launch so the user immediately sees where RevDesk lives in the menu bar.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, let button = self.statusItem.button, !self.popover.isShown else { return }
            self.popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !terminating, controller.isRunning else { return .terminateNow }
        terminating = true
        controller.stop {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        // Never hang shutdown if ScreenCaptureKit or Display teardown stalls.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func popoverWillShow(_ notification: Notification) {
        popoverVC.apply(controller.snapshot())
        popover.contentSize = popoverVC.measureContentSize()
        controller.setPolling(true)
    }

    func popoverDidClose(_ notification: Notification) {
        controller.setPolling(false)
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    private func showLogs() {
        if logWindow == nil {
            logWindow = LogWindowController(initialLines: controller.logLines) { [weak self] in
                self?.controller.clearLogs()
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        logWindow?.showWindow(nil)
        logWindow?.window?.makeKeyAndOrderFront(nil)
    }

    private func updateStatusIcon(_ snapshot: HostController.Snapshot) {
        guard let button = statusItem.button else { return }
        let symbolName: String
        let tooltip: String
        if !snapshot.host.running {
            symbolName = "display.2"
            tooltip = "RevDesk — Stopped"
        } else if snapshot.host.inputLock.isLocked {
            symbolName = "lock.display"
            tooltip = "RevDesk — Mac locked from tablet (press Ctrl+C on the Mac to unlock)"
        } else if snapshot.host.clientIP != nil {
            symbolName = "display.2"
            let mode = snapshot.host.transport == .tcp ? "TCP" : "UDP"
            tooltip = "RevDesk — Connected (\(mode))"
        } else {
            symbolName = "display.2"
            tooltip = "RevDesk — Waiting for tablet (PIN \(snapshot.pin))"
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 15, weight: snapshot.host.clientIP != nil ? .semibold : .regular)
        let image = (NSImage(systemSymbolName: symbolName, accessibilityDescription: "RevDesk")
            ?? NSImage(systemSymbolName: "display.2", accessibilityDescription: "RevDesk"))?.withSymbolConfiguration(cfg)
        if snapshot.host.clientIP != nil {
            image?.isTemplate = false
            let tint: NSColor = snapshot.host.inputLock.isLocked ? .systemOrange : .systemGreen
            button.image = image?.withSymbolConfiguration(cfg.applying(.init(paletteColors: [tint, .labelColor])))
                ?? image
        } else {
            image?.isTemplate = true
            button.image = image
            button.appearsDisabled = !snapshot.host.running
        }
        button.toolTip = tooltip
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
