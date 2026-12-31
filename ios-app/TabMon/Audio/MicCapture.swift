import AVFoundation
import TabMonClientKit

/// The device's microphone for the host ("RevDesk Mic"): 16 kHz mono, 20 ms IMA-ADPCM frames
/// (`MicFrameCodec`), sent over the control channel while the Mac asks for it.
final class MicCapture {
    /// One encoded frame, on the audio thread.
    var onFrame: ((Data) -> Void)?
    /// The microphone's state for the Mac (`micStatus`), on the main queue.
    var onState: ((MicState) -> Void)?

    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var encoder = MicFrameCodec.Encoder()
    private var pending: [Int16] = []
    private var seq: UInt32 = 0
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(MicFrameCodec.sampleRate),
                                             channels: 1, interleaved: true)!

    var isRunning: Bool { engine != nil }

    func start() {
        guard engine == nil else { return }
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            begin()
        case .denied:
            onState?(.denied)
        default:
            AVAudioApplication.requestRecordPermission { granted in
                DispatchQueue.main.async { granted ? self.begin() : self.onState?(.denied) }
            }
        }
    }

    func stop() {
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        converter = nil
        pending.removeAll()
        AudioSessionConfigurator.shared.recording = false
        AudioSessionConfigurator.shared.update()
        onState?(.off)
    }

    private func begin() {
        AudioSessionConfigurator.shared.recording = true
        AudioSessionConfigurator.shared.update()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, let converter = AVAudioConverter(from: inputFormat, to: outputFormat) else {
            onState?(.unavailable)
            return
        }
        self.converter = converter
        encoder = MicFrameCodec.Encoder()
        pending.removeAll()
        input.installTap(onBus: 0, bufferSize: 1_024, format: inputFormat) { [weak self] buffer, _ in
            self?.convert(buffer)
        }
        do {
            try engine.start()
            self.engine = engine
            onState?(.active)
        } catch {
            input.removeTap(onBus: 0)
            onState?(.unavailable)
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = out.int16ChannelData?[0] else { return }
        pending.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(out.frameLength)))
        while pending.count >= MicFrameCodec.samplesPerFrame {
            let frame = Array(pending.prefix(MicFrameCodec.samplesPerFrame))
            pending.removeFirst(MicFrameCodec.samplesPerFrame)
            seq &+= 1
            if let encoded = encoder.encode(seq: seq, samples: frame) { onFrame?(encoded) }
        }
    }
}
