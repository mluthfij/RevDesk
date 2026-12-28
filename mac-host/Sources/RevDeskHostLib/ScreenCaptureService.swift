import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import RevDeskCore

public enum ScreenCaptureError: Error, LocalizedError {
    case permissionDenied
    case displayNotFound(CGDirectDisplayID)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return """
                Izin Screen Recording belum aktif. Buka System Settings → Privacy & Security → Screen & System Audio Recording, \
                aktifkan untuk aplikasi RevDesk atau Terminal yang menjalankan host, lalu jalankan ulang.
                """
        case .displayNotFound(let id):
            return "ScreenCaptureKit tidak menemukan layar \(id). Pastikan layar RevDesk sudah dipilih sebagai Extend atau Share entire screen di macOS."
        }
    }
}

/// Captures one display as NV12 (the encoder's native input, so no colour conversion happens on
/// our side) and hands each new frame's IOSurface-backed pixel buffer straight to `onFrame`.
/// A display of another shape (the Mac's own, when the tablet mirrors it) is stretched to fill
/// the frame, so the tablet shows all of it with no bars.
///
/// Only frames whose status is `.complete` are forwarded: when nothing on screen changes,
/// ScreenCaptureKit sends nothing and neither do we.
///
/// While another display slides between Spaces, ScreenCaptureKit paints that display's windows
/// into our frames as black rectangles (up to the whole frame) and leaves some behind afterwards
/// (see `SpaceSlideDetector`). Frames are held during such a slide, so the tablet keeps the last
/// clean picture, and after it, or after any Space change, the stream is made to redraw in full.
///
/// Unchecked Sendable: frame and slide state is touched only on `queue`.
final class ScreenCaptureService: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let displayID: CGDirectDisplayID
    let width: Int
    let height: Int
    private(set) var fps: Int

    private let queue: DispatchQueue
    private let audioQueue: DispatchQueue
    private let onFrame: (CVPixelBuffer, UInt64) -> Void
    private let onAudio: ((CMSampleBuffer) -> Void)?
    private var stream: SCStream?
    /// Whether the display's shape differs from the frame's, so its picture is stretched. Set
    /// before capture starts.
    private var stretched = false
    private(set) var capturesAudio = false
    private var audioOutputAdded = false

    /// Called on `queue` if the stream stops on its own (display removed, permission revoked…).
    var onStopped: ((Error) -> Void)?

    // Space slides on other displays. Touched only on `queue`.
    private var slideCheckedAt: UInt64 = 0
    private var sliding = false
    private var slideStartedAt: UInt64 = 0
    private var slideWatch: DispatchSourceTimer?
    private var redrawPending = false
    private var redrawRequestedAt: UInt64 = 0
    /// Until then, a frame between bars is one composed by `redrawInFull`'s toggle.
    private var redrawBarsUntil: UInt64 = 0
    private var cleanFrame: CVPixelBuffer?
    private var forwardedSinceClean = false
    private var framePool: CVPixelBufferPool?
    private var framePoolKey: [Int] = []
    private var spaceObserver: NSObjectProtocol?
    /// Reading the window list costs about 3 ms, so frames look at most this often.
    private static let slideCheckIntervalNs: UInt64 = 120_000_000
    /// During a slide the window list is read this often, frames or not, to catch its end.
    private static let slideWatchIntervalMs = 60
    /// A slide takes about a second. Held longer than this, frames go through again, in case
    /// the sign is something other than a slide.
    private static let slideHoldLimitNs: UInt64 = 2_500_000_000
    /// The redraw after a slide takes about 50 ms; frames wait for it at most this long.
    private static let redrawHoldLimitNs: UInt64 = 400_000_000
    /// After a Space change, the slide has settled by then.
    private static let spaceChangeRedrawDelay: TimeInterval = 0.4

    /// `queue` is where video frames are delivered; `audioQueue` keeps audio independent of video encoding.
    init(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int, queue: DispatchQueue,
         audioQueue: DispatchQueue, capturesAudio: Bool = false,
         onFrame: @escaping (CVPixelBuffer, UInt64) -> Void,
         onAudio: ((CMSampleBuffer) -> Void)? = nil) {
        self.displayID = displayID
        self.width = width
        self.height = height
        self.fps = fps
        self.queue = queue
        self.audioQueue = audioQueue
        self.capturesAudio = capturesAudio
        self.onFrame = onFrame
        self.onAudio = onAudio
    }

    func start() async throws {
        guard CGPreflightScreenCaptureAccess() else { throw ScreenCaptureError.permissionDenied }
        let display = try await findDisplay(timeout: 5)
        stretched = !AspectRatio.matches(CGSize(width: display.width, height: display.height),
                                         CGSize(width: width, height: height))
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let stream = SCStream(filter: filter, configuration: makeConfiguration(), delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if capturesAudio && onAudio != nil {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
            audioOutputAdded = true
        } else {
            audioOutputAdded = false
        }
        try await stream.startCapture()
        self.stream = stream
        observeSpaceChanges()
        let shape = stretched ? " (layar \(display.width)x\(display.height) pt diregang penuh)" : ""
        Log.info("Capture layar \(displayID) berjalan: \(width)x\(height) NV12 @ \(fps) fps\(shape) (audio: \(capturesAudio ? "aktif" : "mati"))")
    }

    func updateFps(_ fps: Int) async throws {
        self.fps = fps
        try await stream?.updateConfiguration(makeConfiguration())
    }

    /// Toggles system audio capture live; restarts SCStream once if macOS rejects an in-place update.
    func setAudioEnabled(_ enabled: Bool) async throws {
        guard capturesAudio != enabled else { return }
        capturesAudio = enabled
        guard let stream else { return }
        do {
            if enabled && !audioOutputAdded && onAudio != nil {
                try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
                audioOutputAdded = true
            }
            try await stream.updateConfiguration(makeConfiguration())
            Log.info("Capture audio \(enabled ? "diaktifkan" : "dimatikan")")
        } catch {
            Log.warn("Toggle audio live gagal (\(error.localizedDescription)); memulai ulang capture…")
            await stop()
            do {
                try await start()
            } catch let restartError {
                if enabled {
                    capturesAudio = false
                    try? await start()  // keep video alive even if audio capture fails
                }
                throw restartError
            }
        }
    }

    func stop() async {
        guard let stream else { return }
        self.stream = nil
        audioOutputAdded = false
        stopObservingSpaceChanges()
        queue.async {
            self.endSlide()
            self.redrawPending = false
            self.cleanFrame = nil
        }
        try? await stream.stopCapture()
    }

    // MARK: Space slides

    /// On `queue`: whether this frame goes on to the encoder. Frames are held while another
    /// display slides between Spaces, and after it until the stream has redrawn in full.
    private func admit(_ pixelBuffer: CVPixelBuffer, ptsUs: UInt64) -> Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        if now &- slideCheckedAt >= Self.slideCheckIntervalNs {
            let wasSliding = sliding
            checkSlide(now)
            if !sliding && !redrawPending {
                // Looked just now: no slide under way, so this frame is clean.
                keepCleanCopy(of: pixelBuffer)
                return true
            }
            if sliding && !wasSliding && forwardedSinceClean, let cleanFrame {
                // Frames sent since the last look may already carry the slide's black, and the
                // tablet would show the last of them for the whole slide: put back the last
                // clean picture instead.
                forwardedSinceClean = false
                onFrame(cleanFrame, ptsUs)
            }
        }
        let held = (sliding && now &- slideStartedAt < Self.slideHoldLimitNs)
            || (redrawPending && now &- redrawRequestedAt < Self.redrawHoldLimitNs)
        if !held { forwardedSinceClean = true }
        return !held
    }

    private func checkSlide(_ now: UInt64) {
        slideCheckedAt = now
        let active = Self.otherDisplaySliding(than: displayID)
        if active && !sliding {
            sliding = true
            slideStartedAt = now
            let watch = DispatchSource.makeTimerSource(queue: queue)
            watch.schedule(deadline: .now() + .milliseconds(Self.slideWatchIntervalMs),
                           repeating: .milliseconds(Self.slideWatchIntervalMs))
            watch.setEventHandler { [weak self] in self?.checkSlide(DispatchTime.now().uptimeNanoseconds) }
            watch.resume()
            slideWatch = watch
        } else if !active && sliding {
            endSlide()
            redrawInFull(holdingFrames: true)
        } else if active && now &- slideStartedAt >= Self.slideHoldLimitNs {
            // Frames go through again; stop the fast look and leave it to arriving frames.
            slideWatch?.cancel()
            slideWatch = nil
        }
    }

    private func endSlide() {
        slideWatch?.cancel()
        slideWatch = nil
        sliding = false
    }

    /// ScreenCaptureKit only redraws what changes, so black left behind by a slide stays until
    /// something covers it. Any change of configuration makes it compose the whole display
    /// again. Keeping the aspect ratio for a moment does that, and changes nothing for a display
    /// of the frame's shape. A stretched display gets one frame between bars from it, which can
    /// arrive after the toggle is undone; `isRedrawToggleFrame` drops it. With `holdingFrames`,
    /// frames wait until the redraw is under way. Called on `queue`.
    private func redrawInFull(holdingFrames: Bool) {
        guard let stream else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if holdingFrames {
            redrawPending = true
            redrawRequestedAt = now
        }
        if stretched { redrawBarsUntil = now + Self.redrawHoldLimitNs }
        let toggled = makeConfiguration()
        toggled.preservesAspectRatio = true
        let normal = makeConfiguration()
        Task {
            do {
                try await stream.updateConfiguration(toggled)
                queue.async { self.redrawPending = false }
                try await stream.updateConfiguration(normal)
            } catch {
                queue.async { self.redrawPending = false }
                Log.warn("Gambar ulang capture setelah pindah Space gagal: \(error.localizedDescription)")
            }
        }
    }

    /// Copies a clean frame into a buffer of our own (ScreenCaptureKit's surfaces go back to
    /// its small pool), to be sent again if a slide turns out to have begun since.
    private func keepCleanCopy(of source: CVPixelBuffer) {
        forwardedSinceClean = false
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let format = CVPixelBufferGetPixelFormatType(source)
        if framePool == nil || framePoolKey != [width, height, Int(format)] {
            let attributes: [CFString: Any] = [
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferPixelFormatTypeKey: format,
                kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
            framePool = pool
            framePoolKey = [width, height, Int(format)]
        }
        var created: CVPixelBuffer?
        guard let framePool, CVPixelBufferPoolCreatePixelBuffer(nil, framePool, &created) == kCVReturnSuccess,
              let copy = created
        else {
            cleanFrame = nil
            return
        }
        CVPixelBufferLockBaseAddress(source, .readOnly)
        CVPixelBufferLockBaseAddress(copy, [])
        defer {
            CVPixelBufferUnlockBaseAddress(copy, [])
            CVPixelBufferUnlockBaseAddress(source, .readOnly)
        }
        let planes = max(1, CVPixelBufferGetPlaneCount(source))
        let planar = CVPixelBufferIsPlanar(source)
        for plane in 0..<planes {
            guard let from = planar ? CVPixelBufferGetBaseAddressOfPlane(source, plane) : CVPixelBufferGetBaseAddress(source),
                  let to = planar ? CVPixelBufferGetBaseAddressOfPlane(copy, plane) : CVPixelBufferGetBaseAddress(copy)
            else {
                cleanFrame = nil
                return
            }
            let fromStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(source, plane) : CVPixelBufferGetBytesPerRow(source)
            let toStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(copy, plane) : CVPixelBufferGetBytesPerRow(copy)
            let rows = planar ? CVPixelBufferGetHeightOfPlane(source, plane) : height
            let rowBytes = min(fromStride, toStride)
            for row in 0..<rows {
                memcpy(to + row * toStride, from + row * fromStride, rowBytes)
            }
        }
        CVBufferPropagateAttachments(source, copy)
        cleanFrame = copy
    }

    /// Covers what the window list does not show: our own display's Space changes, and slides
    /// that ended between two looks. Needs an AppKit run loop (the menu bar app has one; the
    /// command-line host relies on the window list alone).
    private func observeSpaceChanges() {
        guard spaceObserver == nil else { return }
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.queue.asyncAfter(deadline: .now() + Self.spaceChangeRedrawDelay) {
                if !self.sliding { self.redrawInFull(holdingFrames: false) }
            }
        }
    }

    private func stopObservingSpaceChanges() {
        if let spaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver) }
        spaceObserver = nil
    }

    private static func otherDisplaySliding(than displayID: CGDirectDisplayID) -> Bool {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success, count > 1,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
        else { return false }
        let windows = list.compactMap { info -> SpaceSlideDetector.Window? in
            guard let layer = info[kCGWindowLayer as String] as? Int, layer < 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary)
            else { return nil }
            return SpaceSlideDetector.Window(layer: layer, bounds: rect)
        }
        return SpaceSlideDetector.otherDisplaySliding(
            windows: windows, displays: ids.prefix(Int(count)).map(CGDisplayBounds), own: CGDisplayBounds(displayID))
    }

    private func makeConfiguration() -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_601_4
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        // queueDepth is the size of the surface pool, not a delivery backlog: frames are handed
        // over as soon as they are rendered. 4 covers the surface the session keeps for idle
        // refinement, the one VideoToolbox is encoding, and the one being rendered next.
        config.queueDepth = 4
        config.showsCursor = true
        config.capturesAudio = capturesAudio
        config.sampleRate = AudioConstants.sampleRate
        config.channelCount = AudioConstants.channels
        config.excludesCurrentProcessAudio = true
        config.scalesToFit = true
        // A display of another shape fills the frame instead of sitting between bars.
        config.preservesAspectRatio = false
        return config
    }

    private func findDisplay(timeout: TimeInterval) async throws -> SCDisplay {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            if let display = content.displays.first(where: { $0.displayID == displayID }) { return display }
            try await Task.sleep(nanoseconds: 250_000_000)
        } while Date() < deadline
        throw ScreenCaptureError.displayNotFound(displayID)
    }

    // MARK: SCStreamOutput / SCStreamDelegate

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        switch type {
        case .screen:
            guard sampleBuffer.isValid,
                  let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let info = attachments.first,
                  let rawStatus = info[.status] as? Int,
                  SCFrameStatus(rawValue: rawStatus) == .complete,
                  !isRedrawToggleFrame(info),
                  let pixelBuffer = sampleBuffer.imageBuffer
            else { return }
            let pts = sampleBuffer.presentationTimeStamp
            let ptsUs = pts.isValid ? UInt64(max(0, pts.seconds * 1_000_000)) : DispatchTime.now().uptimeNanoseconds / 1_000
            guard admit(pixelBuffer, ptsUs: ptsUs) else { return }
            onFrame(pixelBuffer, ptsUs)
        case .audio:
            guard capturesAudio, sampleBuffer.isValid else { return }
            onAudio?(sampleBuffer)
        @unknown default:
            break
        }
    }

    /// On `queue`: whether this is the frame between bars that `redrawInFull` composes for a
    /// stretched display. The frame's content rectangle has the display's shape then.
    private func isRedrawToggleFrame(_ info: [SCStreamFrameInfo: Any]) -> Bool {
        guard stretched, DispatchTime.now().uptimeNanoseconds < redrawBarsUntil,
              let dictionary = info[.contentRect] as? NSDictionary,
              let content = CGRect(dictionaryRepresentation: dictionary as CFDictionary)
        else { return false }
        return !AspectRatio.matches(content.size, CGSize(width: width, height: height))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.warn("Capture berhenti: \(error.localizedDescription)")
        self.stream = nil
        queue.async { self.onStopped?(error) }
    }
}
