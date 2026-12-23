import Foundation

/// Minimal timestamped stdout/stderr logger. Logs only status and numeric metrics:
/// never screen content, and never the PIN (the startup banner is the one place it is shown).
enum Log {
    nonisolated(unsafe) static var verbose = false
    private static let lock = NSLock()
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    static func info(_ message: @autoclosure () -> String) { write("INFO ", message(), to: stdout) }
    static func warn(_ message: @autoclosure () -> String) { write("WARN ", message(), to: stderr) }
    static func error(_ message: @autoclosure () -> String) { write("ERROR", message(), to: stderr) }

    static func debug(_ message: @autoclosure () -> String) {
        guard verbose else { return }
        write("DEBUG", message(), to: stdout)
    }

    private static func write(_ level: String, _ message: String, to stream: UnsafeMutablePointer<FILE>) {
        lock.lock()
        defer { lock.unlock() }
        fputs("\(formatter.string(from: Date())) \(level) \(message)\n", stream)
        fflush(stream)
    }
}
