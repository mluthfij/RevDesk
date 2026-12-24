import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import TabMonCore

public enum ScreenCaptureError: Error, LocalizedError {
    case permissionDenied
    case displayNotFound(CGDirectDisplayID)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return """
                Izin Screen Recording belum aktif. Buka System Settings → Privacy & Security → Screen & System Audio Recording, \
                aktifkan untuk aplikasi TabMon atau Terminal yang menjalankan host, lalu jalankan ulang.
                """
        case .displayNotFound(let id):
            return "ScreenCaptureKit tidak menemukan layar virtual (displayID \(id)). Pastikan layar sudah dipilih sebagai Extend di macOS."
        }
    }
}

/// Captures one display as NV12 (the encoder's native input, so no colour conversion happens on
/// our side) and hands each new frame's IOSurface-backed pixel buffer straight to `onFrame`.
///
/// Only frames whose status is `.complete` are forwarded: when nothing on screen changes,
/// ScreenCaptureKit sends nothing and neither do we.
final class ScreenCaptureService: NSObject, SCStreamOutput, SCStreamDelegate {
    let displayID: CGDirectDisplayID
    let width: Int
    let height: Int
    private(set) var fps: Int

    private let queue: DispatchQueue
    private let audioQueue: DispatchQueue
    private let onFrame: (CVPixelBuffer, UInt64) -> Void
    private let onAudio: ((CMSampleBuffer) -> Void)?
    private var stream: SCStream?
    private(set) var capturesAudio = false
    private var audioOutputAdded = false

    /// Called on `queue` if the stream stops on its own (display removed, permission revoked…).
    var onStopped: ((Error) -> Void)?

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
        Log.info("Capture layar \(displayID) berjalan: \(width)x\(height) NV12 @ \(fps) fps (audio: \(capturesAudio ? "aktif" : "mati"))")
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
        try? await stream.stopCapture()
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
                  let rawStatus = attachments.first?[.status] as? Int,
                  SCFrameStatus(rawValue: rawStatus) == .complete,
                  let pixelBuffer = sampleBuffer.imageBuffer
            else { return }
            let pts = sampleBuffer.presentationTimeStamp
            let ptsUs = pts.isValid ? UInt64(max(0, pts.seconds * 1_000_000)) : DispatchTime.now().uptimeNanoseconds / 1_000
            onFrame(pixelBuffer, ptsUs)
        case .audio:
            guard capturesAudio, sampleBuffer.isValid else { return }
            onAudio?(sampleBuffer)
        @unknown default:
            break
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Log.warn("Capture berhenti: \(error.localizedDescription)")
        self.stream = nil
        queue.async { self.onStopped?(error) }
    }
}
