import AVFoundation
import TabMonClientKit

/// Plays the Mac's sound (48 kHz stereo IMA-ADPCM) through `AVAudioEngine`.
/// start/stop run on the main thread; enqueue may come from any thread (the queue is locked).
final class AudioOutput: @unchecked Sendable {
    let queue = AudioPacketQueue()
    private var engine: AVAudioEngine?

    var isRunning: Bool { engine?.isRunning ?? false }

    func start() {
        guard engine == nil else { return }
        AudioSessionConfigurator.shared.update()
        let engine = AVAudioEngine()
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(AudioConstants.sampleRate), channels: 2) else { return }
        let packets = queue
        let source = AVAudioSourceNode(format: format) { _, _, frameCount, bufferList -> OSStatus in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            packets.render(frames: Int(frameCount), left: left, right: right)
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        do {
            try engine.start()
            self.engine = engine
        } catch {
            NSLog("RevDesk: audio engine failed: \(error)")
        }
    }

    func stop() {
        engine?.stop()
        engine = nil
        queue.reset()
    }

    func enqueue(_ frame: Data) {
        // The queue holds only a few packets, so frames arriving while stopped cost nothing.
        queue.enqueue(frame)
    }
}

/// One audio session for the Mac's sound and the microphone: playback alone, or play-and-record
/// while the Mac asks for the microphone. Mixes with other apps so TabMon never silences music.
final class AudioSessionConfigurator {
    static let shared = AudioSessionConfigurator()
    var recording = false

    func update() {
        let session = AVAudioSession.sharedInstance()
        do {
            if recording {
                try session.setCategory(.playAndRecord, mode: .voiceChat,
                                        options: [.mixWithOthers, .defaultToSpeaker])
            } else {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try session.setPreferredIOBufferDuration(0.01)
            try session.setActive(true)
        } catch {
            NSLog("RevDesk: audio session: \(error)")
        }
    }
}
