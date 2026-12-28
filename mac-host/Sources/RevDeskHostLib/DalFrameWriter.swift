import CoreVideo
import Darwin
import Foundation

/// The "RevDesk Camera" DAL plug-in (Drivers/RevDeskCamera): it needs no paid developer team, but
/// macOS loads it only after `system-override legacy-camera-plugins-without-sw-camera-indication=on`
/// in Recovery, and only into apps that accept other teams' code (`disable-library-validation`):
/// Firefox-based browsers, CapCut, Microsoft Office. Discord's calls (its renderer lists the cameras),
/// Chrome, Safari, Zoom, Teams and Apple's apps refuse it.
public enum DalCameraPlugin {
    public static let installDir = "/Library/CoreMediaIO/Plug-Ins/DAL"
    public static let installedPath = installDir + "/RevDeskCamera.plugin"
    public static let overrideKey = "legacy-camera-plugins-without-sw-camera-indication"
    /// What the user types in Recovery's Terminal.
    public static let recoveryCommand = "system-override \(overrideKey)=on"

    public enum State: Equatable, Sendable {
        /// Not in /Library/CoreMediaIO/Plug-Ins/DAL.
        case notInstalled
        /// Installed, but macOS does not load third-party camera plug-ins yet (Recovery step).
        case blocked
        case ready
    }

    public static var bundledURL: URL? {
        Bundle.main.url(forResource: "RevDeskCamera", withExtension: "plugin")
    }

    public static var isInstalled: Bool { FileManager.default.fileExists(atPath: installedPath) }

    /// Runs /usr/bin/system-override (read-only outside Recovery). Blocks for a few milliseconds.
    public static func overrideEnabled() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/system-override")
        process.arguments = [overrideKey]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return text.contains("= on")
    }

    public static func state() -> State {
        guard isInstalled else { return .notInstalled }
        return overrideEnabled() ? .ready : .blocked
    }

    /// Copies the bundled plug-in into /Library/CoreMediaIO/Plug-Ins/DAL behind macOS' administrator
    /// prompt. Blocks; call off the main queue. Returns an error message.
    public static func install() -> String? {
        guard let source = bundledURL else {
            return "Plug-in RevDesk Camera tidak ada di dalam RevDesk.app (build ulang dengan build-app.sh)."
        }
        let quoted = { (path: String) in "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let shell = [
            "mkdir -p \(quoted(installDir))",
            "rm -rf \(quoted(installedPath)) \(quoted(installDir + "/RevDeskDALProbe.plugin"))",
            "cp -R \(quoted(source.path)) \(quoted(installDir + "/"))",
            "chown -R root:wheel \(quoted(installedPath))",
        ].joined(separator: " && ")
        let script = "do shell script \"\(shell.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\" "
            + "with prompt \"RevDesk akan memasang kamera 'RevDesk Camera' agar kamera tablet bisa dipakai di aplikasi Mac yang menerimanya.\" "
            + "with administrator privileges"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = Pipe()
        do { try process.run() } catch { return error.localizedDescription }
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return nil }
        let message = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if message.contains("-128") { return "Pemasangan dibatalkan." }
        return "Plug-in gagal dipasang: \(message.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
}

/// Writes the tablet camera into the frame file the DAL plug-in reads, in the layout of
/// Drivers/RevDeskCamera/RevDeskCameraFrames.h: a 4 KiB header, then two 1280×720 BGRA slots.
public final class DalFrameWriter {
    static let magic: UInt32 = 0x544D_4346  // 'TMCF'
    static let version: UInt32 = 1
    static let width = 1280
    static let height = 720
    static let bytesPerRow = width * 4
    static let headerSize = 4096
    static let slotSize = height * bytesPerRow
    static let fileSize = headerSize + 2 * slotSize

    public static var path: String { "/tmp/com.revdesk.camera.\(getuid())" }

    private var base: UnsafeMutableRawPointer?

    public init() {}

    deinit { stop() }

    /// One upright 1280×720 BGRA frame.
    public func write(_ image: CVPixelBuffer) {
        guard CVPixelBufferGetWidth(image) == Self.width, CVPixelBufferGetHeight(image) == Self.height,
              CVPixelBufferGetPixelFormatType(image) == kCVPixelFormatType_32BGRA, let base = mapped() else { return }
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let source = CVPixelBufferGetBaseAddress(image) else { return }
        let sequence = (base + 24).assumingMemoryBound(to: UInt64.self)
        let updated = (base + 32).assumingMemoryBound(to: UInt64.self)
        let next = sequence.pointee &+ 1
        let slot = base + Self.headerSize + Int(next & 1) * Self.slotSize
        let sourceRow = CVPixelBufferGetBytesPerRow(image)
        for y in 0..<Self.height {
            memcpy(slot + y * Self.bytesPerRow, source + y * sourceRow, Self.bytesPerRow)
        }
        OSMemoryBarrier()
        updated.pointee = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        OSMemoryBarrier()
        sequence.pointee = next
    }

    /// The plug-in shows its placeholder from the next frame on.
    public func stop() {
        guard let base else { return }
        (base + 32).assumingMemoryBound(to: UInt64.self).pointee = 0
        munmap(base, Self.fileSize)
        self.base = nil
    }

    private func mapped() -> UnsafeMutableRawPointer? {
        if let base { return base }
        let fd = open(Self.path, O_RDWR | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), ftruncate(fd, off_t(Self.fileSize)) == 0 else { return nil }
        guard let map = mmap(nil, Self.fileSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0), map != MAP_FAILED else {
            return nil
        }
        let header = map.assumingMemoryBound(to: UInt32.self)
        header[0] = Self.magic
        header[1] = Self.version
        header[2] = UInt32(Self.width)
        header[3] = UInt32(Self.height)
        header[4] = UInt32(Self.bytesPerRow)
        base = map
        return map
    }
}
