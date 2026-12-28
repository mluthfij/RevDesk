import CoreMedia
import Foundation
import RevDeskCore

/// Turns the tablet camera's Annex-B access units (`cameraFrame`) into compressed CMSampleBuffers
/// that an AVSampleBufferDisplayLayer decodes itself. Drops frames until it has SPS/PPS and a
/// keyframe; the tablet sends both in front of every keyframe.
public final class CameraFeed {
    private var sps: Data?
    private var pps: Data?
    private var format: CMVideoFormatDescription?
    private var waitingForKeyframe = true
    /// Encoded size from the last SPS, nil until one arrived.
    public private(set) var dimensions: CMVideoDimensions?

    public init() {}

    public func reset() {
        sps = nil
        pps = nil
        format = nil
        dimensions = nil
        waitingForKeyframe = true
    }

    public func sampleBuffer(for frame: CameraFramePayload) -> CMSampleBuffer? {
        var slices: [Data] = []
        var newSps: Data?, newPps: Data?
        for nal in AnnexBConverter.nalUnits(fromAnnexB: frame.annexB) where !nal.isEmpty {
            switch AnnexBConverter.nalType(nal) {
            case 7: newSps = nal
            case 8: newPps = nal
            case 9: continue  // access unit delimiter
            default: slices.append(nal)
            }
        }
        if newSps != nil || newPps != nil, let s = newSps ?? sps, let p = newPps ?? pps, s != sps || p != pps {
            makeFormat(sps: s, pps: p)
        }
        guard let format, !slices.isEmpty else { return nil }
        let keyframe = frame.isKeyframe || slices.contains { AnnexBConverter.nalType($0) == 5 }
        if waitingForKeyframe {
            guard keyframe else { return nil }
            waitingForKeyframe = false
        }
        var avcc = Data(capacity: slices.reduce(0) { $0 + $1.count + 4 })
        for nal in slices {
            var length = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &length) { avcc.append(contentsOf: $0) }
            avcc.append(nal)
        }
        return Self.makeSample(avcc, format: format, ptsUs: frame.ptsUs, keyframe: keyframe)
    }

    private func makeFormat(sps: Data, pps: Data) {
        self.sps = sps
        self.pps = pps
        var desc: CMFormatDescription?
        let status = sps.withUnsafeBytes { s in
            pps.withUnsafeBytes { p -> OSStatus in
                guard let sp = s.bindMemory(to: UInt8.self).baseAddress,
                      let pp = p.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: [sp, pp],
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4, formatDescriptionOut: &desc)
            }
        }
        format = status == noErr ? desc : nil
        dimensions = desc.map { CMVideoFormatDescriptionGetDimensions($0) }
        waitingForKeyframe = true
    }

    private static func makeSample(_ avcc: Data, format: CMVideoFormatDescription, ptsUs: UInt64,
                                   keyframe: Bool) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        let count = avcc.count
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: count, flags: 0, blockBufferOut: &block) == noErr,
            let block else { return nil }
        let copied = avcc.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0,
                                          dataLength: count)
        }
        guard copied == noErr else { return nil }
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMTime(value: CMTimeValue(ptsUs), timescale: 1_000_000),
            decodeTimeStamp: .invalid)
        var size = count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            func set(_ key: CFString) {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(key).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            set(kCMSampleAttachmentKey_DisplayImmediately)
            if !keyframe { set(kCMSampleAttachmentKey_NotSync) }
        }
        return sample
    }
}
