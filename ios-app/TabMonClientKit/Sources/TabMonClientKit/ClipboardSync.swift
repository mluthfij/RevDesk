import Foundation
import RevDeskCore

/// Decides when text copied on the device goes to the host's clipboard.
/// Keeps a baseline stamp so connecting never replaces the host's clipboard with an old copy.
public final class ClipboardSync {
    public enum Result: Equatable, Sendable {
        case sent
        case notReady
        case oldHost
        case switchedOff
        case tooLong
        case empty
        case same
    }

    private let sink: (String) -> Bool
    private var linkUp = false
    private var hostAnswered = false
    private var fromTablet = false
    private var haveBaseline = false
    private var baselineChangeCount = 0
    private var lastSent: String?

    public init(sink: @escaping (String) -> Bool) {
        self.sink = sink
    }

    public func setLinkUp(_ up: Bool) {
        guard up != linkUp else { return }
        linkUp = up
        if !up {
            hostAnswered = false
            fromTablet = false
        }
    }

    public func onStatus(fromTablet: Bool) {
        hostAnswered = true
        self.fromTablet = fromTablet
    }

    public var isReady: Bool { linkUp && hostAnswered && fromTablet }

    /// Returns true only when `changeCount` changed since the previous ready look.
    /// First look while ready only records the baseline so connecting never overwrites the host.
    public func isNewClip(changeCount: Int) -> Bool {
        guard isReady else { return false }
        let first = !haveBaseline
        let seen = haveBaseline && changeCount == baselineChangeCount
        haveBaseline = true
        baselineChangeCount = changeCount
        return !first && !seen
    }

    public func recordBaseline(changeCount: Int) {
        haveBaseline = true
        baselineChangeCount = changeCount
    }

    public func offer(_ text: String?) -> Result {
        guard isReady else { return .notReady }
        if let text, text == lastSent { return .same }
        return send(text)
    }

    public func sendNow(_ text: String?) -> Result {
        guard linkUp else { return .notReady }
        guard hostAnswered else { return .oldHost }
        guard fromTablet else { return .switchedOff }
        return send(text)
    }

    private func send(_ text: String?) -> Result {
        guard let text, !text.isEmpty else { return .empty }
        if text.utf8.count > ClipboardDataPayload.maxContentBytes { return .tooLong }
        guard sink(text) else { return .notReady }
        lastSent = text
        return .sent
    }
}
