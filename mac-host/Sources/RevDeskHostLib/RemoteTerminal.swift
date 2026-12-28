import Darwin
import Foundation
import RevDeskCore
import RevDeskPty

/// One shell in a pseudo-terminal for the tablet: the user's login shell (zsh by default) in their
/// home folder, as Terminal.app would start it. Output is handed to `onOutput`; the last part of it
/// is kept so a tablet that comes back after a dropped connection sees the screen again.
///
/// Everything runs on the queue given to `init`.
final class RemoteTerminal {
    let id: UInt16
    private let queue: DispatchQueue
    private let pid: pid_t
    private var master: Int32
    private var readSource: DispatchSourceRead?
    private var exitSource: DispatchSourceProcess?
    private var replay = Data()
    private static let replayLimit = 256 * 1_024
    private(set) var exited = false

    var onOutput: ((Data) -> Void)?
    var onExit: ((Int32) -> Void)?

    /// nil when the shell could not start.
    init?(id: UInt16, cols: UInt16, rows: UInt16, queue: DispatchQueue) {
        self.id = id
        self.queue = queue
        let account = getpwuid(getuid())
        let shell = account.flatMap { String(validatingCString: $0.pointee.pw_shell) }.flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let home = account.flatMap { String(validatingCString: $0.pointee.pw_dir) } ?? NSHomeDirectory()
        let user = account.flatMap { String(validatingCString: $0.pointee.pw_name) } ?? NSUserName()
        let inherited = ProcessInfo.processInfo.environment
        // A fresh environment: nothing of the host's own (tokens, secrets) reaches the shell.
        let env: [String: String] = [
            "HOME": home, "USER": user, "LOGNAME": user, "SHELL": shell,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM": "xterm-256color", "COLORTERM": "truecolor", "TERM_PROGRAM": "RevDesk",
            "LANG": inherited["LANG"].flatMap { $0.isEmpty ? nil : $0 } ?? "en_US.UTF-8",
            "TMPDIR": inherited["TMPDIR"] ?? NSTemporaryDirectory(),
        ]
        // A leading "-" makes it a login shell, so /etc/zprofile and ~/.zprofile set PATH as usual.
        let argv = ["-" + (shell as NSString).lastPathComponent]
        let envp = env.map { "\($0.key)=\($0.value)" }
        var masterFd: Int32 = -1
        let child = Self.withCStrings(argv) { cArgv in
            Self.withCStrings(envp) { cEnvp in
                tm_pty_spawn(shell, cArgv, cEnvp, home, max(cols, 2), max(rows, 2), &masterFd)
            }
        }
        guard child > 0, masterFd >= 0 else { return nil }
        pid = child
        master = masterFd
        _ = fcntl(master, F_SETFL, fcntl(master, F_GETFL) | O_NONBLOCK)
        _ = fcntl(master, F_SETFD, FD_CLOEXEC)

        let read = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        read.setEventHandler { [weak self] in self?.drain() }
        read.resume()
        readSource = read
        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        exit.setEventHandler { [weak self] in self?.reap() }
        exit.resume()
        exitSource = exit
    }

    deinit { shutDown() }

    var replayData: Data { replay }

    func write(_ data: Data) {
        guard !exited, !data.isEmpty else { return }
        data.withUnsafeBytes { raw in
            guard var base = raw.baseAddress else { return }
            var left = raw.count
            var spins = 0
            while left > 0 {
                let n = Darwin.write(master, base, left)
                if n > 0 {
                    base += n
                    left -= n
                } else if n < 0 && (errno == EAGAIN || errno == EINTR) && spins < 200 {
                    spins += 1
                    usleep(1_000)  // a paste bigger than the pty's buffer: let the shell catch up
                } else {
                    return
                }
            }
        }
    }

    func resize(cols: UInt16, rows: UInt16) {
        guard !exited else { return }
        _ = tm_pty_resize(master, max(cols, 2), max(rows, 2))
    }

    /// Hangs up on the shell (as closing a Terminal window does), then makes sure it is gone.
    func close() {
        guard !exited else { return shutDown() }
        let pid = self.pid
        kill(-pid, SIGHUP)
        kill(pid, SIGHUP)
        queue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !self.exited else { return }
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
        }
    }

    private func drain() {
        var buffer = [UInt8](repeating: 0, count: TerminalDataPayload.maxData)
        while true {
            let n = buffer.withUnsafeMutableBytes { Darwin.read(master, $0.baseAddress, $0.count) }
            if n > 0 {
                let chunk = Data(buffer[0..<n])
                replay.append(chunk)
                if replay.count > Self.replayLimit { replay.removeFirst(replay.count - Self.replayLimit) }
                onOutput?(chunk)
                if n < buffer.count { return }
            } else {
                if n < 0 && errno == EAGAIN { return }
                readSource?.cancel()  // EOF or EIO: the shell is gone; reap() reports it
                readSource = nil
                return
            }
        }
    }

    private func reap() {
        var status: Int32 = 0
        guard waitpid(pid, &status, WNOHANG) == pid else { return }
        drain()
        exited = true
        let code: Int32 = (status & 0x7F) == 0 ? (status >> 8) & 0xFF : 128 + (status & 0x7F)
        shutDown()
        onExit?(code)
    }

    private func shutDown() {
        readSource?.cancel()
        readSource = nil
        exitSource?.cancel()
        exitSource = nil
        if master >= 0 {
            Darwin.close(master)
            master = -1
        }
    }

    private static func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
        var pointers: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
        pointers.append(nil)
        defer { pointers.forEach { free($0) } }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
    }
}
