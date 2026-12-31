import AVFoundation
import CoreMedia
import TabMonClientKit
import UIKit

/// Shows the Mac's H.264 stream. Annex-B access units become AVCC sample buffers that an
/// `AVSampleBufferDisplayLayer` decodes in hardware and shows at once (no timebase, no queue), so
/// only the newest picture is ever on screen.
final class VideoRenderer: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    /// Asked on the decode queue when the stream cannot go on without a keyframe.
    var onKeyframeNeeded: (() -> Void)?
    /// The first picture of a stream was handed to the display, on the main queue.
    var onFirstFrame: (() -> Void)?

    private let queue = DispatchQueue(label: "tabmon.video.decode", qos: .userInteractive)
    private var format: CMVideoFormatDescription?
    private var sps: Data?
    private var pps: Data?
    private var awaitingKeyframe = true
    private var firstFrameShown = false
    private let statsLock = NSLock()
    private var _framesShown = 0
    private var _framesDropped = 0

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
        layer.preventsDisplaySleepDuringVideoPlayback = true
    }

    var framesShown: Int { statsLock.withLock { _framesShown } }
    var framesDropped: Int { statsLock.withLock { _framesDropped } }

    /// A new session: forget the old stream until its keyframe arrives.
    func reset() {
        queue.async { [self] in
            format = nil
            sps = nil
            pps = nil
            awaitingKeyframe = true
            firstFrameShown = false
            layer.sampleBufferRenderer.flush(removingDisplayedImage: false, completionHandler: nil)
        }
    }

    /// SPS / PPS from VIDEO_CONFIG (keyframes also carry them in-band).
    func setParameterSets(_ config: VideoConfigPayload) {
        queue.async { [self] in updateFormat(sps: config.sps, pps: config.pps) }
    }

    /// One Annex-B access unit. Called from network threads; decoding happens on `queue`.
    func submit(_ annexB: Data, ptsUs: UInt64, keyframe: Bool) {
        queue.async { [self] in
            if !decode(annexB, keyframe: keyframe) {
                statsLock.withLock { _framesDropped += 1 }
                onKeyframeNeeded?()
            }
        }
    }

    private func decode(_ annexB: Data, keyframe: Bool) -> Bool {
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            renderer.flush()
            awaitingKeyframe = true
        }
        var newSps: Data?, newPps: Data?
        var slices: [Data] = []
        var hasIdr = false
        for nal in AnnexBConverter.nalUnits(fromAnnexB: annexB) {
            switch AnnexBConverter.nalType(nal) {
            case AnnexBConverter.NalType.sps: newSps = nal
            case AnnexBConverter.NalType.pps: newPps = nal
            case AnnexBConverter.NalType.sei, AnnexBConverter.NalType.accessUnitDelimiter: break
            case AnnexBConverter.NalType.idr:
                hasIdr = true
                slices.append(nal)
            default: slices.append(nal)
            }
        }
        if let newSps, let newPps { updateFormat(sps: newSps, pps: newPps) }
        if awaitingKeyframe {
            guard keyframe || hasIdr else { return false }
            awaitingKeyframe = false
        }
        guard let format, !slices.isEmpty else { return false }

        var avcc = Data(capacity: annexB.count + 4 * slices.count)
        for nal in slices {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
            avcc.append(nal)
        }
        guard let sample = Self.sampleBuffer(avcc, format: format) else { return false }
        renderer.enqueue(sample)
        statsLock.withLock { _framesShown += 1 }
        if !firstFrameShown {
            firstFrameShown = true
            DispatchQueue.main.async { [weak self] in self?.onFirstFrame?() }
        }
        return true
    }

    private func updateFormat(sps newSps: Data, pps newPps: Data) {
        guard newSps != sps || newPps != pps || format == nil else { return }
        var description: CMVideoFormatDescription?
        let status = newSps.withUnsafeBytes { spsRaw in
            newPps.withUnsafeBytes { ppsRaw in
                let pointers = [spsRaw.bindMemory(to: UInt8.self).baseAddress!, ppsRaw.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [newSps.count, newPps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else { return }
        if format != nil { awaitingKeyframe = true }  // a new resolution starts at its keyframe
        sps = newSps
        pps = newPps
        format = description
    }

    private static func sampleBuffer(_ avcc: Data, format: CMVideoFormatDescription) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: avcc.count, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let block else { return nil }
        let copied = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sample
    }
}
