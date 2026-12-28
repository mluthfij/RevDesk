import CoreVideo
import Foundation
import RevDeskCore

/// `revdesk-host --selftest-encode <file.h264>`: encodes synthetic NV12 frames through the exact
/// production encoder path and writes the Annex-B stream, so the encoder settings and the SPS
/// rewrite can be checked with any decoder (e.g. `ffprobe`) without capture or a tablet.
public enum EncoderSelfTest {
    public static func run(outputPath: String, width: Int = 1_280, height: Int = 800, fps: Int = 60, frames: Int = 180) -> Int32 {
        var stream = Data()
        var keyframes = 0
        var latencies = [UInt64]()
        var largestFrame = 0
        let lock = NSLock()
        let done = DispatchSemaphore(value: 0)
        var received = 0

        let encoder = VideoEncoder(width: width, height: height, fps: fps, bitrateKbps: 2_500) { frame in
            lock.lock()
            stream.append(frame.data)
            if frame.isKeyframe { keyframes += 1 }
            latencies.append(frame.encodeLatencyUs)
            largestFrame = max(largestFrame, frame.data.count)
            received += 1
            if received == frames { done.signal() }
            lock.unlock()
        }
        do {
            try encoder.start()
        } catch {
            Log.error(error.localizedDescription)
            return 1
        }

        // Render the frames up front so the encode loop runs at a true real-time pace.
        let pool = TestPattern.makePool(width: width, height: height, count: 60)
        guard pool.count == 60 else {
            Log.error("Gagal membuat pixel buffer uji")
            return 1
        }
        let interval = 1.0 / Double(fps)
        let start = Date()
        for index in 0..<frames {
            if index == frames / 2 { encoder.forceKeyframe() }  // exercise IDR-on-demand
            encoder.encode(pixelBuffer: pool[index % pool.count], ptsUs: UInt64(Double(index) * interval * 1_000_000))
            let target = start.addingTimeInterval(Double(index + 1) * interval)
            let wait = target.timeIntervalSinceNow
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        }
        if done.wait(timeout: .now() + 5) == .timedOut { Log.warn("Tidak semua frame keluar dari encoder (\(received)/\(frames))") }
        encoder.stop()

        lock.lock()
        defer { lock.unlock() }
        do {
            try stream.write(to: URL(fileURLWithPath: outputPath))
        } catch {
            Log.error("Gagal menulis \(outputPath): \(error.localizedDescription)")
            return 1
        }
        let sorted = latencies.sorted()
        let avgMs = Double(sorted.reduce(0, +)) / Double(max(sorted.count, 1)) / 1_000
        let p95Ms = Double(sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, sorted.count * 95 / 100)]) / 1_000
        Log.info(String(format: "latensi min %.2f ms, median %.2f ms", Double(sorted.first ?? 0) / 1_000, Double(sorted.isEmpty ? 0 : sorted[sorted.count / 2]) / 1_000))
        Log.info(String(format: "Selftest: %d frame, %d keyframe, %.1f KB total, frame terbesar %.1f KB, latensi encode rata-rata %.2f ms (p95 %.2f ms)",
                        received, keyframes, Double(stream.count) / 1_024, Double(largestFrame) / 1_024, avgMs, p95Ms))
        if let sets = encoder.latestParameterSets, let info = H264SpsRewriter.parse(sets.sps) {
            Log.info("SPS: profile \(info.profileIdc) level \(info.levelIdc) \(info.width)x\(info.height) ref=\(info.maxNumRefFrames) "
                + "reorder=\(info.bitstreamRestriction.map { String($0.maxNumReorderFrames) } ?? "-") "
                + "dpb=\(info.bitstreamRestriction.map { String($0.maxDecFrameBuffering) } ?? "-") hex=\(sets.sps.map { String(format: "%02x", $0) }.joined())")
        }
        Log.info("Ditulis ke \(outputPath)")
        return received == frames ? 0 : 1
    }
}
