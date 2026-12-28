import Foundation

/// Minimal timestamped stdout/stderr logger. Logs only status and numeric metrics:
/// never screen content, and never the PIN (the startup banner is the one place it is shown).
public enum Log {
    nonisolated(unsafe) public static var verbose = false
    /// Optional sink for the menu bar app log window (receives already-formatted lines without PIN).
    nonisolated(unsafe) public static var handler: ((String) -> Void)?
    private static let lock = NSLock()
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    public static func info(_ message: @autoclosure () -> String) { write("INFO ", message(), to: stdout) }
    public static func warn(_ message: @autoclosure () -> String) { write("WARN ", message(), to: stderr) }
    public static func error(_ message: @autoclosure () -> String) { write("ERROR", message(), to: stderr) }

    public static func debug(_ message: @autoclosure () -> String) {
        guard verbose else { return }
        write("DEBUG", message(), to: stdout)
    }

    private static func write(_ level: String, _ message: String, to stream: UnsafeMutablePointer<FILE>) {
        let line = "\(formatter.string(from: Date())) \(level) \(message)"
        let sink: ((String) -> Void)?
        lock.lock()
        fputs("\(line)\n", stream)
        fflush(stream)
        sink = handler
        lock.unlock()
        sink?(line)
    }
}
