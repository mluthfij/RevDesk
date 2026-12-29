import AppKit
import AVFoundation
import CoreMedia
import RevDeskCore

/// "Tablet Camera": the tablet's camera, live, while the camera service is on and a tablet that
/// can send it is connected.
///
/// When "RevDesk Camera" carries the camera into other apps, this window is only a preview, like a
/// webcam's: it opens on request (from the popover) and closing it leaves the camera on. Without
/// RevDesk Camera it is the only place the camera shows: it opens by itself, and closing it turns the
/// service off.
final class CameraWindowController: NSWindowController, NSWindowDelegate {
    private let videoView = CameraVideoView()
    private let message = NSTextField(labelWithString: "")
    private let onUserClose: () -> Void
    private var hasFrame = false
    private var displaySize: CGSize?
    /// The service is on and a tablet that can send its camera is connected.
    private var isLive = false
    /// RevDesk Camera reaches other apps, so the window is only a preview.
    private var previewOnly = false

    init(onUserClose: @escaping () -> Void) {
        self.onUserClose = onUserClose
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Tablet Camera"
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.minSize = NSSize(width: 240, height: 160)
        window.setFrameAutosaveName("RevDeskCameraWindow")
        super.init(window: window)
        window.delegate = self

        let content = NSView()
        videoView.translatesAutoresizingMaskIntoConstraints = false
        message.translatesAutoresizingMaskIntoConstraints = false
        message.textColor = NSColor.white.withAlphaComponent(0.75)
        message.font = .systemFont(ofSize: 13)
        message.alignment = .center
        content.addSubview(videoView)
        content.addSubview(message)
        NSLayoutConstraint.activate([
            videoView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            videoView.topAnchor.constraint(equalTo: content.topAnchor),
            videoView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            message.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: content.widthAnchor, constant: -32),
        ])
        window.contentView = content
        if !window.setFrameUsingName("RevDeskCameraWindow") { window.center() }
    }

    required init?(coder: NSCoder) { nil }

    func apply(_ snapshot: HostController.Snapshot) {
        guard snapshot.cameraEnabled, let camera = snapshot.host.tabletCamera else {
            hide()
            return
        }
        isLive = true
        previewOnly = snapshot.revDeskCameraReady
        if camera.state == .active {
            videoView.orient(rotationDegrees: camera.rotationDegrees, mirrored: camera.facing == .front)
            let turned = camera.rotationDegrees % 180 != 0
            let size = CGSize(width: CGFloat(turned ? camera.height : camera.width),
                              height: CGFloat(turned ? camera.width : camera.height))
            if size.width > 0, size.height > 0, size != displaySize { fit(to: size) }
        } else {
            hasFrame = false
            videoView.flush()
        }
        switch camera.state {
        case .active: message.stringValue = hasFrame ? "" : "Waiting for video from the tablet…"
        case .off: message.stringValue = "Starting the tablet camera…"
        case .denied: message.stringValue = "Allow RevDesk to use the camera on the tablet."
        case .unavailable: message.stringValue = "The tablet could not open its camera.\nClose other apps using the camera."
        }
        // A preview waits to be asked for, instead of jumping over the app that uses the camera.
        guard !previewOnly, let window, !window.isVisible, !window.isMiniaturized else { return }
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Opens the window on request, out of the Dock too.
    func showPreview() {
        guard isLive, let window else { return }
        if window.isMiniaturized { window.deminiaturize(nil) }
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func enqueue(_ sample: CMSampleBuffer) {
        guard window?.isVisible == true else { return }
        videoView.enqueue(sample)
        if !hasFrame {
            hasFrame = true
            message.stringValue = ""
        }
    }

    private func fit(to size: CGSize) {
        displaySize = size
        guard let window else { return }
        window.contentAspectRatio = size
        let width = max(window.contentLayoutRect.width, 320)
        let frame = window.frameRect(forContentRect: NSRect(
            origin: window.frame.origin, size: CGSize(width: width, height: (width * size.height / size.width).rounded())))
        window.setFrame(frame.offsetBy(dx: 0, dy: window.frame.height - frame.height), display: true)
    }

    /// Tablet gone or service off: keep the setting, just take the window away.
    private func hide() {
        isLive = false
        hasFrame = false
        videoView.flush()
        window?.orderOut(nil)
    }

    /// Only the close button and ⌘W come here, not the app quitting. A preview just goes away; when the
    /// window was the only place the camera showed, closing it turns the service off.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        hasFrame = false
        videoView.flush()
        if !previewOnly { onUserClose() }
        return true
    }
}

/// Hosts an AVSampleBufferDisplayLayer that decodes the H.264 samples itself, turned upright and
/// mirrored like a selfie view for the front camera.
private final class CameraVideoView: NSView {
    private let displayLayer = AVSampleBufferDisplayLayer()
    private var rotationDegrees = 0
    private var mirrored = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
    }

    required init?(coder: NSCoder) { nil }

    func orient(rotationDegrees: Int, mirrored: Bool) {
        guard rotationDegrees != self.rotationDegrees || mirrored != self.mirrored else { return }
        self.rotationDegrees = rotationDegrees
        self.mirrored = mirrored
        needsLayout = true
    }

    func enqueue(_ sample: CMSampleBuffer) {
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
    }

    func flush() {
        displayLayer.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let turned = rotationDegrees % 180 != 0
        displayLayer.setAffineTransform(.identity)
        displayLayer.bounds = CGRect(origin: .zero, size: turned ? CGSize(width: bounds.height, height: bounds.width)
                                                                  : bounds.size)
        displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        // Clockwise on screen is a negative angle in AppKit's y-up space; mirror after turning.
        let turn = CGAffineTransform(rotationAngle: -CGFloat(rotationDegrees) * .pi / 180)
        displayLayer.setAffineTransform(mirrored ? turn.concatenating(CGAffineTransform(scaleX: -1, y: 1)) : turn)
        CATransaction.commit()
    }
}
