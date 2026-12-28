import AudioToolbox
import CoreAudio
import Foundation
import RevDeskCore
import os

/// The "RevDesk Mic" virtual audio driver (mac-host/Drivers/RevDeskMic): whether it is installed,
/// and installing it from the app bundle with an admin prompt.
public enum MicDriver {
    public static let micUID = "RevDeskMic_UID"
    public static let feedUID = "RevDeskMicFeed_UID"
    public static let bundleName = "RevDeskMic.driver"
    public static let installDir = "/Library/Audio/Plug-Ins/HAL"
    public static var installedURL: URL { URL(fileURLWithPath: installDir).appendingPathComponent(bundleName) }

    public enum State: Equatable, Sendable {
        case notInstalled
        /// Installed, but older than the copy inside RevDesk.app.
        case outdated
        case ready
    }

    /// The CoreAudio device for a UID, or nil. Finds hidden devices too.
    public static func device(uid: String) -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var cfUID = uid as CFString
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafeMutablePointer(to: &cfUID) { pointer in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), pointer, &size, &device)
        }
        guard status == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }

    /// The copy shipped inside RevDesk.app (nil for the CLI or a bare `swift run`).
    public static var bundledURL: URL? {
        guard let url = Bundle.main.resourceURL?.appendingPathComponent(bundleName),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    public static func state() -> State {
        guard device(uid: feedUID) != nil else { return .notInstalled }
        if let bundled = bundledURL, version(of: bundled) > version(of: installedURL) { return .outdated }
        return .ready
    }

    static func version(of bundle: URL) -> Int {
        let plist = bundle.appendingPathComponent("Contents/Info.plist")
        guard let dict = NSDictionary(contentsOf: plist), let raw = dict["CFBundleVersion"] as? String else { return 0 }
        return Int(raw) ?? 0
    }

    /// Copies the bundled driver into /Library/Audio/Plug-Ins/HAL and restarts Core Audio, behind
    /// macOS' own administrator prompt. Blocks; call off the main queue. Returns an error message.
    public static func install() -> String? {
        guard let source = bundledURL else { return "Driver RevDesk Mic tidak ada di dalam RevDesk.app (build ulang dengan build-app.sh)." }
        let quoted = { (path: String) in "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let target = installedURL.path
        let shell = [
            "mkdir -p \(quoted(installDir))",
            "rm -rf \(quoted(target))",
            "cp -R \(quoted(source.path)) \(quoted(installDir + "/"))",
            "chown -R root:wheel \(quoted(target))",
            "killall coreaudiod",
        ].joined(separator: " && ")
        let script = "do shell script \"\(shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" "
            + "with prompt \"RevDesk akan memasang mic virtual 'RevDesk Mic' agar suara mic tablet bisa dipakai aplikasi Mac.\" "
            + "with administrator privileges"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = Pipe()
        do { try process.run() } catch { return error.localizedDescription }
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let message = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if message.contains("-128") { return "Pemasangan dibatalkan." }
            return "Driver gagal dipasang: \(message.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        // coreaudiod comes back within a second or two; wait for the feed device to appear.
        for _ in 0..<40 {
            if device(uid: feedUID) != nil { return nil }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return "Driver terpasang, tetapi 'RevDesk Mic' belum muncul. Coba mulai ulang Mac."
    }
}

/// Plays the tablet's microphone into the hidden "RevDesk Mic Feed" device, which the driver loops
/// back to the visible "RevDesk Mic" input. A small jitter buffer absorbs network timing; it stays
/// short (about 60–200 ms) so voice calls do not lag.
public final class MicFeedPlayer: @unchecked Sendable {
    private static let rate = Double(MicFrameCodec.sampleRate)
    private static let capacity = MicFrameCodec.sampleRate  // 1 s
    private static let prefill = MicFrameCodec.samplesPerFrame * 3  // 60 ms before playing
    private static let maxBuffered = MicFrameCodec.samplesPerFrame * 10  // drop beyond 200 ms

    private var unit: AudioUnit?
    private var lock = os_unfair_lock()
    private var ring = [Float](repeating: 0, count: MicFeedPlayer.capacity)
    private var readIndex = 0
    private var buffered = 0
    private var playing = false
    private var lastSeq: UInt32?
    public private(set) var isRunning = false

    public init() {}

    deinit { stop() }

    /// Opens the feed device. Returns an error message, or nil when it plays.
    @discardableResult
    public func start() -> String? {
        if isRunning { return nil }
        guard let feed = MicDriver.device(uid: MicDriver.feedUID) else { return "Driver RevDesk Mic belum terpasang." }
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { return "AUHAL tidak tersedia." }
        var newUnit: AudioUnit?
        guard AudioComponentInstanceNew(component, &newUnit) == noErr, let unit = newUnit else { return "AUHAL gagal dibuat." }
        var device = feed
        var format = AudioStreamBasicDescription(
            mSampleRate: Self.rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagsNativeEndian,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 1, mBitsPerChannel: 32,
            mReserved: 0)
        var callback = AURenderCallbackStruct(
            inputProc: { refCon, _, _, _, frames, ioData in
                let player = Unmanaged<MicFeedPlayer>.fromOpaque(refCon).takeUnretainedValue()
                player.render(frames: Int(frames), into: ioData)
                return noErr
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        var status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, UInt32(MemoryLayout<AudioObjectID>.size))
        if status == noErr {
            status = AudioUnitSetProperty(
                unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        }
        if status == noErr {
            status = AudioUnitSetProperty(
                unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        }
        if status == noErr { status = AudioUnitInitialize(unit) }
        if status == noErr { status = AudioOutputUnitStart(unit) }
        guard status == noErr else {
            AudioComponentInstanceDispose(unit)
            return "RevDesk Mic gagal dibuka (OSStatus \(status))."
        }
        reset()
        self.unit = unit
        isRunning = true
        return nil
    }

    public func stop() {
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        self.unit = nil
        isRunning = false
        reset()
    }

    /// Decodes one `micFrame` and queues it. Any thread.
    public func enqueue(frame data: Data) throws {
        let frame = try MicFrameCodec.decode(data)
        enqueue(samples: frame.samples, seq: frame.seq)
    }

    func enqueue(samples: [Int16], seq: UInt32) {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        lastSeq = seq
        let capacity = Self.capacity
        for sample in samples {
            let writeIndex = (readIndex + buffered) % capacity
            ring[writeIndex] = Float(sample) / 32_768
            if buffered < capacity { buffered += 1 } else { readIndex = (readIndex + 1) % capacity }
        }
        if buffered > Self.maxBuffered {
            // Fell behind (a burst after a stall): skip ahead so the call stays live.
            let drop = buffered - Self.prefill
            readIndex = (readIndex + drop) % capacity
            buffered -= drop
        }
        if !playing && buffered >= Self.prefill { playing = true }
    }

    var bufferedSamples: Int {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return buffered
    }

    private func reset() {
        os_unfair_lock_lock(&lock)
        readIndex = 0
        buffered = 0
        playing = false
        lastSeq = nil
        os_unfair_lock_unlock(&lock)
    }

    /// Render thread.
    func render(frames: Int, into ioData: UnsafeMutablePointer<AudioBufferList>?) {
        guard let ioData else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(ioData)
        guard let first = buffers.first, let raw = first.mData else { return }
        let out = raw.assumingMemoryBound(to: Float.self)
        let count = min(frames, Int(first.mDataByteSize) / 4)
        os_unfair_lock_lock(&lock)
        var i = 0
        if playing {
            let capacity = Self.capacity
            while i < count && buffered > 0 {
                out[i] = ring[readIndex]
                readIndex = (readIndex + 1) % capacity
                buffered -= 1
                i += 1
            }
            if buffered == 0 { playing = false }  // underrun: wait for the prefill again
        }
        os_unfair_lock_unlock(&lock)
        while i < count {
            out[i] = 0
            i += 1
        }
    }
}
