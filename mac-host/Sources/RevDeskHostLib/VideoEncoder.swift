import CoreMedia
import CoreVideo
import Foundation
import RevDeskCore
import VideoToolbox

/// One encoded access unit, Annex-B. Keyframes carry SPS + PPS inline.
struct EncodedFrame {
    let data: Data
    let isKeyframe: Bool
    let ptsUs: UInt64
    /// Submit-to-output time inside VideoToolbox.
    let encodeLatencyUs: UInt64
}

enum VideoEncoderError: Error, LocalizedError {
    case sessionCreationFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .sessionCreationFailed(let status):
            return "VideoToolbox failed to create H.264 hardware encoder (OSStatus \(status))."
        }
    }
}

/// Hardware H.264 tuned for latency over everything else:
/// low-latency rate control (Apple Silicon), Constrained Baseline, no frame reordering, no frame
/// delay, tight data-rate limits against Wi-Fi bufferbloat, and IDR on demand.
final class VideoEncoder {
    struct Stats {
        var frames = 0
        var keyframes = 0
        var bytes = 0
        var dropped = 0
        var encodeLatencyUsTotal: UInt64 = 0
    }

    let width: Int
    let height: Int
    let sharpQuality: Bool
    private(set) var fps: Int
    private(set) var bitrateKbps: Int
    private(set) var usesLowLatencyRateControl = false

    private let onFrame: (EncodedFrame) -> Void
    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var forceKeyframeNext = true
    private var stats = Stats()
    private var cachedSps: (original: Data, rewritten: Data)?
    private var parameterSets: (sps: Data, pps: Data)?

    /// Called (on VideoToolbox's output thread) whenever SPS/PPS change; SPS is already rewritten.
    var onParameterSets: ((Data, Data) -> Void)?

    init(
        width: Int,
        height: Int,
        fps: Int,
        bitrateKbps: Int,
        sharpQuality: Bool = false,
        onFrame: @escaping (EncodedFrame) -> Void
    ) {
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.sharpQuality = sharpQuality
        self.onFrame = onFrame
    }

    deinit { stop() }

    var latestParameterSets: (sps: Data, pps: Data)? {
        lock.lock()
        defer { lock.unlock() }
        return parameterSets
    }

    func start() throws {
        guard session == nil else { return }
        // Prefer the low-latency rate controller; fall back to the regular hardware encoder.
        let lowLatencySpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let hardwareSpec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]

        var created: VTCompressionSession?
        var status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: lowLatencySpec as CFDictionary, imageBufferAttributes: nil,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        usesLowLatencyRateControl = status == noErr
        if status != noErr {
            Log.warn("Low-latency rate control is unavailable (OSStatus \(status) ); using regular hardware encoding.")
            status = VTCompressionSessionCreate(
                allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
                encoderSpecification: hardwareSpec as CFDictionary, imageBufferAttributes: nil,
                compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &created)
        }
        guard status == noErr, let created else { throw VideoEncoderError.sessionCreationFailed(status) }
        session = created

        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        let profileCandidates: [(name: String, value: CFString)] = sharpQuality
            ? [
                ("High", kVTProfileLevel_H264_High_AutoLevel),
                ("Main", kVTProfileLevel_H264_Main_AutoLevel),
                ("ConstrainedBaseline", kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel),
                ("Baseline", kVTProfileLevel_H264_Baseline_AutoLevel),
            ]
            : [
                ("ConstrainedBaseline", kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel),
                ("Baseline", kVTProfileLevel_H264_Baseline_AutoLevel),
            ]
        var chosenProfile = "default"
        for candidate in profileCandidates where set(kVTCompressionPropertyKey_ProfileLevel, candidate.value) {
            chosenProfile = candidate.name
            break
        }
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: 0), optional: true)
        // One reference frame => SPS max_num_ref_frames = 1 => the smallest DPB a decoder may use.
        // (Low-latency mode otherwise picks 8, and some Android decoders buffer up to the DPB size.)
        set(kVTCompressionPropertyKey_ReferenceBufferCount, NSNumber(value: 1), optional: true)
        set(
            kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
            sharpQuality ? kCFBooleanFalse : kCFBooleanTrue,
            optional: true)
        if sharpQuality {
            set(kVTCompressionPropertyKey_Quality, NSNumber(value: 0.85), optional: true)
        }
        // Periodic IDRs would be bitrate spikes on 2.4 GHz; recovery uses REQUEST_IDR instead, so the
        // periodic keyframe is only a slow safety net.
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 10), optional: true)
        // BT.601 limited range: what Android 7 decoders + SurfaceFlinger assume for YUV.
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_SMPTE_C, optional: true)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2, optional: true)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4, optional: true)
        applyRate()
        VTCompressionSessionPrepareToEncodeFrames(created)
        Log.info("Encoder H.264 ready: \(width)x\(height) @ \(fps) fps, \(bitrateKbps) kbps, profile=\(chosenProfile), sharp=\(sharpQuality), low-latency RC=\(usesLowLatencyRateControl)")
    }

    func stop() {
        guard let session else { return }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
        self.session = nil
    }

    func forceKeyframe() {
        lock.lock()
        forceKeyframeNext = true
        lock.unlock()
    }

    func update(fps: Int, bitrateKbps: Int) {
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        applyRate()
        Log.info("Updated encoding: \(fps) fps, \(bitrateKbps) kbps")
    }

    /// Returns and resets counters (for periodic logging).
    func takeStats() -> Stats {
        lock.lock()
        defer {
            stats = Stats()
            lock.unlock()
        }
        return stats
    }

    func encode(pixelBuffer: CVPixelBuffer, ptsUs: UInt64) {
        guard let session else { return }
        lock.lock()
        let forceKey = forceKeyframeNext
        forceKeyframeNext = false
        lock.unlock()

        let properties = forceKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        let submittedNs = DispatchTime.now().uptimeNanoseconds
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: CMTimeValue(ptsUs), timescale: 1_000_000),
            duration: .invalid, frameProperties: properties, infoFlagsOut: nil
        ) { [weak self] status, flags, sampleBuffer in
            self?.handleOutput(
                status: status, flags: flags, sampleBuffer: sampleBuffer, ptsUs: ptsUs, submittedNs: submittedNs,
                wasForcedKeyframe: forceKey)
        }
        if status != noErr {
            Log.debug("VTCompressionSessionEncodeFrame failed: \(status)")
            if forceKey { forceKeyframe() }
        }
    }

    // MARK: - Private

    private func applyRate() {
        let bitsPerSecond = bitrateKbps * 1_000
        let bytesPerSecond = Double(bitsPerSecond) / 8
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitsPerSecond))
        let burstMultiplier = sharpQuality ? 1.8 : 1.25
        // Cap bursts over any 1 s window (tighter on default mode against Wi-Fi bufferbloat).
        set(kVTCompressionPropertyKey_DataRateLimits, [NSNumber(value: bytesPerSecond * burstMultiplier), NSNumber(value: 1.0)] as CFArray, optional: true)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps), optional: true)
    }

    @discardableResult
    private func set(_ key: CFString, _ value: CFTypeRef?, optional: Bool = false) -> Bool {
        guard let session else { return false }
        let status = VTSessionSetProperty(session, key: key, value: value)
        if status != noErr {
            let message = "Encoder property \(key) rejected (OSStatus \(status) )"
            if optional { Log.debug(message) } else { Log.warn(message) }
        }
        return status == noErr
    }

    private func handleOutput(
        status: OSStatus, flags: VTEncodeInfoFlags, sampleBuffer: CMSampleBuffer?, ptsUs: UInt64, submittedNs: UInt64,
        wasForcedKeyframe: Bool
    ) {
        if status == noErr, flags.contains(.frameDropped) {
            lock.lock()
            stats.dropped += 1
            lock.unlock()
            // The rate controller skipped this frame on purpose: it never became a reference, so the
            // next frame still predicts from the last one sent and the tablet decodes on. Forcing a
            // keyframe here made every skip cost a frame several times larger, which made the rate
            // controller skip more: at 1 Mbps nearly every frame sent was a keyframe. Only a skipped
            // keyframe that was asked for has to be asked for again.
            if wasForcedKeyframe { forceKeyframe() }
            return
        }
        guard status == noErr, let sampleBuffer, let block = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            lock.lock()
            stats.dropped += 1
            lock.unlock()
            forceKeyframe()  // an encoder error may have lost a reference frame
            return
        }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let isKeyframe = !((attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false)

        let length = CMBlockBufferGetDataLength(block)
        var sample = Data(count: length)
        let copyStatus = sample.withUnsafeMutableBytes { raw in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
        }
        guard copyStatus == kCMBlockBufferNoErr else { return }

        var nalLengthSize: Int32 = 4
        var prepend: (sps: Data, pps: Data)?
        if let format = CMSampleBufferGetFormatDescription(sampleBuffer),
           let sets = extractParameterSets(format, nalLengthSize: &nalLengthSize) {
            if isKeyframe { prepend = sets }
        }

        let annexB = AnnexBConverter.avccToAnnexB(
            sampleBufferData: sample, nalLengthSize: Int(nalLengthSize), prependSpsPps: prepend)
        guard !annexB.isEmpty else { return }

        let latencyUs = (DispatchTime.now().uptimeNanoseconds &- submittedNs) / 1_000
        lock.lock()
        stats.frames += 1
        stats.bytes += annexB.count
        stats.encodeLatencyUsTotal += latencyUs
        if isKeyframe { stats.keyframes += 1 }
        lock.unlock()

        onFrame(EncodedFrame(data: annexB, isKeyframe: isKeyframe, ptsUs: ptsUs, encodeLatencyUs: latencyUs))
    }

    /// Reads SPS/PPS from the format description, rewriting the SPS once per distinct SPS.
    private func extractParameterSets(_ format: CMFormatDescription, nalLengthSize: inout Int32) -> (sps: Data, pps: Data)? {
        var count = 0
        var spsPointer: UnsafePointer<UInt8>?
        var spsSize = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: &spsPointer, parameterSetSizeOut: &spsSize,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: &nalLengthSize) == noErr,
              let spsPointer, count >= 2
        else { return nil }
        var ppsPointer: UnsafePointer<UInt8>?
        var ppsSize = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 1, parameterSetPointerOut: &ppsPointer, parameterSetSizeOut: &ppsSize,
            parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
              let ppsPointer
        else { return nil }

        let sps = Data(bytes: spsPointer, count: spsSize)
        let pps = Data(bytes: ppsPointer, count: ppsSize)

        lock.lock()
        let cached = cachedSps
        lock.unlock()
        let rewritten: Data
        if let cached, cached.original == sps {
            rewritten = cached.rewritten
        } else {
            if let patched = H264SpsRewriter.withLowLatencyVui(sps) {
                rewritten = patched
            } else {
                Log.warn("SPS could not be rewritten; using original SPS (decoder might hold frame).")
                rewritten = sps
            }
            lock.lock()
            cachedSps = (sps, rewritten)
            lock.unlock()
        }

        lock.lock()
        let changed = parameterSets.map { $0.sps != rewritten || $0.pps != pps } ?? true
        parameterSets = (rewritten, pps)
        lock.unlock()
        if changed { onParameterSets?(rewritten, pps) }
        return (rewritten, pps)
    }
}
