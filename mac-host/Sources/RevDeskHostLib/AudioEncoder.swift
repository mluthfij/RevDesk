import CoreMedia
import Foundation
import RevDeskCore

/// Accumulates audio sample buffers from ScreenCaptureKit into fixed 20 ms stereo PCM16 chunks,
/// skips digital silence, and encodes each chunk as a self-contained IMA-ADPCM `AudioFrame`.
///
/// Confined to `HostSession.audioQueue`.
final class AudioEncoder {
    private var encoder = ImaAdpcmEncoder()
    private var pending = [Int16]()
    private var nextSeq: UInt32 = 0
    private var warnedFormat = false
    private let chunkLength = AudioConstants.samplesPerPacket * AudioConstants.channels

    init() {
        pending.reserveCapacity(chunkLength * 2)
    }

    func reset() {
        encoder.reset()
        pending.removeAll(keepingCapacity: true)
        nextSeq = 0
        warnedFormat = false
    }

    func process(_ sampleBuffer: CMSampleBuffer, emit: (Data) -> Void) {
        guard sampleBuffer.isValid,
              let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc)
        else { return }
        let asbd = asbdPtr.pointee
        let frames = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frames > 0, asbd.mFormatID == kAudioFormatLinearPCM else { return }
        if Int(asbd.mSampleRate.rounded()) != AudioConstants.sampleRate {
            warnOnce("AudioEncoder melewati sample rate tidak didukung: \(asbd.mSampleRate) Hz (diharapkan \(AudioConstants.sampleRate) Hz)")
            return
        }

        let channels = Int(asbd.mChannelsPerFrame)
        guard channels >= 1 else { return }
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isSignedInt = (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        let bits = Int(asbd.mBitsPerChannel)

        let bufferCount = isNonInterleaved ? channels : 1
        let listSize = MemoryLayout<AudioBufferList>.size + max(0, bufferCount - 1) * MemoryLayout<AudioBuffer>.size
        let rawList = UnsafeMutableRawPointer.allocate(byteCount: listSize, alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawList.deallocate() }
        let listPtr = rawList.bindMemory(to: AudioBufferList.self, capacity: 1)

        var blockBuffer: CMBlockBuffer?
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: listPtr,
            bufferListSize: listSize,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)

        if isFloat && bits == 32 {
            appendFloat32(buffers: buffers, frames: frames, channels: channels, nonInterleaved: isNonInterleaved)
        } else if isSignedInt && bits == 16 {
            appendInt16(buffers: buffers, frames: frames, channels: channels, nonInterleaved: isNonInterleaved)
        } else {
            warnOnce("AudioEncoder melewati format PCM tidak didukung (flags=\(asbd.mFormatFlags), bits=\(bits))")
            return
        }

        while pending.count >= chunkLength {
            let chunk = Array(pending[0..<chunkLength])
            pending.removeFirst(chunkLength)
            if let packet = encoder.encodePacketIfNonSilent(seq: nextSeq, interleavedSamples: chunk) {
                nextSeq &+= 1
                emit(packet)
            }
        }
    }

    private func appendFloat32(
        buffers: UnsafeMutableAudioBufferListPointer, frames: Int, channels: Int, nonInterleaved: Bool
    ) {
        if nonInterleaved {
            guard let leftBase = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let rightBase = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Float.self) : leftBase
            guard let right = rightBase else { return }
            let available = min(frames, Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
            for i in 0..<available {
                pending.append(floatToInt16(leftBase[i]))
                pending.append(floatToInt16(right[i]))
            }
        } else {
            guard let base = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return }
            let totalSamples = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
            let available = min(frames, totalSamples / channels)
            for i in 0..<available {
                let offset = i * channels
                let l = base[offset]
                let r = channels > 1 ? base[offset + 1] : l
                pending.append(floatToInt16(l))
                pending.append(floatToInt16(r))
            }
        }
    }

    private func appendInt16(
        buffers: UnsafeMutableAudioBufferListPointer, frames: Int, channels: Int, nonInterleaved: Bool
    ) {
        if nonInterleaved {
            guard let leftBase = buffers[0].mData?.assumingMemoryBound(to: Int16.self) else { return }
            let rightBase = buffers.count > 1 ? buffers[1].mData?.assumingMemoryBound(to: Int16.self) : leftBase
            guard let right = rightBase else { return }
            let available = min(frames, Int(buffers[0].mDataByteSize) / MemoryLayout<Int16>.size)
            for i in 0..<available {
                pending.append(leftBase[i])
                pending.append(right[i])
            }
        } else {
            guard let base = buffers[0].mData?.assumingMemoryBound(to: Int16.self) else { return }
            let totalSamples = Int(buffers[0].mDataByteSize) / MemoryLayout<Int16>.size
            let available = min(frames, totalSamples / channels)
            for i in 0..<available {
                let offset = i * channels
                let l = base[offset]
                let r = channels > 1 ? base[offset + 1] : l
                pending.append(l)
                pending.append(r)
            }
        }
    }

    private func floatToInt16(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        let scaled = (Double(value) * 32_767.0).rounded()
        return Int16(max(-32_768.0, min(32_767.0, scaled)))
    }

    private func warnOnce(_ message: String) {
        guard !warnedFormat else { return }
        warnedFormat = true
        Log.warn(message)
    }
}
