import CoreGraphics
import CoreMediaIO
import CoreText
import CoreVideo
import Foundation
import IOKit.audio
import os.log

// "RevDesk Camera": a CoreMediaIO camera every Mac app sees. RevDesk.app pushes the tablet camera
// into the sink stream (RevDeskHostLib/VirtualCameraSink.swift); the extension passes those frames
// on to the source stream that FaceTime, Zoom, Discord and the others read. With no tablet frames
// it shows a placeholder.

let cameraWidth: Int32 = 1280
let cameraHeight: Int32 = 720
let cameraFps: Int32 = 30
/// Only RevDesk may feed the camera: any other process is refused on the sink stream.
let feederSigningID = "com.revdesk.host"

private let log = OSLog(subsystem: "com.revdesk.host.camera", category: "camera")

final class RevDeskCameraProviderSource: NSObject, CMIOExtensionProviderSource {
    private(set) var provider: CMIOExtensionProvider!
    private var deviceSource: RevDeskCameraDeviceSource!

    init(clientQueue: DispatchQueue?) {
        super.init()
        provider = CMIOExtensionProvider(source: self, clientQueue: clientQueue)
        deviceSource = RevDeskCameraDeviceSource()
        do {
            try provider.addDevice(deviceSource.device)
        } catch {
            fatalError("RevDesk Camera: addDevice failed: \(error)")
        }
    }

    func connect(to client: CMIOExtensionClient) throws {}
    func disconnect(from client: CMIOExtensionClient) {}

    var availableProperties: Set<CMIOExtensionProperty> { [.providerManufacturer] }

    func providerProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionProviderProperties {
        let result = CMIOExtensionProviderProperties(dictionary: [:])
        if properties.contains(.providerManufacturer) { result.manufacturer = "RevDesk" }
        return result
    }

    func setProviderProperties(_ providerProperties: CMIOExtensionProviderProperties) throws {}
}

final class RevDeskCameraDeviceSource: NSObject, CMIOExtensionDeviceSource {
    private(set) var device: CMIOExtensionDevice!
    private var source: RevDeskCameraStream!
    private var sink: RevDeskCameraStream!
    private let queue = DispatchQueue(label: "com.revdesk.host.camera.device")
    private var videoDescription: CMFormatDescription!
    private var placeholder: CVPixelBuffer?
    private var readers = 0
    private var sinkClient: CMIOExtensionClient?
    private var frameTimer: DispatchSourceTimer?
    private var lastFeedNs: UInt64 = 0

    override init() {
        super.init()
        device = CMIOExtensionDevice(
            localizedName: "RevDesk Camera", deviceID: UUID(uuidString: "1402790E-2E7C-4FB0-B42C-C81D3D83E118")!,
            legacyDeviceID: nil, source: self)
        CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, codecType: kCVPixelFormatType_32BGRA, width: cameraWidth,
            height: cameraHeight, extensions: nil, formatDescriptionOut: &videoDescription)
        let frame = CMTime(value: 1, timescale: cameraFps)
        let format = CMIOExtensionStreamFormat(
            formatDescription: videoDescription, maxFrameDuration: frame, minFrameDuration: frame,
            validFrameDurations: nil)
        source = RevDeskCameraStream(
            name: "RevDesk Camera", id: "526A0A68-3E3F-4C6D-84FD-A5ACA26E10EC", direction: .source, format: format,
            owner: self)
        sink = RevDeskCameraStream(
            name: "RevDesk Camera Feed", id: "0073373D-D604-41A3-93F5-35D4787F4446", direction: .sink, format: format,
            owner: self)
        do {
            // The source first, the sink second: RevDesk looks the sink up as the second stream.
            try device.addStream(source.stream)
            try device.addStream(sink.stream)
        } catch {
            fatalError("RevDesk Camera: addStream failed: \(error)")
        }
        placeholder = Self.makePlaceholder()
    }

    var availableProperties: Set<CMIOExtensionProperty> { [.deviceTransportType, .deviceModel] }

    func deviceProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionDeviceProperties {
        let result = CMIOExtensionDeviceProperties(dictionary: [:])
        if properties.contains(.deviceTransportType) { result.transportType = kIOAudioDeviceTransportTypeVirtual }
        if properties.contains(.deviceModel) { result.model = "RevDesk Camera" }
        return result
    }

    func setDeviceProperties(_ deviceProperties: CMIOExtensionDeviceProperties) throws {}

    // MARK: - Source: apps reading the camera

    func readerStarted() {
        queue.async {
            self.readers += 1
            self.updateTimer()
        }
    }

    func readerStopped() {
        queue.async {
            self.readers = max(0, self.readers - 1)
            self.updateTimer()
        }
    }

    // MARK: - Sink: RevDesk feeding frames

    func feederStarted(_ client: CMIOExtensionClient) {
        queue.async {
            self.sinkClient = client
            self.updateTimer()
        }
    }

    func feederStopped() {
        queue.async {
            self.sinkClient = nil
            self.updateTimer()
        }
    }

    /// One timer at three times the frame rate: it drains the sink and, while RevDesk sends nothing,
    /// keeps the placeholder going at the frame rate.
    private func updateTimer() {
        let wanted = readers > 0 || sinkClient != nil
        if !wanted {
            frameTimer?.cancel()
            frameTimer = nil
            return
        }
        guard frameTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let interval = 1.0 / Double(cameraFps * 3)
        timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(2))
        var tick = 0
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            tick += 1
            if let client = self.sinkClient { self.drain(client) }
            if tick % 3 == 0, self.readers > 0, Self.nowNs() &- self.lastFeedNs > 500_000_000 {
                self.sendPlaceholder()
            }
        }
        frameTimer = timer
        timer.resume()
    }

    private func drain(_ client: CMIOExtensionClient) {
        sink.stream.consumeSampleBuffer(from: client) { [weak self] buffer, sequence, _, _, _ in
            guard let self, let buffer else { return }
            let now = Self.nowNs()
            self.queue.async {
                self.lastFeedNs = now
                if self.readers > 0 {
                    self.source.stream.send(buffer, discontinuity: [], hostTimeInNanoseconds: now)
                }
            }
            self.sink.stream.notifyScheduledOutputChanged(
                CMIOExtensionScheduledOutput(sequenceNumber: sequence, hostTimeInNanoseconds: now))
        }
    }

    private func sendPlaceholder() {
        guard let placeholder else { return }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: cameraFps),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: placeholder, formatDescription: videoDescription,
            sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return }
        source.stream.send(sample, discontinuity: [], hostTimeInNanoseconds: Self.nowNs())
    }

    private static func nowNs() -> UInt64 {
        UInt64(max(0, CMClockGetTime(CMClockGetHostTimeClock()).seconds) * 1_000_000_000)
    }

    /// Dark frame with a hint, shown while the tablet sends nothing.
    private static func makePlaceholder() -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()]
        guard CVPixelBufferCreate(kCFAllocatorDefault, Int(cameraWidth), Int(cameraHeight), kCVPixelFormatType_32BGRA,
                                  attributes as CFDictionary, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: Int(cameraWidth), height: Int(cameraHeight),
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return buffer }
        context.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: Int(cameraWidth), height: Int(cameraHeight)))
        let lines = [("RevDesk Camera", 44.0, 0.92), ("Nyalakan \u{201C}Kamera tablet ke Mac\u{201D} di RevDesk", 26.0, 0.6)]
        var y = Double(cameraHeight) / 2 + 12
        for (text, size, white) in lines {
            let font = CTFontCreateUIFontForLanguage(.system, size, nil)
            let attributed = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): font as Any,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: white, alpha: 1),
            ])
            let line = CTLineCreateWithAttributedString(attributed)
            let width = CTLineGetTypographicBounds(line, nil, nil, nil)
            context.textPosition = CGPoint(x: (Double(cameraWidth) - width) / 2, y: y)
            CTLineDraw(line, context)
            y -= size + 22
        }
        return buffer
    }
}

final class RevDeskCameraStream: NSObject, CMIOExtensionStreamSource {
    private(set) var stream: CMIOExtensionStream!
    private let format: CMIOExtensionStreamFormat
    private let direction: CMIOExtensionStream.Direction
    private unowned let owner: RevDeskCameraDeviceSource
    private var client: CMIOExtensionClient?

    init(name: String, id: String, direction: CMIOExtensionStream.Direction, format: CMIOExtensionStreamFormat,
         owner: RevDeskCameraDeviceSource) {
        self.format = format
        self.direction = direction
        self.owner = owner
        super.init()
        stream = CMIOExtensionStream(
            localizedName: name, streamID: UUID(uuidString: id)!, direction: direction, clockType: .hostTime,
            source: self)
    }

    var formats: [CMIOExtensionStreamFormat] { [format] }

    var availableProperties: Set<CMIOExtensionProperty> {
        var properties: Set<CMIOExtensionProperty> = [.streamActiveFormatIndex, .streamFrameDuration]
        if direction == .sink {
            properties.formUnion([.streamSinkBufferQueueSize, .streamSinkBuffersRequiredForStartup,
                                  .streamSinkBufferUnderrunCount, .streamSinkEndOfData])
        }
        return properties
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let result = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) { result.activeFormatIndex = 0 }
        if properties.contains(.streamFrameDuration) { result.frameDuration = CMTime(value: 1, timescale: cameraFps) }
        if properties.contains(.streamSinkBufferQueueSize) { result.sinkBufferQueueSize = 1 }
        if properties.contains(.streamSinkBuffersRequiredForStartup) { result.sinkBuffersRequiredForStartup = 1 }
        return result
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {}

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        guard direction == .sink else { return true }
        guard client.signingID == feederSigningID else {
            os_log("RevDesk Camera: refused feeder %{public}@", log: log, type: .error, client.signingID ?? "?")
            return false
        }
        self.client = client
        return true
    }

    func startStream() throws {
        if direction == .source {
            owner.readerStarted()
        } else if let client {
            owner.feederStarted(client)
        }
    }

    func stopStream() throws {
        if direction == .source {
            owner.readerStopped()
        } else {
            client = nil
            owner.feederStopped()
        }
    }
}
