import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import VideoToolbox

/// Feeds the tablet camera into "RevDesk Camera", RevDesk's own CoreMediaIO camera extension
/// (CameraExtension/), so FaceTime, Zoom, Discord and every other app can pick it like a webcam.
/// Frames go into the extension's sink stream in exactly the format it advertises (32BGRA 1280×720),
/// upright and letterboxed.
///
/// Everything runs on the caller's serial queue.
public final class VirtualCameraSink {
    public enum State: Equatable, Sendable {
        /// No "RevDesk Camera" device: the extension is not installed or not allowed yet.
        case unavailable
        /// The device exists; nothing is being sent.
        case ready
        /// Tablet frames are going into the device.
        case sending
    }

    /// Where frames may go.
    public struct Targets: OptionSet, Sendable {
        public let rawValue: Int
        public init(rawValue: Int) { self.rawValue = rawValue }
        /// The camera extension, looked up in CoreMediaIO: only builds signed by a paid Apple team
        /// carry it.
        public static let cameraExtension = Targets(rawValue: 1 << 0)
        /// The DAL plug-in, once it is installed.
        public static let dalPlugin = Targets(rawValue: 1 << 1)
    }

    public static let deviceName = "RevDesk Camera"
    /// What the extension advertises (CameraExtension/Extension/RevDeskCameraProvider.swift).
    public static let width = 1280
    public static let height = 720

    public private(set) var state: State = .unavailable
    private var deviceID: CMIOObjectID = 0
    private var streamID: CMIOStreamID = 0
    private var queue: CMSimpleQueue?
    private var decoder: VTDecompressionSession?
    private var decoderFormat: CMFormatDescription?
    private var rotator: VTPixelRotationSession?
    private var rotatedPool: CVPixelBufferPool?
    private var rotatedKey: (Int, Int32, Int32)?
    private var transfer: VTPixelTransferSession?
    private var outputPool: CVPixelBufferPool?
    private var lastLookup = Date.distantPast
    private var extensionFound = false
    /// The DAL plug-in (DalFrameWriter.swift) gets the same frames when it is installed.
    private var dalInstalled = false
    private let dal = DalFrameWriter()
    private var rotationDegrees = 0
    private let targets: Targets

    public init(targets: Targets) {
        self.targets = targets
    }

    /// Looks for the device again (at most every 3 s) and reports whether it exists.
    @discardableResult
    public func refresh(force: Bool = false) -> State {
        guard queue == nil else { return state }
        if !force, Date().timeIntervalSince(lastLookup) < 3 { return state }
        lastLookup = Date()
        extensionFound = targets.contains(.cameraExtension) && Self.findDevice() != nil
        dalInstalled = targets.contains(.dalPlugin) && DalCameraPlugin.isInstalled
        if state == .sending, dalInstalled { return state }
        state = extensionFound || dalInstalled ? .ready : .unavailable
        return state
    }

    /// One compressed camera sample (from `CameraFeed`); rotationDegrees turns it upright.
    public func push(_ sample: CMSampleBuffer, rotationDegrees: Int) {
        refresh()
        if queue == nil, extensionFound { _ = start() }
        guard queue != nil || dalInstalled else { return }
        self.rotationDegrees = rotationDegrees
        guard let format = CMSampleBufferGetFormatDescription(sample) else { return }
        if decoder == nil || !(decoderFormat.map { CMFormatDescriptionEqual($0, otherFormatDescription: format) } ?? false) {
            makeDecoder(format)
        }
        guard let decoder else { return }
        VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) {
            [weak self] status, _, image, _, _ in
            guard status == noErr, let image, let self else { return }
            self.send(image)
        }
    }

    /// The tablet stopped sending: the extension's placeholder takes over again.
    public func stop() {
        dal.stop()
        if queue != nil {
            CMIODeviceStopStream(deviceID, streamID)
            queue = nil
        }
        if let decoder {
            VTDecompressionSessionInvalidate(decoder)
            self.decoder = nil
        }
        decoderFormat = nil
        if let rotator {
            VTPixelRotationSessionInvalidate(rotator)
            self.rotator = nil
        }
        rotatedPool = nil
        rotatedKey = nil
        if let transfer {
            VTPixelTransferSessionInvalidate(transfer)
            self.transfer = nil
        }
        outputPool = nil
        if state == .sending { state = .ready }
    }

    // MARK: - CoreMediaIO

    private func start() -> Bool {
        guard let device = Self.findDevice() else {
            state = .unavailable
            return false
        }
        // The extension publishes its source stream first and its sink second.
        let streams: [CMIOStreamID] = Self.array(device, selector: kCMIODevicePropertyStreams)
        guard streams.count >= 2 else { return false }
        var unmanaged: Unmanaged<CMSimpleQueue>?
        let altered: CMIODeviceStreamQueueAlteredProc = { _, _, _ in }
        guard CMIOStreamCopyBufferQueue(streams[1], altered, nil, &unmanaged) == noErr,
              let simpleQueue = unmanaged?.takeRetainedValue() else { return false }
        guard CMIODeviceStartStream(device, streams[1]) == noErr else { return false }
        deviceID = device
        streamID = streams[1]
        queue = simpleQueue
        state = .sending
        return true
    }

    private func send(_ decoded: CVImageBuffer) {
        guard let image = rotated(decoded).flatMap(fitted) else { return }
        if dalInstalled {
            dal.write(image)
            state = .sending
        }
        guard let queue else { return }
        guard CMSimpleQueueGetCount(queue) < CMSimpleQueueGetCapacity(queue) else { return }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: image, formatDescriptionOut: &format) == noErr,
            let format else { return }
        // Host-clock time stamps: the extension and the apps reading it sync on them.
        var timing = CMSampleTimingInfo(
            duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: image, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return }
        let element = Unmanaged.passRetained(sample).toOpaque()
        if CMSimpleQueueEnqueue(queue, element: element) != noErr {
            Unmanaged<CMSampleBuffer>.fromOpaque(element).release()
        }
    }

    private static func findDevice() -> CMIOObjectID? {
        let devices: [CMIOObjectID] = array(CMIOObjectID(kCMIOObjectSystemObject), selector: kCMIOHardwarePropertyDevices)
        return devices.first { name(of: $0) == deviceName }
    }

    private static func address(_ selector: Int) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(selector),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }

    private static func array<T: FixedWidthInteger>(_ object: CMIOObjectID, selector: Int) -> [T] {
        var addr = address(selector)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(object, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
        var items = [T](repeating: 0, count: Int(size) / MemoryLayout<T>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(object, &addr, 0, nil, size, &used, &items) == noErr else { return [] }
        return Array(items.prefix(Int(used) / MemoryLayout<T>.size))
    }

    private static func name(of object: CMIOObjectID) -> String? {
        var addr = address(kCMIOObjectPropertyName)
        var name: Unmanaged<CFString>?
        var used: UInt32 = 0
        let size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard CMIOObjectGetPropertyData(object, &addr, 0, nil, size, &used, &name) == noErr else { return nil }
        return name?.takeRetainedValue() as String?
    }

    // MARK: - Decoding and turning upright

    private func makeDecoder(_ format: CMFormatDescription) {
        if let decoder { VTDecompressionSessionInvalidate(decoder) }
        decoder = nil
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &session) == noErr else { return }
        decoder = session
        decoderFormat = format
    }

    /// Scales into the advertised 1280×720 BGRA, letterboxed when the shape differs.
    private func fitted(_ image: CVImageBuffer) -> CVImageBuffer? {
        if CVPixelBufferGetWidth(image) == Self.width, CVPixelBufferGetHeight(image) == Self.height,
           CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA {
            return image
        }
        if transfer == nil {
            VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &transfer)
            if let transfer {
                VTSessionSetProperty(transfer, key: kVTPixelTransferPropertyKey_ScalingMode,
                                     value: kVTScalingMode_Letterbox)
            }
        }
        if outputPool == nil {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey: Self.width,
                kCVPixelBufferHeightKey: Self.height,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            ]
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &outputPool)
        }
        guard let transfer, let outputPool else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, outputPool, &out) == kCVReturnSuccess,
              let out, VTPixelTransferSessionTransferImage(transfer, from: image, to: out) == noErr else { return nil }
        return out
    }

    private func rotated(_ image: CVImageBuffer) -> CVImageBuffer? {
        guard rotationDegrees != 0 else { return image }
        let width = Int32(CVPixelBufferGetWidth(image)), height = Int32(CVPixelBufferGetHeight(image))
        if rotatedKey.map({ $0 != (rotationDegrees, width, height) }) ?? true {
            rotatedKey = (rotationDegrees, width, height)
            let turned = rotationDegrees % 180 != 0
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: CVPixelBufferGetPixelFormatType(image),
                kCVPixelBufferWidthKey: turned ? height : width,
                kCVPixelBufferHeightKey: turned ? width : height,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            ]
            rotatedPool = nil
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &rotatedPool)
            if rotator == nil { VTPixelRotationSessionCreate(kCFAllocatorDefault, &rotator) }
            if let rotator {
                let angle: CFString = switch rotationDegrees {
                case 90: kVTRotation_CW90
                case 180: kVTRotation_180
                default: kVTRotation_CCW90
                }
                VTSessionSetProperty(rotator, key: kVTPixelRotationPropertyKey_Rotation, value: angle)
            }
        }
        guard let rotator, let rotatedPool else { return image }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, rotatedPool, &out) == kCVReturnSuccess,
              let out, VTPixelRotationSessionRotateImage(rotator, image, out) == noErr else { return image }
        return out
    }
}
