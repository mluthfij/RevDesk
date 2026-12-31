import Foundation
import Network
import RevDeskCore

/// A host running RevDesk, found over Bonjour (`_revdesk._tcp`).
public struct DiscoveredMac: Identifiable, Equatable, Sendable {
    /// The Bonjour service name, e.g. "TabMon @ MacBook Pro".
    public var id: String { name }
    public var name: String
    /// The Mac's pairing id from the TXT record (hex), when it remembers devices.
    public var hostId: String?
    /// Resolved address and port, once known.
    public var host: String?
    public var port: UInt16?
}

/// Browses for TabMon hosts and resolves each to a numeric address. Callbacks on the main queue.
public final class MacDiscovery: @unchecked Sendable {
    public var onChange: (([DiscoveredMac]) -> Void)?
    public var onError: ((String) -> Void)?

    private var browser: NWBrowser?
    private var found: [String: DiscoveredMac] = [:]
    private var resolvers: [String: NWConnection] = [:]
    private let queue = DispatchQueue(label: "tabmon.discovery")

    public init() {}

    public var isRunning: Bool { browser != nil }

    public func start() {
        guard browser == nil else { return }
        let parameters = NWParameters()
        parameters.includePeerToPeer = false
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: ProtocolConstants.serviceType, domain: nil), using: parameters)
        b.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                DispatchQueue.main.async { self?.onError?(Self.describe(error)) }
            }
            if case .waiting(let error) = state {
                DispatchQueue.main.async { self?.onError?(Self.describe(error)) }
            }
        }
        b.browseResultsChangedHandler = { [weak self] results, _ in self?.update(results) }
        browser = b
        b.start(queue: queue)
    }

    public func stop() {
        browser?.cancel()
        browser = nil
        queue.async { [self] in
            resolvers.values.forEach { $0.cancel() }
            resolvers.removeAll()
            found.removeAll()
        }
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        var seen = Set<String>()
        for result in results {
            guard case .service(let name, _, _, _) = result.endpoint else { continue }
            seen.insert(name)
            var hostId: String?
            if case .bonjour(let txt) = result.metadata { hostId = txt["id"] }
            if found[name] == nil {
                found[name] = DiscoveredMac(name: name, hostId: hostId)
                resolve(name: name, endpoint: result.endpoint)
            } else {
                found[name]?.hostId = hostId
            }
        }
        for name in found.keys where !seen.contains(name) {
            found[name] = nil
            resolvers.removeValue(forKey: name)?.cancel()
        }
        publish()
    }

    /// Bonjour gives a service name; a short-lived connection tells which address it resolved to.
    private func resolve(name: String, endpoint: NWEndpoint) {
        let parameters = NWParameters.tcp
        if let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            ip.version = .v4  // a LAN IPv4 address is what the UDP video path expects
        }
        let connection = NWConnection(to: endpoint, using: parameters)
        resolvers[name] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:
                if case .hostPort(let host, let port) = connection.currentPath?.remoteEndpoint {
                    var address: String
                    switch host {
                    case .ipv4(let v4): address = "\(v4)"
                    case .ipv6(let v6): address = "\(v6)"
                    case .name(let n, _): address = n
                    @unknown default: address = "\(host)"
                    }
                    if let percent = address.firstIndex(of: "%") { address = String(address[..<percent]) }
                    self.found[name]?.host = address
                    self.found[name]?.port = port.rawValue
                    self.publish()
                }
                connection.cancel()
                self.resolvers[name] = nil
            case .failed, .cancelled:
                self.resolvers[name] = nil
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func publish() {
        let list = found.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        DispatchQueue.main.async { [weak self] in self?.onChange?(list) }
    }

    static func describe(_ error: NWError) -> String {
        if case .dns(let code) = error, code == -65570 {  // kDNSServiceErr_PolicyDenied
            return "Local Network permission denied. Allow RevDesk in Settings → Privacy & Security → Local Network."
        }
        return "Discovery failed: \(error.localizedDescription)"
    }
}
