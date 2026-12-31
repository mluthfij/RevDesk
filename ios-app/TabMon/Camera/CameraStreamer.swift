import AVFoundation
import TabMonClientKit
import VideoToolbox

/// The device's camera for the host's "RevDesk Camera": H.264 access units in Annex-B
/// (`CameraFramePayload`), parameter sets in front of every keyframe. Frames are turned upright
/// on the iPad, so the status always reports a rotation of 0.
final class CameraStreamer: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    /// One encoded access unit, on the camera queue.
    var onFrame: ((CameraFramePayload) -> Void)?
    /// State changes for the Mac, on any queue.
    var onStatus: ((CameraStatusPayload) -> Void)?

    private let queue = DispatchQueue(label: "tabmon.camera", qos: .userInitiated)
    private var session: AVCaptureSession?
    private var connection: AVCaptureConnection?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var compressor: VTCompressionSession?
    private var encodedSize = (width: 0, height: 0)
    private var request = CameraRequestPayload(enabled: false)
    private var frameCount: Int64 = 0
    private var keyframeRequested = false

    var isRunning: Bool { session != nil }

    /// A frame was dropped on the way to the Mac: the next one must stand on its own.
    func requestKeyframe() {
        queue.async { self.keyframeRequested = true }
    }

    func start(_ request: CameraRequestPayload) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            queue.async { self.begin(request) }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                if granted {
                    self.queue.async { self.begin(request) }
                } else {
                    self.onStatus?(CameraStatusPayload(state: .denied, facing: request.facing))
                }
            }
        default:
            onStatus?(CameraStatusPayload(state: .denied, facing: request.facing))
        }
    }

    func stop() {
        queue.async { [self] in
            guard session != nil else { return }
            teardown()
            onStatus?(CameraStatusPayload(state: .off, facing: request.facing))
        }
    }

    private func begin(_ request: CameraRequestPayload) {
        teardown()
        self.request = request
        let position: AVCaptureDevice.Position = request.facing == .back ? .back : .front
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position),
              let input = try? AVCaptureDeviceInput(device: device) else {
            onStatus?(CameraStatusPayload(state: .unavailable, facing: request.facing))
            return
        }
        let session = AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = request.shortSide >= 1_080 ? .hd1920x1080 : (request.shortSide >= 720 ? .hd1280x720 : .vga640x480)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddInput(input), session.canAddOutput(output) else {
            onStatus?(CameraStatusPayload(state: .unavailable, facing: request.facing))
            return
        }
        session.addInput(input)
        session.addOutput(output)
        let fps = Double(max(5, min(Int(request.fps), 30)))
        if (try? device.lockForConfiguration()) != nil {
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
            device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: CMTimeScale(fps))
            device.unlockForConfiguration()
        }
        let connection = output.connection(with: .video)
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        if let connection {
            let angle = coordinator.videoRotationAngleForHorizonLevelCapture
            if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
            if position == .front && connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = true
            }
        }
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] c, _ in
            self?.queue.async {
                guard let connection = self?.connection else { return }
                let angle = c.videoRotationAngleForHorizonLevelCapture
                if connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
            }
        }
        session.commitConfiguration()
        self.session = session
        self.connection = connection
        rotation = coordinator
        frameCount = 0
        session.startRunning()
    }

    private func teardown() {
        session?.stopRunning()
        session = nil
        connection = nil
        rotationObservation = nil
        rotation = nil
        if let compressor {
            VTCompressionSessionCompleteFrames(compressor, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(compressor)
        }
        compressor = nil
        encodedSize = (0, 0)
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard session != nil, let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        if compressor == nil || encodedSize != (width, height) {
            makeCompressor(width: width, height: height)
            onStatus?(CameraStatusPayload(state: compressor == nil ? .unavailable : .active, facing: request.facing,
                                          width: UInt16(width), height: UInt16(height), rotationDegrees: 0))
        }
        guard let compressor else { return }
        frameCount += 1
        let forceKey = frameCount == 1 || keyframeRequested
        keyframeRequested = false
        let properties = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        VTCompressionSessionEncodeFrame(compressor, imageBuffer: pixels,
                                        presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                                        duration: .invalid, frameProperties: properties, infoFlagsOut: nil) { [weak self] status, _, sample in
            guard status == noErr, let sample, let self else { return }
            self.emit(sample)
        }
    }

    private func makeCompressor(width: Int, height: Int) {
        if let compressor { VTCompressionSessionInvalidate(compressor) }
        compressor = nil
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil,
            refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else { return }
        let fps = max(5, min(Int(request.fps), 30))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: Int(request.bitrateKbps) * 1_000 as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: fps * 2 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)
        compressor = session
        encodedSize = (width, height)
        frameCount = 0
    }

    private func emit(_ sample: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        var length = 0
        var pointer: UnsafeMutablePointer<CChar>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length,
                                          dataPointerOut: &pointer) == noErr, let pointer else { return }
        let avcc = Data(bytes: pointer, count: length)
        var parameterSets: (sps: Data, pps: Data)?
        var nalLength: Int32 = 4
        if keyframe {
            var spsPtr: UnsafePointer<UInt8>?, ppsPtr: UnsafePointer<UInt8>?
            var spsSize = 0, ppsSize = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: &spsPtr,
                                                                  parameterSetSizeOut: &spsSize, parameterSetCountOut: nil,
                                                                  nalUnitHeaderLengthOut: &nalLength) == noErr,
               CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 1, parameterSetPointerOut: &ppsPtr,
                                                                  parameterSetSizeOut: &ppsSize, parameterSetCountOut: nil,
                                                                  nalUnitHeaderLengthOut: nil) == noErr,
               let spsPtr, let ppsPtr {
                parameterSets = (Data(bytes: spsPtr, count: spsSize), Data(bytes: ppsPtr, count: ppsSize))
            }
        }
        let annexB = AnnexBConverter.avccToAnnexB(sampleBufferData: avcc, nalLengthSize: Int(nalLength), prependSpsPps: parameterSets)
        guard !annexB.isEmpty, annexB.count <= CameraFramePayload.maxSize - CameraFramePayload.headerSize else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        let ptsUs = UInt64(max(0, CMTimeGetSeconds(pts) * 1_000_000))
        onFrame?(CameraFramePayload(flags: keyframe ? CameraFramePayload.flagKeyframe : 0, ptsUs: ptsUs, annexB: annexB))
    }
}
