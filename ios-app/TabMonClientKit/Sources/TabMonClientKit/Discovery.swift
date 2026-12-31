import dnssd
import Foundation
import Network
import RevDeskCore

/// A host running RevDesk, found over Bonjour (`_revdesk._tcp`).
public struct DiscoveredMac: Identifiable, Equatable, Sendable {
    /// The Bonjour service name, e.g. "RevDesk @ MacBook Pro".
    public var id: String { name }
    public var name: String
    /// The host's pairing id from the TXT record (hex), when it remembers devices.
    public var hostId: String?
    /// Resolved address and port, once known.
    public var host: String?
    public var port: UInt16?
}

/// Browses for RevDesk hosts via `NWBrowser` and resolves each service via `DNSServiceResolve` +
/// `DNSServiceGetAddrInfo` (avoiding opening spurious TCP sockets to hosts). Callbacks on main queue.
public final class MacDiscovery: @unchecked Sendable {
    public var onChange: (([DiscoveredMac]) -> Void)?
    public var onError: ((String) -> Void)?

    private final class ServiceHandle {
        weak var owner: MacDiscovery?
        let name: String
        var ref: DNSServiceRef?

        init(owner: MacDiscovery, name: String) {
            self.owner = owner
            self.name = name
        }

        func cancel() {
            if let r = ref {
                ref = nil
                DNSServiceRefDeallocate(r)
            }
        }

        deinit { cancel() }
    }

    private var browser: NWBrowser?
    private var found: [String: DiscoveredMac] = [:]
    // Confined strictly to `queue`, so callbacks using `passUnretained` never outlive the handle.
    private var resolveHandles: [String: ServiceHandle] = [:]
    private var addrHandles: [String: ServiceHandle] = [:]
    private let queue = DispatchQueue(label: "revdesk.discovery")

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
            resolveHandles.values.forEach { $0.cancel() }
            resolveHandles.removeAll()
            addrHandles.values.forEach { $0.cancel() }
            addrHandles.removeAll()
            found.removeAll()
        }
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        var seen = Set<String>()
        for result in results {
            guard case .service(let name, let type, let domain, _) = result.endpoint else { continue }
            seen.insert(name)
            var hostId: String?
            if case .bonjour(let txt) = result.metadata { hostId = txt["id"] }
            if found[name] == nil {
                found[name] = DiscoveredMac(name: name, hostId: hostId)
                resolve(name: name, type: type, domain: domain)
            } else {
                found[name]?.hostId = hostId
                if found[name]?.host == nil && resolveHandles[name] == nil && addrHandles[name] == nil {
                    resolve(name: name, type: type, domain: domain)
                }
            }
        }
        for name in Array(found.keys) where !seen.contains(name) {
            found[name] = nil
            resolveHandles.removeValue(forKey: name)?.cancel()
            addrHandles.removeValue(forKey: name)?.cancel()
        }
        publish()
    }

    private func resolve(name: String, type: String, domain: String) {
        resolveHandles.removeValue(forKey: name)?.cancel()
        addrHandles.removeValue(forKey: name)?.cancel()

        let handle = ServiceHandle(owner: self, name: name)
        var ref: DNSServiceRef?
        let status = DNSServiceResolve(
            &ref,
            0,
            UInt32(kDNSServiceInterfaceIndexAny),
            name,
            type,
            domain,
            { _, _, _, errorCode, _, hosttarget, port, _, _, ctx in
                guard let ctx else { return }
                let handle = Unmanaged<ServiceHandle>.fromOpaque(ctx).takeUnretainedValue()
                guard let owner = handle.owner else { return }
                owner.resolveHandles.removeValue(forKey: handle.name)?.cancel()
                guard errorCode == kDNSServiceErr_NoError, let hosttarget else { return }
                let rawHost = String(cString: hosttarget)
                let cleanHost = rawHost.hasSuffix(".") ? String(rawHost.dropLast()) : rawHost
                let resolvedPort = UInt16(bigEndian: port)
                // Save .local hostname immediately so connecting works even before IPv4 lookup finishes.
                owner.found[handle.name]?.host = cleanHost
                owner.found[handle.name]?.port = resolvedPort
                owner.publish()
                owner.resolveIPv4(serviceName: handle.name, hostname: rawHost)
            },
            Unmanaged.passUnretained(handle).toOpaque()
        )
        guard status == kDNSServiceErr_NoError, let ref else { return }
        handle.ref = ref
        guard DNSServiceSetDispatchQueue(ref, queue) == kDNSServiceErr_NoError else {
            handle.cancel()
            return
        }
        resolveHandles[name] = handle
    }

    private func resolveIPv4(serviceName: String, hostname: String) {
        addrHandles.removeValue(forKey: serviceName)?.cancel()

        let handle = ServiceHandle(owner: self, name: serviceName)
        var ref: DNSServiceRef?
        let status = DNSServiceGetAddrInfo(
            &ref,
            0,
            UInt32(kDNSServiceInterfaceIndexAny),
            DNSServiceProtocol(kDNSServiceProtocol_IPv4),
            hostname,
            { _, flags, _, errorCode, _, address, _, ctx in
                guard let ctx else { return }
                let handle = Unmanaged<ServiceHandle>.fromOpaque(ctx).takeUnretainedValue()
                guard let owner = handle.owner else { return }
                guard errorCode == kDNSServiceErr_NoError, let address else {
                    owner.addrHandles.removeValue(forKey: handle.name)?.cancel()
                    return
                }
                guard (flags & kDNSServiceFlagsAdd) != 0 else { return }
                var storage = sockaddr_storage()
                let len = min(Int(address.pointee.sa_len), MemoryLayout<sockaddr_storage>.size)
                guard len > 0 else { return }
                withUnsafeMutableBytes(of: &storage) { dst in
                    dst.copyBytes(from: UnsafeRawBufferPointer(start: address, count: len))
                }
                if let ip = TcpTransport.numericHost(storage, len: socklen_t(len)), !ip.hasPrefix("169.254.") {
                    owner.found[handle.name]?.host = ip
                    owner.publish()
                    owner.addrHandles.removeValue(forKey: handle.name)?.cancel()
                }
            },
            Unmanaged.passUnretained(handle).toOpaque()
        )
        guard status == kDNSServiceErr_NoError, let ref else { return }
        handle.ref = ref
        guard DNSServiceSetDispatchQueue(ref, queue) == kDNSServiceErr_NoError else {
            handle.cancel()
            return
        }
        addrHandles[serviceName] = handle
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
